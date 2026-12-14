import type { CachedApnsJwt } from "./apnsTokenDO.js";
import { base64UrlEncode, sha256, utf8Encode } from "./crypto.js";
import {
  DEFAULT_APNS_TOPIC,
  MAX_APNS_PAYLOAD_BYTES,
  type ApnsEnvironment,
  type ApnsSendResult,
  type Env,
} from "./types.js";

export interface AlertPushInput {
  channelId: string;
  deviceToken: string;
  apnsEnvironment: ApnsEnvironment;
  ciphertextBase64: string;
  contentEncoding?: string;
  encryption?: string;
  cryptoKey?: string;
  collapseId?: string;
  nowSeconds?: number;
}

export interface SyncPushInput {
  channelId: string;
  deviceToken: string;
  apnsEnvironment: ApnsEnvironment;
  collapseId?: string;
  nowSeconds?: number;
}

// Per-isolate JWT cache keyed by keyId+teamId so concurrent pushes avoid a
// singleton DO round-trip on every single delivery while still rotating cleanly.
let isolateJwtCache: { cacheKey: string; record: CachedApnsJwt } | null = null;

export function resetIsolateJwtCache(): void {
  isolateJwtCache = null;
}

export function getApnsBaseUrl(apnsEnvironment: ApnsEnvironment): string {
  return apnsEnvironment === "sandbox"
    ? "https://api.sandbox.push.apple.com"
    : "https://api.push.apple.com";
}

/**
 * Derives a non-secret 16-char channel hint so bearer webhook `channelId`
 * secrets are NEVER exposed in APNs payloads or Apple logs.
 */
export async function deriveChannelHint(channelId: string): Promise<string> {
  const digest = await sha256(utf8Encode(`hint-v1|${channelId}`));
  return base64UrlEncode(digest).slice(0, 16);
}

/**
 * Fetches the cached ES256 provider JWT, checking per-isolate memory first
 * and falling back to the singleton `ApnsTokenDO` on miss or expiry.
 */
export async function fetchSingletonApnsJwt(
  env: Env,
  nowSeconds = Math.floor(Date.now() / 1000),
): Promise<string> {
  const cacheKey = `${env.APNS_TEAM_ID}:${env.APNS_KEY_ID}`;
  if (
    isolateJwtCache &&
    isolateJwtCache.cacheKey === cacheKey &&
    nowSeconds < isolateJwtCache.record.expiresAt
  ) {
    return isolateJwtCache.record.token;
  }

  const id = env.APNS_TOKEN_DO.idFromName("singleton");
  const stub = env.APNS_TOKEN_DO.get(id);
  const res = await stub.fetch("https://apns-token.internal/token", {
    method: "GET",
  });
  if (!res.ok) {
    const body = await res.text().catch(() => "");
    throw new Error(`ApnsTokenDO failed (${res.status}): ${body}`);
  }
  const data = (await res.json()) as Partial<CachedApnsJwt>;
  if (!data.token || typeof data.expiresAt !== "number" || typeof data.issuedAt !== "number") {
    throw new Error("ApnsTokenDO returned invalid token record");
  }

  isolateJwtCache = {
    cacheKey,
    record: {
      token: data.token,
      issuedAt: data.issuedAt,
      expiresAt: data.expiresAt,
    },
  };
  return data.token;
}

async function invalidateSingletonApnsJwt(
  env: Env,
  staleToken: string,
  force: boolean,
): Promise<string | null> {
  isolateJwtCache = null;
  const id = env.APNS_TOKEN_DO.idFromName("singleton");
  const stub = env.APNS_TOKEN_DO.get(id);
  const res = await stub.fetch("https://apns-token.internal/invalidate", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ staleToken, force }),
  });
  if (!res.ok) return null;
  const data = (await res.json()) as {
    invalidated?: boolean;
    token?: CachedApnsJwt;
  };
  if (data.token?.token) {
    isolateJwtCache = {
      cacheKey: `${env.APNS_TEAM_ID}:${env.APNS_KEY_ID}`,
      record: data.token,
    };
    return data.token.token;
  }
  return null;
}

/**
 * Builds the strict alert APNs JSON payload containing mutable-content + generic
 * placeholder alert + opaque RFC 8291 ciphertext in userInfo (`fm`).
 * Uses a non-secret `channelHint` (never the raw bearer `channelId`).
 * Enforces APNs' 4096-byte payload limit by returning `null` if oversized so
 * callers reject with HTTP 413 instead of stripping ciphertext (`truncated: true`).
 */
export async function buildAlertApnsPayload(params: {
  channelId: string;
  ciphertextBase64: string;
  contentEncoding?: string;
  encryption?: string;
  cryptoKey?: string;
}): Promise<string | null> {
  const channelHint = await deriveChannelHint(params.channelId);
  const fm: Record<string, unknown> = {
    v: 1,
    channelHint,
    kind: "alert",
    ciphertext: params.ciphertextBase64,
  };
  if (params.contentEncoding) fm.contentEncoding = params.contentEncoding;
  if (params.encryption) fm.encryption = params.encryption;
  if (params.cryptoKey) fm.cryptoKey = params.cryptoKey;

  const fullPayload = JSON.stringify({
    aps: {
      "mutable-content": 1,
      alert: {
        title: "Fastermail",
        body: "New message received",
      },
    },
    fm,
  });

  if (utf8Encode(fullPayload).byteLength <= MAX_APNS_PAYLOAD_BYTES) {
    return fullPayload;
  }

  return null;
}

/**
 * Builds the strict background silent sync APNs JSON payload.
 * NEVER includes `alert` or `mutable-content`, and never leaks raw `channelId`.
 */
export async function buildSyncApnsPayload(channelId: string): Promise<string> {
  const channelHint = await deriveChannelHint(channelId);
  return JSON.stringify({
    aps: {
      "content-available": 1,
    },
    fm: {
      v: 1,
      channelHint,
      kind: "sync",
    },
  });
}

/**
 * For alerts, produces a per-delivery collapse ID (so retries of the same payload
 * deduplicate without distinct emails overwriting each other in Notification Center).
 * For silent background syncs, produces a non-secret channel-scoped collapse ID.
 */
async function makeAlertCollapseId(
  ciphertextBase64: string,
  override?: string,
): Promise<string> {
  if (override?.trim()) {
    return override.trim().slice(0, 64);
  }
  const digest = await sha256(utf8Encode(ciphertextBase64 || crypto.randomUUID()));
  return `alert-${base64UrlEncode(digest).slice(0, 24)}`;
}

async function makeSyncCollapseId(
  channelId: string,
  override?: string,
): Promise<string> {
  if (override?.trim()) {
    return override.trim().slice(0, 64);
  }
  const hint = await deriveChannelHint(channelId);
  return `sync-${hint}`;
}

function parseRetryAfterSeconds(header: string | null): number | undefined {
  if (!header) return undefined;
  const trimmed = header.trim();
  if (/^\d+$/.test(trimmed)) {
    const secs = Number.parseInt(trimmed, 10);
    return secs > 0 ? secs : undefined;
  }
  const dateMs = Date.parse(trimmed);
  if (!Number.isNaN(dateMs)) {
    const delta = Math.ceil((dateMs - Date.now()) / 1000);
    return delta > 0 ? delta : undefined;
  }
  return undefined;
}

async function sendRawApnsRequest(
  env: Env,
  jwt: string,
  params: {
    deviceToken: string;
    apnsEnvironment: ApnsEnvironment;
    pushType: "alert" | "background";
    priority: "10" | "5";
    collapseId: string;
    expirationSeconds: number;
    payloadJson: string;
  },
  fetchFn: typeof fetch,
): Promise<ApnsSendResult> {
  const topic = env.APNS_TOPIC?.trim() || DEFAULT_APNS_TOPIC;
  const apnsBaseUrl = getApnsBaseUrl(params.apnsEnvironment);
  const directTargetUrl = `${apnsBaseUrl}/3/device/${encodeURIComponent(params.deviceToken)}`;

  const headers = new Headers({
    authorization: `bearer ${jwt}`,
    "apns-topic": topic,
    "apns-push-type": params.pushType,
    "apns-priority": params.priority,
    "apns-collapse-id": params.collapseId,
    "apns-expiration": String(params.expirationSeconds),
    "content-type": "application/json",
  });

  let fetchUrl = directTargetUrl;
  if (env.FASTERMAIL_APNS_FORWARDER_URL?.trim()) {
    fetchUrl = env.FASTERMAIL_APNS_FORWARDER_URL.trim();
    headers.set("x-apns-target-url", directTargetUrl);
    headers.set("x-apns-environment", params.apnsEnvironment);
    if (env.FASTERMAIL_APNS_FORWARDER_AUTH?.trim()) {
      headers.set("x-forwarder-auth", env.FASTERMAIL_APNS_FORWARDER_AUTH.trim());
    }
  }

  const response = await fetchFn(fetchUrl, {
    method: "POST",
    headers,
    body: params.payloadJson,
  });

  const apnsId = response.headers.get("apns-id") ?? undefined;
  if (response.status === 200) {
    return { ok: true, status: 200, apnsId };
  }

  let reason: string | undefined;
  try {
    const errBody = (await response.json()) as { reason?: string };
    if (typeof errBody.reason === "string") {
      reason = errBody.reason;
    }
  } catch {
    // non-JSON error body
  }

  const shouldDeleteChannel =
    response.status === 410 ||
    reason === "Unregistered" ||
    reason === "BadDeviceToken" ||
    reason === "DeviceTokenNotForTopic";

  const shouldRefreshToken =
    response.status === 403 &&
    (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken");

  const shouldBackoff = response.status === 429 || response.status === 503;
  const retryAfterSeconds = parseRetryAfterSeconds(
    response.headers.get("retry-after"),
  );

  return {
    ok: false,
    status: response.status,
    apnsId,
    reason,
    shouldDeleteChannel,
    shouldBackoff,
    shouldRefreshToken,
    retryAfterSeconds,
  };
}

async function dispatchToApns(
  env: Env,
  params: {
    deviceToken: string;
    apnsEnvironment: ApnsEnvironment;
    pushType: "alert" | "background";
    priority: "10" | "5";
    collapseId: string;
    expirationSeconds: number;
    payloadJson: string;
    nowSeconds: number;
  },
  fetchFn: typeof fetch = fetch,
): Promise<ApnsSendResult> {
  const jwt = await fetchSingletonApnsJwt(env, params.nowSeconds);
  const firstResult = await sendRawApnsRequest(env, jwt, params, fetchFn);

  if (firstResult.shouldRefreshToken) {
    const force = firstResult.reason === "InvalidProviderToken";
    const freshJwt = await invalidateSingletonApnsJwt(env, jwt, force);
    if (freshJwt && freshJwt !== jwt) {
      return sendRawApnsRequest(env, freshJwt, params, fetchFn);
    }
  }

  return firstResult;
}

export async function sendAlertPush(
  env: Env,
  input: AlertPushInput,
  fetchFn: typeof fetch = fetch,
): Promise<ApnsSendResult> {
  const nowSeconds = input.nowSeconds ?? Math.floor(Date.now() / 1000);
  const payloadJson = await buildAlertApnsPayload({
    channelId: input.channelId,
    ciphertextBase64: input.ciphertextBase64,
    contentEncoding: input.contentEncoding,
    encryption: input.encryption,
    cryptoKey: input.cryptoKey,
  });
  if (payloadJson === null) {
    return {
      ok: false,
      status: 413,
      reason: "PayloadTooLarge",
    };
  }
  const collapseId = await makeAlertCollapseId(
    input.ciphertextBase64,
    input.collapseId,
  );

  return dispatchToApns(
    env,
    {
      deviceToken: input.deviceToken,
      apnsEnvironment: input.apnsEnvironment,
      pushType: "alert",
      priority: "10",
      collapseId,
      expirationSeconds: nowSeconds + 24 * 60 * 60, // 24 hours
      payloadJson,
      nowSeconds,
    },
    fetchFn,
  );
}

export async function sendSyncPush(
  env: Env,
  input: SyncPushInput,
  fetchFn: typeof fetch = fetch,
): Promise<ApnsSendResult> {
  const nowSeconds = input.nowSeconds ?? Math.floor(Date.now() / 1000);
  const payloadJson = await buildSyncApnsPayload(input.channelId);
  const collapseId = await makeSyncCollapseId(input.channelId, input.collapseId);

  return dispatchToApns(
    env,
    {
      deviceToken: input.deviceToken,
      apnsEnvironment: input.apnsEnvironment,
      pushType: "background",
      priority: "5",
      collapseId,
      expirationSeconds: nowSeconds + 60 * 60, // 1 hour
      payloadJson,
      nowSeconds,
    },
    fetchFn,
  );
}
