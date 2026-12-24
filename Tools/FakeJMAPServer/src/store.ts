import { randomBytes, randomUUID } from "node:crypto";
import type { ServerResponse } from "node:http";
import {
  buildSeedData,
  createStoredEmailFromSpec,
  DEFAULT_SEED_TIME_MS,
  recomputeMailboxCounts,
} from "./seed.ts";
import type { EmailSeedSpec } from "./seed.ts";
import type {
  ChangeEntry,
  ContactCard,
  EmailAddress,
  EmailSubmission,
  FixtureAsset,
  Identity,
  JMAPDataType,
  Mailbox,
  PushSubscription,
  RecordedPush,
  RecordedTrackerHit,
  RecordedUnsubHit,
  StoredBlob,
  StoredEmail,
  TestConfig,
  Thread,
} from "./types.ts";
import { encryptWebPushPayload } from "./webpush.ts";

export interface SSESubscriber {
  id: string;
  res: ServerResponse;
  types: Set<string> | null; // null means all types
  closeAfter: "state" | "no";
}

export const ALL_DATA_TYPES: JMAPDataType[] = [
  "Mailbox",
  "Thread",
  "Email",
  "EmailSubmission",
  "Identity",
  "ContactCard",
  "PushSubscription",
];

export const DEFAULT_DEVICE_MASTER_SECRET = "fastermail-fake-dev-master-secret";

export function defaultTestConfig(): TestConfig {
  return {
    latencyMs: 0,
    mailboxMode: "labels",
    failNextStatus: null,
    failNextRetryAfter: null,
    commitThenDrop: false,
    cannotCalculateChangesTypes: [],
    maxObjectsInGet: 50,
    maxCallsInRequest: 16,
    maxSizeRequest: 10_000_000,
    maxDelayedSend: 2_592_000,
    enableContacts: true,
    deviceMasterSecret: DEFAULT_DEVICE_MASTER_SECRET,
    deviceKeys: {},
    proxyUseFakeClock: false,
  };
}

export class AccountStore {
  readonly accountId: string;
  readonly token: string;
  private baseUrl: string;
  private readonly fixtures: Record<string, FixtureAsset>;

  mailboxes!: Map<string, Mailbox>;
  threads!: Map<string, Thread>;
  emails!: Map<string, StoredEmail>;
  submissions!: Map<string, EmailSubmission>;
  identities!: Map<string, Identity>;
  contacts!: Map<string, ContactCard>;
  blobs!: Map<string, StoredBlob>;
  pushSubscriptions!: Map<string, PushSubscription>;

  states!: Record<JMAPDataType, number>;
  changeLogs!: Record<JMAPDataType, ChangeEntry[]>;
  sessionStateCounter: number = 1;
  resetEpoch: number = 0;
  nowMs: number = DEFAULT_SEED_TIME_MS;
  config: TestConfig = defaultTestConfig();

  sseSubscribers: Map<string, SSESubscriber> = new Map();
  recordedPushes: RecordedPush[] = [];
  recordedTrackerHits: RecordedTrackerHit[] = [];
  recordedUnsubHits: RecordedUnsubHit[] = [];

  private idSeq: number = 1000;

  constructor(
    accountId: string,
    token: string,
    baseUrl: string,
    fixtures: Record<string, FixtureAsset>,
  ) {
    this.accountId = accountId;
    this.token = token;
    this.baseUrl = baseUrl;
    this.fixtures = fixtures;
    this.reset();
  }

  setBaseUrl(url: string): void {
    const prev = this.baseUrl;
    this.baseUrl = url;
    if (prev !== url && this.states && this.states.Email === 1) {
      // Re-seed if still untouched so URLs inside seed HTML match listening port
      this.reset();
    }
  }

  getBaseUrl(): string {
    return this.baseUrl;
  }

  nextId(prefix: string): string {
    this.idSeq++;
    return `${prefix}-${this.idSeq}`;
  }

  nowIso(): string {
    return new Date(this.nowMs).toISOString();
  }

  stateToken(type: JMAPDataType): string {
    return this.stateTokenFor(type, this.states[type]);
  }

  stateTokenFor(type: JMAPDataType, stateNum: number): string {
    return `${type.toLowerCase()}-r${this.resetEpoch}-s${stateNum}`;
  }

  parseStateToken(type: JMAPDataType, token: string): number | null {
    const prefix = `${type.toLowerCase()}-r${this.resetEpoch}-s`;
    if (!token.startsWith(prefix)) return null;
    const num = Number(token.slice(prefix.length));
    if (!Number.isInteger(num) || num < 1) return null;
    return num;
  }

  reset(): void {
    this.destroyAllSSE();
    this.resetEpoch++;
    const seeded = buildSeedData(this.accountId, this.baseUrl, this.fixtures);
    this.mailboxes = seeded.mailboxes;
    this.threads = seeded.threads;
    this.emails = seeded.emails;
    this.submissions = seeded.submissions;
    this.identities = seeded.identities;
    this.contacts = seeded.contacts;
    this.blobs = seeded.blobs;
    this.pushSubscriptions = new Map();

    this.states = {
      Mailbox: 1,
      Thread: 1,
      Email: 1,
      EmailSubmission: 1,
      Identity: 1,
      ContactCard: 1,
      PushSubscription: 1,
    };
    this.changeLogs = {
      Mailbox: [],
      Thread: [],
      Email: [],
      EmailSubmission: [],
      Identity: [],
      ContactCard: [],
      PushSubscription: [],
    };
    this.nowMs = DEFAULT_SEED_TIME_MS;
    this.config = defaultTestConfig();
    this.recordedPushes = [];
    this.recordedTrackerHits = [];
    this.recordedUnsubHits = [];
    this.idSeq = 1000;
    this.sessionStateCounter++;
  }

  recordChange(
    type: JMAPDataType,
    delta: { created?: string[]; updated?: string[]; destroyed?: string[] },
  ): string {
    const created = delta.created ?? [];
    const updated = delta.updated ?? [];
    const destroyed = delta.destroyed ?? [];
    if (created.length === 0 && updated.length === 0 && destroyed.length === 0) {
      return this.stateToken(type);
    }
    this.states[type]++;
    this.changeLogs[type].push({
      state: this.states[type],
      created,
      updated,
      destroyed,
    });
    return this.stateToken(type);
  }

  emitStateChange(changedTypes: JMAPDataType[], options?: { fireEmailDeliveryPush?: boolean }): void {
    if (changedTypes.length === 0) return;

    const typeStateMap: Record<string, string> = {};
    for (const t of changedTypes) {
      typeStateMap[t] = this.stateToken(t);
    }

    const payload = {
      "@type": "StateChange",
      changed: {
        [this.accountId]: typeStateMap,
      },
    };

    // Deliver to SSE subscribers
    for (const [subId, sub] of this.sseSubscribers.entries()) {
      const filtered: Record<string, string> = {};
      for (const [t, st] of Object.entries(typeStateMap)) {
        if (!sub.types || sub.types.has(t)) {
          filtered[t] = st;
        }
      }
      if (Object.keys(filtered).length === 0) continue;

      const eventPayload = {
        "@type": "StateChange",
        changed: {
          [this.accountId]: filtered,
        },
      };
      try {
        sub.res.write(`event: state\ndata: ${JSON.stringify(eventPayload)}\n\n`);
        if (sub.closeAfter === "state") {
          sub.res.end();
          this.sseSubscribers.delete(subId);
        }
      } catch {
        this.sseSubscribers.delete(subId);
      }
    }

    // Deliver to verified PushSubscriptions
    this.expirePushSubscriptions();
    for (const pushSub of this.pushSubscriptions.values()) {
      if (!pushSub._verified) continue;
      const wantsEmailDelivery =
        options?.fireEmailDeliveryPush &&
        (pushSub.types === null || pushSub.types.includes("EmailDelivery"));

      const matchingTypes: Record<string, string> = {};
      for (const [t, st] of Object.entries(typeStateMap)) {
        if (pushSub.types === null || pushSub.types.includes(t)) {
          matchingTypes[t] = st;
        }
      }
      if (wantsEmailDelivery) {
        matchingTypes["EmailDelivery"] = this.stateToken("Email");
      }
      if (Object.keys(matchingTypes).length === 0) continue;

      const pushPayload = {
        "@type": "StateChange",
        changed: {
          [this.accountId]: matchingTypes,
        },
      };
      void this.dispatchPushWebhook(pushSub, "StateChange", pushPayload);
    }
  }

  async dispatchPushWebhook(
    sub: PushSubscription,
    type: "PushVerification" | "StateChange",
    payload: Record<string, unknown>,
  ): Promise<void> {
    const record: RecordedPush = {
      timestamp: this.nowIso(),
      subscriptionId: sub.id,
      url: sub.url,
      type,
      encrypted: Boolean(sub.keys),
      statusCode: null,
      payloadPreview: payload,
    };
    this.recordedPushes.push(record);

    try {
      const jsonBuf = Buffer.from(JSON.stringify(payload), "utf8");
      const headers: Record<string, string> = {
        "User-Agent": "Fastermail-FakeJMAPServer/1.0",
      };
      let body: Buffer = jsonBuf;

      if (sub.keys) {
        body = encryptWebPushPayload(jsonBuf, sub.keys);
        headers["Content-Type"] = "application/octet-stream";
        headers["Content-Encoding"] = "aes128gcm";
        headers["TTL"] = "86400";
      } else {
        headers["Content-Type"] = "application/json";
      }

      const resp = await fetch(sub.url, {
        method: "POST",
        headers,
        body: new Uint8Array(body),
      });
      record.statusCode = resp.status;
    } catch (err) {
      record.error = err instanceof Error ? err.message : String(err);
    }
  }

  /**
   * Destroys an email and keeps Thread membership strictly consistent.
   */
  destroyEmail(
    emailId: string,
  ): { threadId: string; threadDestroyed: boolean; mailboxIds: string[] } | null {
    const email = this.emails.get(emailId);
    if (!email) return null;
    const mailboxIds = Object.keys(email.mailboxIds);
    this.emails.delete(emailId);

    let threadDestroyed = false;
    const th = this.threads.get(email.threadId);
    if (th) {
      th.emailIds = th.emailIds.filter((eid) => eid !== emailId);
      if (th.emailIds.length === 0) {
        this.threads.delete(th.id);
        threadDestroyed = true;
      }
    }
    return { threadId: email.threadId, threadDestroyed, mailboxIds };
  }

  /**
   * Advances pending FUTURERELEASE submissions whose sendAt <= nowMs to "final",
   * and expires any PushSubscriptions past their expires timestamp.
   */
  reconcileTimeDependentState(): {
    finalizedSubmissions: string[];
    expiredSubscriptions: string[];
  } {
    const finalizedSubmissions: string[] = [];
    const updatedEmails: string[] = [];

    for (const sub of this.submissions.values()) {
      if (sub.undoStatus === "pending" && Date.parse(sub.sendAt) <= this.nowMs) {
        sub.undoStatus = "final";
        const rcptStatus: NonNullable<EmailSubmission["deliveryStatus"]> = {};
        for (const r of sub.envelope?.rcptTo ?? []) {
          rcptStatus[r.email] = {
            smtpReply: "250 2.0.0 Ok: queued as fake-jmap",
            delivered: "yes",
            displayed: "unknown",
          };
        }
        sub.deliveryStatus = rcptStatus;
        finalizedSubmissions.push(sub.id);

        // Move email from Scheduled to Sent if it was parked in Scheduled
        const email = this.emails.get(sub.emailId);
        if (email && email.mailboxIds["mb-scheduled"]) {
          delete email.mailboxIds["mb-scheduled"];
          email.mailboxIds["mb-sent"] = true;
          updatedEmails.push(email.id);
        }
      }
    }

    const changedTypes: JMAPDataType[] = [];
    if (finalizedSubmissions.length > 0) {
      this.recordChange("EmailSubmission", { updated: finalizedSubmissions });
      changedTypes.push("EmailSubmission");
    }
    if (updatedEmails.length > 0) {
      recomputeMailboxCounts(this.mailboxes, this.emails);
      this.recordChange("Email", { updated: updatedEmails });
      this.recordChange("Mailbox", { updated: ["mb-scheduled", "mb-sent"] });
      changedTypes.push("Email", "Mailbox");
    }

    const expiredSubscriptions = this.expirePushSubscriptions();
    if (expiredSubscriptions.length > 0) {
      changedTypes.push("PushSubscription");
    }

    if (changedTypes.length > 0) {
      this.emitStateChange(changedTypes);
    }

    return { finalizedSubmissions, expiredSubscriptions };
  }

  expirePushSubscriptions(): string[] {
    const expired: string[] = [];
    for (const [id, sub] of this.pushSubscriptions.entries()) {
      if (sub.expires && Date.parse(sub.expires) <= this.nowMs) {
        this.pushSubscriptions.delete(id);
        expired.push(id);
      }
    }
    if (expired.length > 0) {
      this.recordChange("PushSubscription", { destroyed: expired });
    }
    return expired;
  }

  advanceTime(seconds: number): {
    now: string;
    finalizedSubmissions: string[];
    expiredSubscriptions: string[];
  } {
    this.nowMs += seconds * 1000;
    const res = this.reconcileTimeDependentState();
    return {
      now: this.nowIso(),
      ...res,
    };
  }

  /**
   * Injects a new incoming email via POST /__test/deliver, advances states,
   * emits SSE StateChange, and fires EmailDelivery push webhooks.
   */
  deliverEmail(input: {
    subject?: string;
    from?: EmailAddress[] | string;
    to?: EmailAddress[] | string;
    textBody?: string;
    htmlBody?: string;
    mailboxId?: string;
    mailboxIds?: Record<string, boolean>;
    threadId?: string;
    keywords?: Record<string, boolean>;
    receivedAt?: string;
    extraHeaders?: Array<{ name: string; value: string }>;
    attachments?: Array<{ fixtureKey: string; name?: string }>;
  }): StoredEmail {
    const id = this.nextId("em");
    const threadId = input.threadId ?? this.nextId("th");
    const mailboxIds =
      input.mailboxIds ?? { [input.mailboxId ?? "mb-inbox"]: true };

    const parseAddr = (val: EmailAddress[] | string | undefined, fallback: EmailAddress[]): EmailAddress[] => {
      if (!val) return fallback;
      if (typeof val === "string") return [{ name: null, email: val }];
      return val;
    };

    const spec: EmailSeedSpec = {
      id,
      threadId,
      mailboxIds,
      keywords: input.keywords ?? {},
      receivedAt: input.receivedAt ?? this.nowIso(),
      messageId: `${id}@delivered.fastermail.test`,
      from: parseAddr(input.from, [{ name: "Alice Chen", email: "alice@fastermail.test" }]),
      to: parseAddr(input.to, [{ name: "David Sansome", email: "david@fastermail.test" }]),
      subject: input.subject ?? `Delivered message ${id}`,
      textBody: input.textBody ?? `Body of delivered test email ${id}.`,
      htmlBody: input.htmlBody,
      extraHeaders: input.extraHeaders,
      attachments: input.attachments,
    };

    const email = createStoredEmailFromSpec(this.accountId, spec, this.blobs);
    this.emails.set(email.id, email);

    let thread = this.threads.get(threadId);
    const isNewThread = !thread;
    if (!thread) {
      thread = { id: threadId, emailIds: [email.id] };
      this.threads.set(threadId, thread);
    } else {
      thread.emailIds.push(email.id);
    }

    recomputeMailboxCounts(this.mailboxes, this.emails);

    this.recordChange("Email", { created: [email.id] });
    this.recordChange("Thread", isNewThread ? { created: [threadId] } : { updated: [threadId] });
    this.recordChange("Mailbox", { updated: Object.keys(mailboxIds) });

    this.emitStateChange(["Email", "Thread", "Mailbox"], { fireEmailDeliveryPush: true });
    return email;
  }

  /**
   * Adds, changes and deletes identities as another client would, via POST /__test/identities.
   * With `silent` no StateChange is sent, so that the client doesn't sync at once.
   */
  changeIdentities(input: {
    put: Array<Partial<Identity> & { id: string; email: string }>;
    destroy: string[];
    silent: boolean;
  }): void {
    const created = input.put.filter((i) => !this.identities.has(i.id)).map((i) => i.id);
    const updated = input.put.filter((i) => this.identities.has(i.id)).map((i) => i.id);
    for (const identity of input.put) {
      this.identities.set(identity.id, {
        name: "",
        replyTo: null,
        bcc: null,
        textSignature: "",
        htmlSignature: "",
        mayDelete: true,
        ...this.identities.get(identity.id),
        ...identity,
      });
    }
    const destroyed = input.destroy.filter((id) => this.identities.delete(id));
    this.recordChange("Identity", { created, updated, destroyed });
    if (!input.silent) this.emitStateChange(["Identity"]);
  }

  recomputeMailboxes(): void {
    recomputeMailboxCounts(this.mailboxes, this.emails);
  }

  destroyAllSSE(): void {
    for (const sub of this.sseSubscribers.values()) {
      try {
        sub.res.end();
      } catch {
        // ignore
      }
    }
    this.sseSubscribers.clear();
  }
}

export class ServerRegistry {
  private readonly accountsById: Map<string, AccountStore> = new Map();
  private readonly accountsByToken: Map<string, AccountStore> = new Map();
  private baseUrl: string;
  private readonly fixtures: Record<string, FixtureAsset>;
  private accountCounter: number = 1;

  constructor(baseUrl: string, fixtures: Record<string, FixtureAsset>) {
    this.baseUrl = baseUrl;
    this.fixtures = fixtures;
    // Seed default account acc-1 / fake-dev-token
    const defaultAccount = new AccountStore("acc-1", "fake-dev-token", baseUrl, fixtures);
    this.accountsById.set(defaultAccount.accountId, defaultAccount);
    this.accountsByToken.set(defaultAccount.token, defaultAccount);
  }

  setBaseUrl(url: string): void {
    this.baseUrl = url;
    for (const acc of this.accountsById.values()) {
      acc.setBaseUrl(url);
    }
  }

  getBaseUrl(): string {
    return this.baseUrl;
  }

  getFixtures(): Record<string, FixtureAsset> {
    return this.fixtures;
  }

  createAccount(custom?: { accountId?: string; token?: string }): AccountStore {
    this.accountCounter++;
    const accountId = custom?.accountId ?? `acc-${this.accountCounter}-${randomUUID().slice(0, 8)}`;
    const token = custom?.token ?? `tok-${randomBytes(16).toString("hex")}`;
    if (this.accountsById.has(accountId)) {
      throw new Error(`Account ${accountId} already exists`);
    }
    const store = new AccountStore(accountId, token, this.baseUrl, this.fixtures);
    this.accountsById.set(accountId, store);
    this.accountsByToken.set(token, store);
    return store;
  }

  getByToken(token: string | null): AccountStore | null {
    if (!token) return null;
    return this.accountsByToken.get(token) ?? null;
  }

  getById(accountId: string | null): AccountStore | null {
    if (!accountId) return null;
    return this.accountsById.get(accountId) ?? null;
  }

  getDefaultAccount(): AccountStore {
    return this.accountsById.get("acc-1")!;
  }

  closeAll(): void {
    for (const acc of this.accountsById.values()) {
      acc.destroyAllSSE();
    }
  }
}
