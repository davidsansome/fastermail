import { base64Decode, base64Encode, hmacSha256, utf8Decode, utf8Encode } from "./crypto.js";

/** The token is only ever sent to this fixed address, never to a caller-supplied one. */
const FASTMAIL_API_URL = "https://api.fastmail.com/jmap/api/";
const FASTMAIL_TIMEOUT_MS = 5_000;
const MAX_CHANGE_PAGES = 5;

export interface FastmailCredentials {
  accountId: string;
  token: string;
}

/** Fastmail credentials as stored: the token is AES-GCM encrypted and bound to its channel. */
export interface EncryptedFastmailCredentials {
  accountId: string;
  ivBase64: string;
  ciphertextBase64: string;
}

/** Progress of the Inbox check for one channel. */
export interface InboxCheckState {
  /** JMAP Email state up to which new mail has been looked at. */
  emailState?: string;
  /** When the check last saw new mail of any kind. */
  lastNewMailAt?: number;
  /** New Inbox mail was found but its alert did not reach APNs. */
  alertOwed?: boolean;
}

export interface NewMail {
  emailState: string;
  /** Mailbox IDs of each email that arrived since the previous state. */
  emails: { mailboxIds: string[] }[];
  inboxId: string;
}

/** Failure of the Inbox check. `code` is safe to log: it never contains credentials or mail. */
export class InboxCheckError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

/** Parses the optional `fastmail` registration field. Returns null if it is malformed. */
export function parseFastmailCredentials(value: unknown): FastmailCredentials | null {
  if (!value || typeof value !== "object") return null;
  const { accountId, token } = value as Record<string, unknown>;
  if (typeof accountId !== "string" || !/^[A-Za-z0-9_-]{1,255}$/.test(accountId)) return null;
  if (typeof token !== "string" || !/^[\x21-\x7e]{1,4096}$/.test(token)) return null;
  return { accountId, token };
}

async function tokenKey(masterSecret: string): Promise<CryptoKey> {
  if (!masterSecret) {
    throw new Error("FASTERMAIL_MASTER_SECRET is not configured");
  }
  // "|" is not allowed in a deviceId, so this can never equal a deviceKey handed to a client.
  const raw = await hmacSha256(utf8Encode(masterSecret), utf8Encode("v1|fastmail-token"));
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

export async function encryptCredentials(
  masterSecret: string,
  channelId: string,
  credentials: FastmailCredentials,
): Promise<EncryptedFastmailCredentials> {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: utf8Encode(channelId) },
    await tokenKey(masterSecret),
    utf8Encode(credentials.token),
  );
  return {
    accountId: credentials.accountId,
    ivBase64: base64Encode(iv),
    ciphertextBase64: base64Encode(new Uint8Array(ciphertext)),
  };
}

export async function decryptCredentials(
  masterSecret: string,
  channelId: string,
  stored: EncryptedFastmailCredentials,
): Promise<FastmailCredentials> {
  try {
    const plaintext = await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: base64Decode(stored.ivBase64),
        additionalData: utf8Encode(channelId),
      },
      await tokenKey(masterSecret),
      base64Decode(stored.ciphertextBase64),
    );
    return { accountId: stored.accountId, token: utf8Decode(new Uint8Array(plaintext)) };
  } catch {
    throw new InboxCheckError("decryptFailed");
  }
}

/**
 * Decides whether new mail deserves an alert. This is the only place that knows the rule,
 * so per-label notification rules would go here.
 */
export function shouldAlert(mail: NewMail): boolean {
  return mail.emails.some((email) => email.mailboxIds.includes(mail.inboxId));
}

type MethodCall = [name: string, args: Record<string, unknown>, id: string];

async function callFastmail(
  credentials: FastmailCredentials,
  methodCalls: MethodCall[],
  fetchFn: typeof fetch,
): Promise<Map<string, Record<string, unknown>>> {
  let body: { methodResponses?: MethodCall[] };
  try {
    const response = await fetchFn(FASTMAIL_API_URL, {
      method: "POST",
      headers: {
        authorization: `Bearer ${credentials.token}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({
        using: ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
        methodCalls,
      }),
      redirect: "manual",
      signal: AbortSignal.timeout(FASTMAIL_TIMEOUT_MS),
    });
    if (!response.ok) {
      await response.body?.cancel();
      throw new InboxCheckError(`http${response.status}`);
    }
    body = await response.json();
  } catch (error) {
    if (error instanceof InboxCheckError) throw error;
    const timedOut = error instanceof Error && error.name === "TimeoutError";
    throw new InboxCheckError(timedOut ? "timeout" : "requestFailed");
  }

  const results = new Map<string, Record<string, unknown>>();
  for (const [name, args, id] of body?.methodResponses ?? []) {
    if (name === "error") {
      throw new InboxCheckError(
        args.type === "cannotCalculateChanges" ? "cannotCalculateChanges" : "methodError",
      );
    }
    results.set(id, args);
  }
  return results;
}

/** Fetches the current Email state, from which later checks look for new mail. */
export async function fetchEmailState(
  credentials: FastmailCredentials,
  fetchFn: typeof fetch,
): Promise<string> {
  const results = await callFastmail(
    credentials,
    [["Email/get", { accountId: credentials.accountId, ids: [], properties: ["id"] }, "get"]],
    fetchFn,
  );
  const state = results.get("get")?.state;
  if (typeof state !== "string") throw new InboxCheckError("badResponse");
  return state;
}

/**
 * Lists the mail that arrived since `sinceState`. Asks only for mailbox IDs and keywords,
 * never for senders, subjects or content.
 */
export async function fetchNewMail(
  credentials: FastmailCredentials,
  sinceState: string,
  fetchFn: typeof fetch,
): Promise<NewMail> {
  const { accountId } = credentials;
  const emails: NewMail["emails"] = [];
  let emailState = sinceState;

  for (let page = 0; page < MAX_CHANGE_PAGES; page++) {
    const results = await callFastmail(
      credentials,
      [
        ["Email/changes", { accountId, sinceState: emailState }, "changes"],
        [
          "Email/get",
          {
            accountId,
            "#ids": { resultOf: "changes", name: "Email/changes", path: "/created" },
            properties: ["id", "mailboxIds", "keywords"],
          },
          "get",
        ],
        ["Mailbox/query", { accountId, filter: { role: "inbox" } }, "inbox"],
      ],
      fetchFn,
    );

    const changes = results.get("changes");
    const list = results.get("get")?.list;
    const inboxId = (results.get("inbox")?.ids as unknown[] | undefined)?.[0];
    if (
      typeof changes?.newState !== "string" ||
      !Array.isArray(list) ||
      typeof inboxId !== "string"
    ) {
      throw new InboxCheckError("badResponse");
    }

    for (const email of list as {
      mailboxIds?: Record<string, boolean>;
      keywords?: Record<string, boolean>;
    }[]) {
      // A draft being written is a new email too, but it did not arrive.
      if (email.keywords?.$draft) continue;
      emails.push({ mailboxIds: Object.keys(email.mailboxIds ?? {}) });
    }
    emailState = changes.newState;
    if (!changes.hasMoreChanges) return { emailState, emails, inboxId };
  }
  throw new InboxCheckError("tooManyChanges");
}
