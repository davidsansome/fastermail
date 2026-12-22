import { beforeAll, describe, expect, it, vi } from "vitest";
import { base64UrlEncode, deriveDeviceKey, utf8Encode } from "../src/crypto.js";
import { handleRequest } from "../src/index.js";
import { SlidingWindowRateLimiter } from "../src/ssrf.js";
import {
  ALERT_RATE_LIMIT_PER_MINUTE,
  PENDING_VERIFICATION_TTL_MS,
  SYNC_COALESCE_INTERVAL_MS,
} from "../src/types.js";
import {
  createAppAttestAssertionBase64,
  createAppAttestAttestationBase64,
  createTestEnv,
  generateTestP256KeyPair,
} from "./helpers/mockDO.js";

const DEV_HEADERS = {
  "content-type": "application/json",
  "x-dev-attest-bypass": "local-dev-bypass-secret",
};

describe("Push Relay & PushChannelDO", () => {
  let apnsKey: Awaited<ReturnType<typeof generateTestP256KeyPair>>;
  let rootCaKey: Awaited<ReturnType<typeof generateTestP256KeyPair>>;
  let attestKey: Awaited<ReturnType<typeof generateTestP256KeyPair>>;
  let rogueKey: Awaited<ReturnType<typeof generateTestP256KeyPair>>;

  beforeAll(async () => {
    apnsKey = await generateTestP256KeyPair();
    rootCaKey = await generateTestP256KeyPair();
    attestKey = await generateTestP256KeyPair();
    rogueKey = await generateTestP256KeyPair();
  });

  it("enforces full server-side App Attest attestation, server-bound deviceId, atomic CAS replay defense, and fail-closed APP_ATTEST_APP_ID", async () => {
    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      overrides: {
        DEV_MODE: "false",
        APP_ATTEST_ROOT_CA_SPKI_BASE64: rootCaKey.spkiBase64,
      },
    });

    const regPayloadObj = {
      deviceToken: "ab".repeat(32),
      apnsEnvironment: "production",
    };
    const regPayload = JSON.stringify(regPayloadObj);

    // 1. Dev bypass MUST be rejected when DEV_MODE !== "true"
    const bypassAttempt = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({ ...regPayloadObj, deviceId: "spoofed-victim-id" }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(bypassAttempt.status).toBe(401);

    // 2. Unattested self-signed key MUST be rejected even if client passes X-App-Attest-Public-Key
    const unattestedAssertion = await createAppAttestAssertionBase64({
      privateKey: rogueKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      counter: 1,
      clientDataBytes: utf8Encode(regPayload),
    });
    const unattestedRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-app-attest-key-id": rogueKey.keyIdBase64,
          "x-app-attest-public-key": rogueKey.spkiBase64,
          "x-app-attest-assertion": unattestedAssertion,
        },
        body: regPayload,
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(unattestedRes.status).toBe(401);

    // 3. Complete genuine /push/attest/challenge -> /push/attest flow with Apple x5c chain + nonce OID + AAGUID
    const chalRes = await handleRequest(
      new Request("https://push.fastermail.test/push/attest/challenge", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ keyId: attestKey.keyIdBase64 }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(chalRes.status).toBe(200);
    const { challenge } = (await chalRes.json()) as { challenge: string };

    // Attestation signed by a ROGUE root CA MUST fail!
    const rogueAttestation = await createAppAttestAttestationBase64({
      leafKeyPair: attestKey,
      rootCaPrivateKey: rogueKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      challenge,
      environment: "production",
    });
    const rogueAttestRes = await handleRequest(
      new Request("https://push.fastermail.test/push/attest", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          keyId: attestKey.keyIdBase64,
          challenge,
          attestationObject: rogueAttestation,
        }),
      }),
      env,
    );
    expect(rogueAttestRes.status).toBe(401);

    // Get a fresh challenge (previous was consumed on failed attempt!) and submit genuine Root CA attestation
    const chalRes2 = await handleRequest(
      new Request("https://push.fastermail.test/push/attest/challenge", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ keyId: attestKey.keyIdBase64 }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    const { challenge: challenge2 } = (await chalRes2.json()) as { challenge: string };

    const validAttestation = await createAppAttestAttestationBase64({
      leafKeyPair: attestKey,
      rootCaPrivateKey: rootCaKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      challenge: challenge2,
      environment: "production",
    });
    const attestRes = await handleRequest(
      new Request("https://push.fastermail.test/push/attest", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          keyId: attestKey.keyIdBase64,
          challenge: challenge2,
          attestationObject: validAttestation,
        }),
      }),
      env,
    );
    expect(attestRes.status).toBe(201);
    const attested = (await attestRes.json()) as {
      ok: boolean;
      deviceId: string;
    };
    expect(attested.ok).toBe(true);
    expect(attested.deviceId).toMatch(/^att_[A-Za-z0-9_-]{32}$/);

    // 4. Attempting to register with a forged victim deviceId MUST fail (403)
    const forgedPayload = JSON.stringify({
      ...regPayloadObj,
      deviceId: "victim-device-id",
    });
    const forgedAssertion = await createAppAttestAssertionBase64({
      privateKey: attestKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      counter: 1,
      clientDataBytes: utf8Encode(forgedPayload),
    });
    const forgedRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-app-attest-key-id": attestKey.keyIdBase64,
          "x-app-attest-assertion": forgedAssertion,
        },
        body: forgedPayload,
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(forgedRes.status).toBe(403);

    // 5. Registering without client-chosen deviceId binds server-derived deviceId & issues matching deviceKey
    const regAssertion = await createAppAttestAssertionBase64({
      privateKey: attestKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      counter: 2,
      clientDataBytes: utf8Encode(regPayload),
    });
    const regRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-app-attest-key-id": attestKey.keyIdBase64,
          "x-app-attest-assertion": regAssertion,
        },
        body: regPayload,
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(regRes.status).toBe(201);
    const regJson = (await regRes.json()) as {
      channelId: string;
      deviceId: string;
      deviceKey: string;
      state: string;
    };
    expect(regJson.deviceId).toBe(attested.deviceId);
    expect(regJson.state).toBe("pendingVerification");
    const expectedKey = base64UrlEncode(
      await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, attested.deviceId),
    );
    expect(regJson.deviceKey).toBe(expectedKey);

    // 6. Concurrent replay attack (2 simultaneous GET /push/verification calls with SAME counter=3):
    // Atomic DO-side CAS ensures EXACTLY ONE succeeds (200) and the concurrent replay fails (401)!
    const pollPath = `/push/verification/${regJson.channelId}`;
    const assertionCounter3 = await createAppAttestAssertionBase64({
      privateKey: attestKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      counter: 3,
      clientDataBytes: utf8Encode(`GET ${pollPath}`),
    });
    const [rA, rB] = await Promise.all([
      handleRequest(
        new Request(`https://push.fastermail.test${pollPath}`, {
          method: "GET",
          headers: {
            "x-app-attest-key-id": attestKey.keyIdBase64,
            "x-app-attest-assertion": assertionCounter3,
          },
        }),
        env,
      ),
      handleRequest(
        new Request(`https://push.fastermail.test${pollPath}`, {
          method: "GET",
          headers: {
            "x-app-attest-key-id": attestKey.keyIdBase64,
            "x-app-attest-assertion": assertionCounter3,
          },
        }),
        env,
      ),
    ]);
    expect([rA.status, rB.status].sort()).toEqual([200, 401]);

    // 7. DELETE /push/channel also advances counter atomically
    const deletePath = `/push/channel/${regJson.channelId}`;
    const delAssertion = await createAppAttestAssertionBase64({
      privateKey: attestKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      counter: 4,
      clientDataBytes: utf8Encode(`DELETE ${deletePath}`),
    });
    const delRes = await handleRequest(
      new Request(`https://push.fastermail.test${deletePath}`, {
        method: "DELETE",
        headers: {
          "x-app-attest-key-id": attestKey.keyIdBase64,
          "x-app-attest-assertion": delAssertion,
        },
      }),
      env,
    );
    expect(delRes.status).toBe(200);

    // 8. Fail closed when APP_ATTEST_APP_ID is unset in production mode
    const noAppIdEnv = { ...env, APP_ATTEST_APP_ID: undefined };
    const noAppIdRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-app-attest-key-id": attestKey.keyIdBase64,
          "x-app-attest-assertion": regAssertion,
        },
        body: regPayload,
      }),
      noAppIdEnv,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(noAppIdRes.status).toBe(401);
  });

  it("rejects push payload keys and misplaced Fastmail tokens on registration", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });
    const res = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({
          deviceId: "device-zk-1",
          deviceToken: "cd".repeat(32),
          apnsEnvironment: "sandbox",
          fastmailToken: "fmu1-should-never-be-sent",
        }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(res.status).toBe(400);
    const body = (await res.json()) as { error: string };
    expect(body.error).toContain("forbidden");
    expect(body.error).not.toContain("fmu1");
  });

  it("auto-expires abandoned pendingVerification channels after 15-minute TTL alarm", async () => {
    let now = 1_700_000_000_000;
    const { env, pushChannels } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      nowFn: () => now,
    });

    const regRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({
          deviceId: "device-ttl-1",
          deviceToken: "55".repeat(32),
          apnsEnvironment: "sandbox",
        }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(regRes.status).toBe(201);
    const { channelId } = (await regRes.json()) as { channelId: string };

    const managed = pushChannels.getInstance(channelId)!;
    expect(managed.state.storage.alarmTime).toBe(now + PENDING_VERIFICATION_TTL_MS);

    // Advance 15 minutes and fire TTL alarm -> channel is automatically purged
    now += PENDING_VERIFICATION_TTL_MS;
    await managed.instance.alarm();
    expect(managed.state.storage.data.size).toBe(0);
  });

  it("buffers Fastmail PushVerification ciphertext while pendingVerification WITHOUT alerting APNs, then activates", async () => {
    const apnsFetch = vi.fn<typeof fetch>(async () => {
      return new Response(null, { status: 200, headers: { "apns-id": "id-1" } });
    });

    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      fetchFn: apnsFetch,
    });

    const regRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({
          deviceId: "device-verify-1",
          deviceToken: "11".repeat(32),
          apnsEnvironment: "sandbox",
        }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(regRes.status).toBe(201);
    const { channelId } = (await regRes.json()) as { channelId: string };

    const alertVerifyRes = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
        method: "POST",
        headers: {
          "content-encoding": "aes128gcm",
          "content-type": "application/octet-stream",
        },
        body: utf8Encode("opaque-alert-verification-ciphertext"),
      }),
      env,
    );
    expect(alertVerifyRes.status).toBe(202);

    const syncVerifyRes = await handleRequest(
      new Request(`https://push.fastermail.test/push/sync/${channelId}`, {
        method: "POST",
        headers: { "content-encoding": "aes128gcm" },
        body: utf8Encode("opaque-sync-verification-ciphertext"),
      }),
      env,
    );
    expect(syncVerifyRes.status).toBe(202);
    expect(apnsFetch).not.toHaveBeenCalled();

    const unauthPoll = await handleRequest(
      new Request(`https://push.fastermail.test/push/verification/${channelId}`),
      env,
    );
    expect(unauthPoll.status).toBe(401);

    const pollRes = await handleRequest(
      new Request(`https://push.fastermail.test/push/verification/${channelId}`, {
        headers: { "x-dev-attest-bypass": "local-dev-bypass-secret" },
      }),
      env,
    );
    expect(pollRes.status).toBe(200);
    const pollData = (await pollRes.json()) as {
      state: string;
      verifications: Array<{ kind: string; ciphertextBase64: string }>;
      alert?: { ciphertextBase64: string };
      sync?: { ciphertextBase64: string };
    };
    expect(pollData.state).toBe("pendingVerification");
    expect(pollData.verifications).toHaveLength(2);
    expect(atob(pollData.alert!.ciphertextBase64)).toBe(
      "opaque-alert-verification-ciphertext",
    );
    expect(atob(pollData.sync!.ciphertextBase64)).toBe(
      "opaque-sync-verification-ciphertext",
    );

    const activateRes = await handleRequest(
      new Request("https://push.fastermail.test/push/activate", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({ channelId, deviceId: "device-verify-1" }),
      }),
      env,
    );
    expect(activateRes.status).toBe(200);

    const liveAlert = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
        method: "POST",
        headers: { "content-encoding": "aes128gcm" },
        body: utf8Encode("opaque-new-email-ciphertext"),
      }),
      env,
    );
    expect(liveAlert.status).toBe(200);
    expect(apnsFetch).toHaveBeenCalledTimes(1);
  });

  it("enforces per-channel alert rate cap (10/min) even under concurrent bursts", async () => {
    let now = 1_700_000_000_000;
    const apnsFetch = vi.fn<typeof fetch>(async () => {
      await Promise.resolve();
      return new Response(null, { status: 200, headers: { "apns-id": "ok" } });
    });

    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      fetchFn: apnsFetch,
      nowFn: () => now,
    });

    const regRes = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({
          deviceId: "device-rate-1",
          deviceToken: "22".repeat(32),
          apnsEnvironment: "production",
        }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    const { channelId } = (await regRes.json()) as { channelId: string };

    await handleRequest(
      new Request("https://push.fastermail.test/push/activate", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({ channelId, deviceId: "device-rate-1" }),
      }),
      env,
    );

    // Fire 15 concurrent alert webhooks simultaneously -> strictly capped at 10!
    const responses = await Promise.all(
      Array.from({ length: 15 }, (_, i) =>
        handleRequest(
          new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
            method: "POST",
            body: utf8Encode(`concurrent-msg-${i}`),
          }),
          env,
        ),
      ),
    );

    const okCount = responses.filter((r) => r.status === 200).length;
    const rateLimitedCount = responses.filter((r) => r.status === 429).length;
    expect(okCount).toBe(ALERT_RATE_LIMIT_PER_MINUTE);
    expect(rateLimitedCount).toBe(5);
    expect(apnsFetch).toHaveBeenCalledTimes(ALERT_RATE_LIMIT_PER_MINUTE);

    now += 61_000;
    const afterWindow = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
        method: "POST",
        body: utf8Encode("msg-after-window"),
      }),
      env,
    );
    expect(afterWindow.status).toBe(200);
  });

  it("never resurrects a deleted channel and never drops a sync arriving mid-alarm APNs fetch", async () => {
    let now = 1_700_000_000_000;
    let releaseApns!: () => void;
    let apnsStarted!: () => void;
    let holdNextFetch = false;

    const apnsFetch = vi.fn<typeof fetch>(async () => {
      if (holdNextFetch) {
        apnsStarted();
        await new Promise<void>((resolve) => {
          releaseApns = resolve;
        });
      }
      return new Response(null, { status: 200, headers: { "apns-id": "ok" } });
    });

    const { env, pushChannels } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      fetchFn: apnsFetch,
      nowFn: () => now,
    });

    const registerActive = async (deviceId: string) => {
      const reg = await handleRequest(
        new Request("https://push.fastermail.test/push/register", {
          method: "POST",
          headers: DEV_HEADERS,
          body: JSON.stringify({
            deviceId,
            deviceToken: "66".repeat(32),
            apnsEnvironment: "production",
          }),
        }),
        env,
        undefined,
        { registerRateLimiter: new SlidingWindowRateLimiter() },
      );
      const { channelId } = (await reg.json()) as { channelId: string };
      await handleRequest(
        new Request("https://push.fastermail.test/push/activate", {
          method: "POST",
          headers: DEV_HEADERS,
          body: JSON.stringify({ channelId, deviceId }),
        }),
        env,
      );
      return channelId;
    };

    // Race 1: DELETE /push/channel arrives while an alert APNs fetch is in-flight -> MUST stay deleted!
    const chDelete = await registerActive("dev-race-del");
    holdNextFetch = true;
    const startedPromise1 = new Promise<void>((r) => {
      apnsStarted = r;
    });

    const inflightAlert = handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${chDelete}`, {
        method: "POST",
        body: utf8Encode("mid-delete"),
      }),
      env,
    );
    await startedPromise1;

    // Delete channel while APNs fetch is paused
    const delRes = await handleRequest(
      new Request(`https://push.fastermail.test/push/channel/${chDelete}`, {
        method: "DELETE",
        headers: { "x-dev-attest-bypass": "local-dev-bypass-secret" },
      }),
      env,
    );
    expect(delRes.status).toBe(200);

    // Now release the in-flight APNs fetch
    releaseApns();
    const alertRes = await inflightAlert;
    expect(alertRes.status).toBe(410);
    // Channel storage MUST remain completely empty (NOT resurrected!)
    expect(pushChannels.getInstance(chDelete)!.state.storage.data.size).toBe(0);

    // Race 2: A new sync webhook arrives while alarm() is awaiting APNs -> trailing sync MUST NOT be dropped!
    holdNextFetch = false;
    const chSync = await registerActive("dev-race-sync");
    const t0 = now;
    // First sync delivers immediately at t0
    expect(
      (
        await handleRequest(
          new Request(`https://push.fastermail.test/push/sync/${chSync}`, {
            method: "POST",
            body: utf8Encode("s0"),
          }),
          env,
        )
      ).status,
    ).toBe(200);

    // Second sync at t0 + 10s coalesces into alarm at t0 + 120s
    now = t0 + 10_000;
    expect(
      (
        await handleRequest(
          new Request(`https://push.fastermail.test/push/sync/${chSync}`, {
            method: "POST",
            body: utf8Encode("s1"),
          }),
          env,
        )
      ).status,
    ).toBe(202);

    // Fire alarm at t0 + 120s, pausing APNs fetch mid-flight
    now = t0 + SYNC_COALESCE_INTERVAL_MS;
    holdNextFetch = true;
    const startedPromise2 = new Promise<void>((r) => {
      apnsStarted = r;
    });
    const managedSync = pushChannels.getInstance(chSync)!;
    const alarmPromise = managedSync.instance.alarm();
    await startedPromise2;

    // While alarm() is awaiting APNs, a brand-new sync arrives at t0 + 120s + 500ms!
    now += 500;
    const midFlightSync = await handleRequest(
      new Request(`https://push.fastermail.test/push/sync/${chSync}`, {
        method: "POST",
        body: utf8Encode("s2-final-change"),
      }),
      env,
    );
    expect(midFlightSync.status).toBe(202);

    // Finish the in-flight alarm() APNs fetch
    releaseApns();
    await alarmPromise;

    // Verify pendingSync was NOT clobbered and a follow-up trailing alarm is scheduled!
    const statusRes = await handleRequest(
      new Request(`https://push.fastermail.test/push/status/${chSync}`, {
        headers: { "x-dev-attest-bypass": "local-dev-bypass-secret" },
      }),
      env,
    );
    const statusJson = (await statusRes.json()) as {
      pendingSyncCount: number;
      sentSyncCount: number;
    };
    expect(statusJson.sentSyncCount).toBe(2);
    expect(statusJson.pendingSyncCount).toBeGreaterThan(0);
    expect(managedSync.state.storage.alarmTime).toBe(
      t0 + SYNC_COALESCE_INTERVAL_MS * 2,
    );

    // Fire the follow-up alarm -> delivers final change s2!
    holdNextFetch = false;
    now = t0 + SYNC_COALESCE_INTERVAL_MS * 2;
    await managedSync.instance.alarm();
    const finalStatus = (await (
      await handleRequest(
        new Request(`https://push.fastermail.test/push/status/${chSync}`, {
          headers: { "x-dev-attest-bypass": "local-dev-bypass-secret" },
        }),
        env,
      )
    ).json()) as { pendingSyncCount: number; sentSyncCount: number };
    expect(finalStatus.sentSyncCount).toBe(3);
    expect(finalStatus.pendingSyncCount).toBe(0);
  });

  it("deletes channel on APNs 410 Unregistered and 400 BadDeviceToken, and backs off on 429", async () => {
    let now = 1_700_000_000_000;
    let apnsMode: "429" | "410" | "badToken" | "200" = "429";

    const apnsFetch = vi.fn<typeof fetch>(async () => {
      if (apnsMode === "429") {
        return new Response(JSON.stringify({ reason: "TooManyRequests" }), {
          status: 429,
          headers: { "retry-after": "120" },
        });
      }
      if (apnsMode === "410") {
        return new Response(JSON.stringify({ reason: "Unregistered" }), {
          status: 410,
        });
      }
      if (apnsMode === "badToken") {
        return new Response(JSON.stringify({ reason: "BadDeviceToken" }), {
          status: 400,
        });
      }
      return new Response(null, { status: 200, headers: { "apns-id": "ok" } });
    });

    const { env, pushChannels } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      fetchFn: apnsFetch,
      nowFn: () => now,
    });

    const registerAndActivate = async (deviceId: string): Promise<string> => {
      const reg = await handleRequest(
        new Request("https://push.fastermail.test/push/register", {
          method: "POST",
          headers: DEV_HEADERS,
          body: JSON.stringify({
            deviceId,
            deviceToken: "44".repeat(32),
            apnsEnvironment: "production",
          }),
        }),
        env,
        undefined,
        { registerRateLimiter: new SlidingWindowRateLimiter() },
      );
      const { channelId } = (await reg.json()) as { channelId: string };
      await handleRequest(
        new Request("https://push.fastermail.test/push/activate", {
          method: "POST",
          headers: DEV_HEADERS,
          body: JSON.stringify({ channelId, deviceId }),
        }),
        env,
      );
      return channelId;
    };

    const ch1 = await registerAndActivate("dev-backoff-1");
    const r429 = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${ch1}`, {
        method: "POST",
        body: utf8Encode("a"),
      }),
      env,
    );
    expect(r429.status).toBe(429);
    expect(r429.headers.get("retry-after")).toBe("120");
    expect(apnsFetch).toHaveBeenCalledTimes(1);

    const blockedByBackoff = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${ch1}`, {
        method: "POST",
        body: utf8Encode("b"),
      }),
      env,
    );
    expect(blockedByBackoff.status).toBe(429);
    expect(apnsFetch).toHaveBeenCalledTimes(1);

    now += 121_000;
    apnsMode = "410";
    const r410 = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${ch1}`, {
        method: "POST",
        body: utf8Encode("c"),
      }),
      env,
    );
    expect(r410.status).toBe(410);
    expect(pushChannels.getInstance(ch1)!.state.storage.data.size).toBe(0);

    const ch2 = await registerAndActivate("dev-badtoken-2");
    apnsMode = "badToken";
    const rBad = await handleRequest(
      new Request(`https://push.fastermail.test/push/sync/${ch2}`, {
        method: "POST",
        body: utf8Encode("d"),
      }),
      env,
    );
    expect(rBad.status).toBe(410);
    expect(pushChannels.getInstance(ch2)!.state.storage.data.size).toBe(0);
  });

  it("returns HTTP 413 for alert webhooks exceeding the APNs 4096-byte payload budget without calling APNs or consuming rate limit", async () => {
    const apnsFetch = vi.fn<typeof fetch>(async () => {
      return new Response(null, { status: 200, headers: { "apns-id": "ok" } });
    });

    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      fetchFn: apnsFetch,
    });

    const reg = await handleRequest(
      new Request("https://push.fastermail.test/push/register", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({
          deviceId: "dev-oversize-1",
          deviceToken: "77".repeat(32),
          apnsEnvironment: "production",
        }),
      }),
      env,
      undefined,
      { registerRateLimiter: new SlidingWindowRateLimiter() },
    );
    expect(reg.status).toBe(201);
    const { channelId } = (await reg.json()) as { channelId: string };

    const act = await handleRequest(
      new Request("https://push.fastermail.test/push/activate", {
        method: "POST",
        headers: DEV_HEADERS,
        body: JSON.stringify({ channelId, deviceId: "dev-oversize-1" }),
      }),
      env,
    );
    expect(act.status).toBe(200);

    // 4000 raw bytes -> ~5336 base64 chars -> under MAX_WEBHOOK_BODY_BYTES (16 KB)
    // but exceeds APNs 4096-byte JSON payload budget!
    const oversizedBody = new Uint8Array(4000).fill(0x41);
    const res413 = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
        method: "POST",
        headers: { "content-encoding": "aes128gcm" },
        body: oversizedBody,
      }),
      env,
    );
    expect(res413.status).toBe(413);
    expect(apnsFetch).not.toHaveBeenCalled();

    // A normal-sized alert right afterward still succeeds cleanly.
    const normalRes = await handleRequest(
      new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
        method: "POST",
        headers: { "content-encoding": "aes128gcm" },
        body: utf8Encode("valid-small-ciphertext"),
      }),
      env,
    );
    expect(normalRes.status).toBe(200);
    expect(apnsFetch).toHaveBeenCalledTimes(1);
  });
});
