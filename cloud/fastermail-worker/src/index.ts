import {
  checkDevAttestBypass,
  computeAssertionClientDataHash,
} from "./appAttest.js";
import { ApnsTokenDO } from "./apnsTokenDO.js";
import {
  base64Encode,
  base64UrlEncode,
  deriveDeviceKey,
  generateHighEntropyChannelId,
  utf8Decode,
} from "./crypto.js";
import { parseFastmailCredentials } from "./inboxCheck.js";
import { jsonResponse, readBoundedBytes } from "./http.js";
import { handleImageProxy, type ImageProxyDeps } from "./imageProxy.js";
import { PushChannelDO } from "./pushChannelDO.js";
import { handleSiteIcon } from "./siteIcon.js";
import {
  isDeviceDenied,
  parsePositiveInt,
  SlidingWindowRateLimiter,
} from "./ssrf.js";
import {
  type ActivateRequestBody,
  type ApnsEnvironment,
  type ChannelType,
  type Env,
  type RegisterRequestBody,
} from "./types.js";
import { handleUnsubProxy, type UnsubProxyDeps } from "./unsubProxy.js";

export { ApnsTokenDO, PushChannelDO };

const CHANNEL_ID_REGEX = /^[A-Za-z0-9_-]{22,128}$/; // >= 128 bits of base64url entropy
const DEVICE_ID_REGEX = /^[A-Za-z0-9._-]{4,128}$/;
const DEVICE_TOKEN_REGEX = /^[0-9a-fA-F]{64,256}$/;
const KEY_ID_REGEX = /^[A-Za-z0-9+/=_-]{16,128}$/;
const DEFAULT_REGISTER_RATE_LIMIT_PER_MIN = 20;
const RATE_WINDOW_MS = 60_000;
const MAX_CONTROL_JSON_BYTES = 16 * 1024;
const MAX_ATTESTATION_JSON_BYTES = 32 * 1024;

/**
 * Fields that must never be sent to the Worker: the push payload keys, and a Fastmail token
 * anywhere but in `fastmail`, which is stored encrypted.
 */
const FORBIDDEN_FIELDS = new Set([
  "fastmailToken",
  "apiToken",
  "jmapToken",
  "bearerToken",
  "authSecret",
  "privateKey",
  "p256dhPrivateKey",
  "rfc8291PrivateKey",
]);

export const defaultRegisterRateLimiter = new SlidingWindowRateLimiter();

export interface WorkerDeps {
  imageProxy?: ImageProxyDeps;
  unsubProxy?: UnsubProxyDeps;
  registerRateLimiter?: SlidingWindowRateLimiter;
  nowMs?: () => number;
}

interface ChannelAuthMeta {
  exists: boolean;
  deviceId?: string;
  attestedKeyId?: string;
}

interface AuthenticatedCaller {
  ok: true;
  mode: "dev-bypass" | "app-attest";
  keyId: string;
  /** Server-bound deviceId in app-attest mode (never client-chosen). */
  deviceId?: string;
}

interface UnauthenticatedCaller {
  ok: false;
  error: string;
}

function getAttestDOStub(env: Env, keyId: string): DurableObjectStub {
  return env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(`attest:${keyId}`));
}

async function fetchChannelAuthMeta(
  env: Env,
  channelId: string,
): Promise<ChannelAuthMeta> {
  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  const res = await stub.fetch("https://push-channel.internal/channel-auth", {
    method: "GET",
  });
  if (res.status === 404) {
    return { exists: false };
  }
  return (await res.json()) as ChannelAuthMeta;
}

/**
 * Authenticates a client request via either:
 * 1) Dev bypass header (ONLY when `DEV_MODE === "true"` and `FASTERMAIL_DEV_ATTEST_BYPASS_SECRET` matches), OR
 * 2) Atomic DO-side App Attest assertion verification + monotonic counter CAS against the
 *    server-stored attested key (`attest:<keyId>`).
 */
async function authenticateClientRequest(
  request: Request,
  env: Env,
  options: { rawBody?: Uint8Array; expectedKeyId?: string } = {},
): Promise<AuthenticatedCaller | UnauthenticatedCaller> {
  const devBypass = checkDevAttestBypass(request, env);
  if (devBypass?.ok) {
    return {
      ok: true,
      mode: "dev-bypass",
      keyId: devBypass.keyId ?? "dev-bypass",
    };
  }

  const keyId = request.headers.get("x-app-attest-key-id")?.trim();
  const assertionBase64 = request.headers.get("x-app-attest-assertion")?.trim();
  if (!keyId || !assertionBase64) {
    return {
      ok: false,
      error: "Missing App Attest headers (X-App-Attest-Key-Id, X-App-Attest-Assertion)",
    };
  }
  if (!KEY_ID_REGEX.test(keyId)) {
    return { ok: false, error: "Invalid X-App-Attest-Key-Id" };
  }
  if (options.expectedKeyId && keyId !== options.expectedKeyId) {
    return { ok: false, error: "App Attest keyId does not match channel owner" };
  }

  const url = new URL(request.url);
  const clientDataHash = await computeAssertionClientDataHash(
    request.method,
    `${url.pathname}${url.search}`,
    options.rawBody,
  );

  const attestStub = getAttestDOStub(env, keyId);
  const res = await attestStub.fetch("https://push-channel.internal/attest/assert", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      keyId,
      assertionBase64,
      clientDataHashBase64: base64Encode(clientDataHash),
    }),
  });

  if (!res.ok) {
    const errBody = (await res.json().catch(() => ({}))) as { error?: string };
    return {
      ok: false,
      error: errBody.error ?? "App Attest assertion rejected",
    };
  }

  const verified = (await res.json()) as {
    ok: boolean;
    keyId: string;
    deviceId: string;
  };
  return {
    ok: true,
    mode: "app-attest",
    keyId: verified.keyId,
    deviceId: verified.deviceId,
  };
}

/**
 * Issues a single-use server challenge for one-time Apple App Attest key attestation.
 */
async function handleAttestChallenge(
  request: Request,
  env: Env,
  deps?: WorkerDeps,
): Promise<Response> {
  const nowMs = deps?.nowMs ? deps.nowMs() : Date.now();
  const rateLimiter = deps?.registerRateLimiter ?? defaultRegisterRateLimiter;
  const limitPerMin = parsePositiveInt(
    env.REGISTER_RATE_LIMIT_PER_MIN,
    DEFAULT_REGISTER_RATE_LIMIT_PER_MIN,
  );
  // Use ONLY cf-connecting-ip (never spoofable x-forwarded-for)
  const clientIp = request.headers.get("cf-connecting-ip")?.trim() ?? "local";
  const ipRate = rateLimiter.check(
    `attest-ip:${clientIp}`,
    limitPerMin,
    RATE_WINDOW_MS,
    nowMs,
  );
  if (!ipRate.allowed) {
    return jsonResponse(
      { error: "Attestation rate limit exceeded" },
      429,
      { "retry-after": String(ipRate.retryAfterSeconds) },
    );
  }

  const rawBody = await readBoundedBytes(request, MAX_CONTROL_JSON_BYTES);
  if (rawBody === null) {
    return jsonResponse({ error: "Request body too large" }, 413);
  }

  let body: { keyId?: string };
  try {
    body = JSON.parse(utf8Decode(rawBody)) as { keyId?: string };
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }

  const keyId = typeof body.keyId === "string" ? body.keyId.trim() : "";
  if (!KEY_ID_REGEX.test(keyId)) {
    return jsonResponse({ error: "Invalid keyId" }, 400);
  }

  const stub = getAttestDOStub(env, keyId);
  return stub.fetch("https://push-channel.internal/attest/challenge", {
    method: "POST",
  });
}

/**
 * Verifies an Apple DCAppAttestService attestation object against the server-issued
 * challenge and stores the verified public key + server-derived `deviceId` in DO storage.
 */
async function handleAttestVerify(
  request: Request,
  env: Env,
): Promise<Response> {
  const rawBody = await readBoundedBytes(request, MAX_ATTESTATION_JSON_BYTES);
  if (rawBody === null) {
    return jsonResponse({ error: "Request body too large" }, 413);
  }

  let body: {
    keyId?: string;
    challenge?: string;
    attestationObject?: string;
  };
  try {
    body = JSON.parse(utf8Decode(rawBody)) as {
      keyId?: string;
      challenge?: string;
      attestationObject?: string;
    };
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }

  const keyId = typeof body.keyId === "string" ? body.keyId.trim() : "";
  const challenge = typeof body.challenge === "string" ? body.challenge.trim() : "";
  const attestationObject =
    typeof body.attestationObject === "string" ? body.attestationObject.trim() : "";

  if (!KEY_ID_REGEX.test(keyId) || !challenge || !attestationObject) {
    return jsonResponse(
      { error: "Missing or invalid keyId, challenge, or attestationObject" },
      400,
    );
  }

  const stub = getAttestDOStub(env, keyId);
  return stub.fetch("https://push-channel.internal/attest/verify", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ keyId, challenge, attestationObject }),
  });
}

async function handlePushRegister(
  request: Request,
  env: Env,
  deps?: WorkerDeps,
): Promise<Response> {
  const nowMs = deps?.nowMs ? deps.nowMs() : Date.now();
  const rateLimiter = deps?.registerRateLimiter ?? defaultRegisterRateLimiter;
  const limitPerMin = parsePositiveInt(
    env.REGISTER_RATE_LIMIT_PER_MIN,
    DEFAULT_REGISTER_RATE_LIMIT_PER_MIN,
  );

  // Per-IP rate limit using trusted cf-connecting-ip only
  const clientIp = request.headers.get("cf-connecting-ip")?.trim() ?? "local";
  const ipRate = rateLimiter.check(
    `reg-ip:${clientIp}`,
    limitPerMin,
    RATE_WINDOW_MS,
    nowMs,
  );
  if (!ipRate.allowed) {
    return jsonResponse(
      { error: "Registration rate limit exceeded" },
      429,
      { "retry-after": String(ipRate.retryAfterSeconds) },
    );
  }

  const rawBody = await readBoundedBytes(request, MAX_CONTROL_JSON_BYTES);
  if (rawBody === null) {
    return jsonResponse({ error: "Request body too large" }, 413);
  }

  // Validate App Attest assertion atomically inside DO (or dev bypass when DEV_MODE === "true")
  const auth = await authenticateClientRequest(request, env, { rawBody });
  if (!auth.ok) {
    return jsonResponse({ error: auth.error }, 401);
  }

  let parsed: Record<string, unknown>;
  try {
    parsed = JSON.parse(utf8Decode(rawBody)) as Record<string, unknown>;
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }

  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return jsonResponse({ error: "Expected JSON object" }, 400);
  }

  for (const key of Object.keys(parsed)) {
    if (FORBIDDEN_FIELDS.has(key)) {
      return jsonResponse(
        { error: `Field '${key}' is forbidden` },
        400,
      );
    }
  }

  const body = parsed as unknown as Partial<RegisterRequestBody>;
  const requestedDeviceId =
    typeof body.deviceId === "string" ? body.deviceId.trim() : "";

  // In real App Attest mode, deviceId is strictly server-derived from the attested keyId
  // so attackers can NEVER choose arbitrary deviceIds or steal another device's proxy key.
  let deviceId: string;
  if (auth.mode === "app-attest") {
    deviceId = auth.deviceId!;
    if (requestedDeviceId && requestedDeviceId !== deviceId) {
      return jsonResponse(
        { error: "deviceId must match server-assigned attested deviceId" },
        403,
      );
    }
  } else {
    deviceId = requestedDeviceId;
  }

  const deviceToken =
    typeof body.deviceToken === "string" ? body.deviceToken.trim() : "";
  const apnsEnvironment = body.apnsEnvironment as ApnsEnvironment | undefined;
  const channelType: ChannelType = body.channelType ?? "dual";

  if (!DEVICE_ID_REGEX.test(deviceId)) {
    return jsonResponse({ error: "Invalid deviceId" }, 400);
  }
  if (isDeviceDenied(deviceId, env)) {
    return jsonResponse({ error: "Device is revoked" }, 403);
  }
  if (!DEVICE_TOKEN_REGEX.test(deviceToken)) {
    return jsonResponse({ error: "Invalid APNs deviceToken (expected hex)" }, 400);
  }
  if (apnsEnvironment !== "production" && apnsEnvironment !== "sandbox") {
    return jsonResponse(
      { error: "apnsEnvironment must be 'production' or 'sandbox'" },
      400,
    );
  }
  if (channelType !== "alert" && channelType !== "sync" && channelType !== "dual") {
    return jsonResponse(
      { error: "channelType must be 'alert', 'sync', or 'dual'" },
      400,
    );
  }

  const fastmail =
    body.fastmail === undefined ? undefined : parseFastmailCredentials(body.fastmail);
  if (fastmail === null) {
    return jsonResponse({ error: "Invalid fastmail credentials" }, 400);
  }

  // Per-device rate limit
  const devRate = rateLimiter.check(
    `reg-dev:${deviceId}`,
    limitPerMin,
    RATE_WINDOW_MS,
    nowMs,
  );
  if (!devRate.allowed) {
    return jsonResponse(
      { error: "Device registration rate limit exceeded" },
      429,
      { "retry-after": String(devRate.retryAfterSeconds) },
    );
  }

  const channelId = generateHighEntropyChannelId();
  const deviceKeyBytes = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, deviceId);
  const deviceKey = base64UrlEncode(deviceKeyBytes);

  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  const doRes = await stub.fetch("https://push-channel.internal/register", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      channelId,
      deviceId,
      deviceToken,
      apnsEnvironment,
      channelType,
      attestedKeyId: auth.mode === "app-attest" ? auth.keyId : undefined,
      fastmail,
    }),
  });

  if (!doRes.ok) {
    return jsonResponse({ error: "Failed to initialize push channel" }, 500);
  }

  // Track active channels per attested key and clean up superseded channels on re-register
  if (auth.mode === "app-attest") {
    const attestStub = getAttestDOStub(env, auth.keyId);
    const trackRes = await attestStub.fetch(
      "https://push-channel.internal/attest/track-channel",
      {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ channelId }),
      },
    );
    if (trackRes.ok) {
      const { supersededChannelIds } = (await trackRes.json()) as {
        supersededChannelIds?: string[];
      };
      for (const oldId of supersededChannelIds ?? []) {
        const oldStub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(oldId));
        await oldStub
          .fetch(
            `https://push-channel.internal/channel?deviceId=${encodeURIComponent(deviceId)}`,
            { method: "DELETE" },
          )
          .catch(() => {});
      }
    }
  }

  const origin = new URL(request.url).origin;
  const responseBody: Record<string, unknown> = {
    channelId,
    deviceId,
    deviceKey,
    state: "pendingVerification",
    channelType,
    apnsEnvironment,
  };
  if (channelType === "alert" || channelType === "dual") {
    responseBody.alertUrl = `${origin}/push/alert/${channelId}`;
  }
  if (channelType === "sync" || channelType === "dual") {
    responseBody.syncUrl = `${origin}/push/sync/${channelId}`;
  }

  return jsonResponse(responseBody, 201);
}

/**
 * Issues the caller's image/unsubscribe proxy key without creating a push channel, so the proxy
 * works without notifications. Authenticated and rate limited like registration.
 */
async function handleProxyKey(
  request: Request,
  env: Env,
  deps?: WorkerDeps,
): Promise<Response> {
  const nowMs = deps?.nowMs ? deps.nowMs() : Date.now();
  const rateLimiter = deps?.registerRateLimiter ?? defaultRegisterRateLimiter;
  const limitPerMin = parsePositiveInt(
    env.REGISTER_RATE_LIMIT_PER_MIN,
    DEFAULT_REGISTER_RATE_LIMIT_PER_MIN,
  );

  const clientIp = request.headers.get("cf-connecting-ip")?.trim() ?? "local";
  const ipRate = rateLimiter.check(`reg-ip:${clientIp}`, limitPerMin, RATE_WINDOW_MS, nowMs);
  if (!ipRate.allowed) {
    return jsonResponse(
      { error: "Registration rate limit exceeded" },
      429,
      { "retry-after": String(ipRate.retryAfterSeconds) },
    );
  }

  const rawBody = await readBoundedBytes(request, MAX_CONTROL_JSON_BYTES);
  if (rawBody === null) {
    return jsonResponse({ error: "Request body too large" }, 413);
  }

  const auth = await authenticateClientRequest(request, env, { rawBody });
  if (!auth.ok) {
    return jsonResponse({ error: auth.error }, 401);
  }

  let body: { deviceId?: unknown } | null;
  try {
    body = JSON.parse(utf8Decode(rawBody)) as { deviceId?: unknown } | null;
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }
  const requestedDeviceId =
    typeof body.deviceId === "string" ? body.deviceId.trim() : "";

  // As for registration: with App Attest the deviceId is only ever the server-derived one.
  if (auth.mode === "app-attest" && requestedDeviceId && requestedDeviceId !== auth.deviceId) {
    return jsonResponse({ error: "deviceId must match server-assigned attested deviceId" }, 403);
  }
  const deviceId = auth.mode === "app-attest" ? auth.deviceId! : requestedDeviceId;
  if (!DEVICE_ID_REGEX.test(deviceId)) {
    return jsonResponse({ error: "Invalid deviceId" }, 400);
  }
  if (isDeviceDenied(deviceId, env)) {
    return jsonResponse({ error: "Device is revoked" }, 403);
  }

  const devRate = rateLimiter.check(`reg-dev:${deviceId}`, limitPerMin, RATE_WINDOW_MS, nowMs);
  if (!devRate.allowed) {
    return jsonResponse(
      { error: "Device registration rate limit exceeded" },
      429,
      { "retry-after": String(devRate.retryAfterSeconds) },
    );
  }

  const deviceKey = base64UrlEncode(await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, deviceId));
  // The key is a long-lived secret.
  return jsonResponse({ deviceId, deviceKey }, 200, { "cache-control": "no-store" });
}

async function handlePushVerificationPoll(
  request: Request,
  env: Env,
  channelId: string,
): Promise<Response> {
  if (!CHANNEL_ID_REGEX.test(channelId)) {
    return jsonResponse({ error: "Invalid channelId" }, 400);
  }

  const authMeta = await fetchChannelAuthMeta(env, channelId);
  if (!authMeta.exists || !authMeta.deviceId) {
    return jsonResponse({ error: "Channel not found" }, 404);
  }

  const auth = await authenticateClientRequest(request, env, {
    expectedKeyId: authMeta.attestedKeyId,
  });
  if (!auth.ok) {
    return jsonResponse({ error: auth.error }, 401);
  }
  if (auth.mode === "app-attest" && auth.deviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }

  const url = new URL(request.url);
  const requestedDeviceId =
    request.headers.get("x-device-id")?.trim() ??
    url.searchParams.get("deviceId")?.trim();
  if (requestedDeviceId && requestedDeviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }

  const typeFilter = url.searchParams.get("type");
  const query = new URLSearchParams({ deviceId: authMeta.deviceId });
  if (typeFilter === "alert" || typeFilter === "sync") {
    query.set("type", typeFilter);
  }

  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  return stub.fetch(`https://push-channel.internal/verification?${query.toString()}`, {
    method: "GET",
  });
}

async function handlePushActivate(
  request: Request,
  env: Env,
): Promise<Response> {
  const rawBody = await readBoundedBytes(request, MAX_CONTROL_JSON_BYTES);
  if (rawBody === null) {
    return jsonResponse({ error: "Request body too large" }, 413);
  }

  let body: Partial<ActivateRequestBody>;
  try {
    body = JSON.parse(utf8Decode(rawBody)) as Partial<ActivateRequestBody>;
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400);
  }

  const channelId = typeof body.channelId === "string" ? body.channelId.trim() : "";
  if (!CHANNEL_ID_REGEX.test(channelId)) {
    return jsonResponse({ error: "Invalid channelId" }, 400);
  }

  const authMeta = await fetchChannelAuthMeta(env, channelId);
  if (!authMeta.exists || !authMeta.deviceId) {
    return jsonResponse({ error: "Channel not found" }, 404);
  }

  const auth = await authenticateClientRequest(request, env, {
    rawBody,
    expectedKeyId: authMeta.attestedKeyId,
  });
  if (!auth.ok) {
    return jsonResponse({ error: auth.error }, 401);
  }

  const requestedDeviceId =
    typeof body.deviceId === "string" ? body.deviceId.trim() : "";
  const effectiveDeviceId =
    auth.mode === "app-attest" ? auth.deviceId! : requestedDeviceId;

  if (!DEVICE_ID_REGEX.test(effectiveDeviceId) || effectiveDeviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }
  if (requestedDeviceId && requestedDeviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }

  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  return stub.fetch("https://push-channel.internal/activate", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId: authMeta.deviceId }),
  });
}

async function handlePushStatus(
  request: Request,
  env: Env,
  channelId: string,
): Promise<Response> {
  if (!CHANNEL_ID_REGEX.test(channelId)) {
    return jsonResponse({ error: "Invalid channelId" }, 400);
  }

  const authMeta = await fetchChannelAuthMeta(env, channelId);
  if (!authMeta.exists || !authMeta.deviceId) {
    return jsonResponse({ exists: false, channelId }, 404);
  }

  const auth = await authenticateClientRequest(request, env, {
    expectedKeyId: authMeta.attestedKeyId,
  });
  if (!auth.ok) {
    return jsonResponse({ error: auth.error }, 401);
  }
  if (auth.mode === "app-attest" && auth.deviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }

  const url = new URL(request.url);
  const requestedDeviceId =
    request.headers.get("x-device-id")?.trim() ??
    url.searchParams.get("deviceId")?.trim();
  if (requestedDeviceId && requestedDeviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }

  const query = new URLSearchParams({
    channelId,
    deviceId: authMeta.deviceId,
  });
  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  return stub.fetch(`https://push-channel.internal/status?${query.toString()}`, {
    method: "GET",
  });
}

async function handlePushDelete(
  request: Request,
  env: Env,
  channelId: string,
): Promise<Response> {
  if (!CHANNEL_ID_REGEX.test(channelId)) {
    return jsonResponse({ error: "Invalid channelId" }, 400);
  }

  const authMeta = await fetchChannelAuthMeta(env, channelId);
  if (!authMeta.exists || !authMeta.deviceId) {
    return jsonResponse({ ok: true, deleted: false }, 200);
  }

  // Advances counter atomically inside attest DO on real App Attest calls
  const auth = await authenticateClientRequest(request, env, {
    expectedKeyId: authMeta.attestedKeyId,
  });
  if (!auth.ok) {
    return jsonResponse({ error: auth.error }, 401);
  }
  if (auth.mode === "app-attest" && auth.deviceId !== authMeta.deviceId) {
    return jsonResponse({ error: "Device mismatch" }, 403);
  }

  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  return stub.fetch(
    `https://push-channel.internal/channel?deviceId=${encodeURIComponent(authMeta.deviceId)}`,
    { method: "DELETE" },
  );
}

async function handlePushWebhook(
  request: Request,
  env: Env,
  kind: "alert" | "sync",
  channelId: string,
): Promise<Response> {
  if (!CHANNEL_ID_REGEX.test(channelId)) {
    return jsonResponse({ error: "Channel not found" }, 404);
  }

  const stub = env.PUSH_CHANNEL_DO.get(env.PUSH_CHANNEL_DO.idFromName(channelId));
  const forwardedHeaders = new Headers();
  for (const h of [
    "content-type",
    "content-length",
    "content-encoding",
    "encryption",
    "crypto-key",
    "x-collapse-id",
  ]) {
    const val = request.headers.get(h);
    if (val !== null) {
      forwardedHeaders.set(h, val);
    }
  }

  return stub.fetch(`https://push-channel.internal/webhook/${kind}`, {
    method: "POST",
    headers: forwardedHeaders,
    body: request.body,
  });
}

export async function handleRequest(
  request: Request,
  env: Env,
  ctx?: ExecutionContext,
  deps?: WorkerDeps,
): Promise<Response> {
  const url = new URL(request.url);
  const { pathname } = url;
  const method = request.method.toUpperCase();

  if (pathname === "/health") {
    if (method !== "GET") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "GET" });
    }
    return jsonResponse({ ok: true, service: "fastermail-worker" }, 200);
  }

  if (pathname === "/push/attest/challenge") {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handleAttestChallenge(request, env, deps);
  }

  if (pathname === "/push/attest") {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handleAttestVerify(request, env);
  }

  if (pathname === "/push/register") {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handlePushRegister(request, env, deps);
  }

  if (pathname === "/push/proxy-key") {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handleProxyKey(request, env, deps);
  }

  if (pathname === "/push/activate") {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handlePushActivate(request, env);
  }

  const verificationMatch = pathname.match(/^\/push\/verification\/([^/]+)$/);
  if (verificationMatch) {
    if (method !== "GET") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "GET" });
    }
    return handlePushVerificationPoll(request, env, verificationMatch[1]!);
  }

  const statusMatch = pathname.match(/^\/push\/status\/([^/]+)$/);
  if (statusMatch) {
    if (method !== "GET") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "GET" });
    }
    return handlePushStatus(request, env, statusMatch[1]!);
  }

  const channelMatch = pathname.match(/^\/push\/channel\/([^/]+)$/);
  if (channelMatch) {
    if (method !== "DELETE") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "DELETE" });
    }
    return handlePushDelete(request, env, channelMatch[1]!);
  }

  const alertMatch = pathname.match(/^\/push\/alert\/([^/]+)$/);
  if (alertMatch) {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handlePushWebhook(request, env, "alert", alertMatch[1]!);
  }

  const syncMatch = pathname.match(/^\/push\/sync\/([^/]+)$/);
  if (syncMatch) {
    if (method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
    }
    return handlePushWebhook(request, env, "sync", syncMatch[1]!);
  }

  if (pathname === "/img") {
    return handleImageProxy(request, env, ctx, deps?.imageProxy);
  }

  if (pathname === "/icon") {
    return handleSiteIcon(request, env, ctx, deps?.imageProxy);
  }

  if (pathname === "/unsub") {
    return handleUnsubProxy(request, env, deps?.unsubProxy);
  }

  return jsonResponse({ error: "Not found" }, 404);
}

/**
 * Logs one line per `/push/*` request so failures are visible in `wrangler tail`.
 * Channel IDs are bearer secrets, so they are stripped from the logged route, and only
 * an allowlist of non-sensitive response fields is included.
 */
async function logPushOutcome(request: Request, response: Response): Promise<void> {
  const route = new URL(request.url).pathname.replace(
    /^(\/push\/(?:verification|status|channel|alert|sync))\/.*$/,
    "$1/:channelId",
  );
  const body = (await response
    .clone()
    .json()
    .catch(() => null)) as Record<string, unknown> | null;
  const entry: Record<string, unknown> = {
    push: `${request.method} ${route}`,
    status: response.status,
  };
  for (const key of ["error", "apnsStatus", "reason", "buffered", "delivered", "coalesced", "inboxCheck"]) {
    if (body?.[key] !== undefined) entry[key] = body[key];
  }
  const line = JSON.stringify(entry);
  if (response.ok) {
    console.log(line);
  } else {
    console.warn(line);
  }
}

const worker: ExportedHandler<Env> = {
  async fetch(request, env, ctx): Promise<Response> {
    const response = await handleRequest(request, env, ctx);
    if (new URL(request.url).pathname.startsWith("/push/")) {
      await logPushOutcome(request, response);
    }
    return response;
  },
};

export default worker;
