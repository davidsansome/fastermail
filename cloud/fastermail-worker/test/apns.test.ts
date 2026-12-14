import { beforeAll, describe, expect, it, vi } from "vitest";
import {
  buildAlertApnsPayload,
  buildSyncApnsPayload,
  deriveChannelHint,
  resetIsolateJwtCache,
  sendAlertPush,
  sendSyncPush,
} from "../src/apnsSender.js";
import { ApnsTokenDO } from "../src/apnsTokenDO.js";
import { base64UrlDecode, utf8Decode, utf8Encode } from "../src/crypto.js";
import { APNS_JWT_ROTATION_SECONDS, MAX_APNS_PAYLOAD_BYTES } from "../src/types.js";
import {
  createTestEnv,
  generateTestP256KeyPair,
  MockDurableObjectState,
} from "./helpers/mockDO.js";

describe("ApnsTokenDO & APNs Sender", () => {
  let keyPair: Awaited<ReturnType<typeof generateTestP256KeyPair>>;

  beforeAll(async () => {
    keyPair = await generateTestP256KeyPair();
  });

  it("mints a valid ES256 JWT with PKCS#8 .p8 key and verifies cryptographically", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: keyPair.pkcs8Pem });
    const state = new MockDurableObjectState("singleton");
    const tokenDO = new ApnsTokenDO(
      state as unknown as DurableObjectState,
      env,
    );

    const t0 = 1_700_000_000;
    const cached = await tokenDO.getOrMintToken(t0);

    const parts = cached.token.split(".");
    expect(parts).toHaveLength(3);

    const header = JSON.parse(utf8Decode(base64UrlDecode(parts[0]!))) as {
      alg: string;
      kid: string;
    };
    const payload = JSON.parse(utf8Decode(base64UrlDecode(parts[1]!))) as {
      iss: string;
      iat: number;
    };
    expect(header).toEqual({ alg: "ES256", kid: "ABC1234567" });
    expect(payload).toEqual({ iss: "TEAM987654", iat: t0 });
    expect(cached.expiresAt).toBe(t0 + APNS_JWT_ROTATION_SECONDS);

    const signingInput = utf8Encode(`${parts[0]}.${parts[1]}`);
    const sigBytes = base64UrlDecode(parts[2]!);
    expect(sigBytes.byteLength).toBe(64);

    const valid = await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      keyPair.publicKey,
      sigBytes,
      signingInput,
    );
    expect(valid).toBe(true);
  });

  it("caches singleton JWT across calls within 30 minutes and rotates after 30 minutes", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: keyPair.pkcs8Pem });
    const state = new MockDurableObjectState("singleton");
    const tokenDO = new ApnsTokenDO(
      state as unknown as DurableObjectState,
      env,
    );

    const t0 = 1_700_000_000;
    const first = await tokenDO.getOrMintToken(t0);
    const second = await tokenDO.getOrMintToken(t0 + 29 * 60);
    expect(second.token).toBe(first.token);

    const restartedDO = new ApnsTokenDO(
      state as unknown as DurableObjectState,
      env,
    );
    const fromStorage = await restartedDO.getOrMintToken(t0 + 29 * 60 + 59);
    expect(fromStorage.token).toBe(first.token);

    const rotated = await restartedDO.getOrMintToken(t0 + 30 * 60);
    expect(rotated.token).not.toBe(first.token);
    expect(rotated.issuedAt).toBe(t0 + 30 * 60);
  });

  it("sends alert push with per-delivery collapse ID, non-secret channelHint, and never leaks raw channelId", async () => {
    const sentHeaders: Headers[] = [];
    const sentBodies: Array<Record<string, unknown>> = [];
    const mockFetch = vi.fn<typeof fetch>(async (_url, init) => {
      sentHeaders.push(new Headers(init?.headers));
      sentBodies.push(JSON.parse(init?.body as string) as Record<string, unknown>);
      return new Response(null, {
        status: 200,
        headers: { "apns-id": "apns-uuid-123" },
      });
    });

    const { env } = createTestEnv({
      apnsPrivateKeyPem: keyPair.pkcs8Pem,
      fetchFn: mockFetch,
    });

    const secretChannelId = "chan_secret_bearer_token_123456";
    const expectedHint = await deriveChannelHint(secretChannelId);

    const res1 = await sendAlertPush(
      env,
      {
        channelId: secretChannelId,
        deviceToken: "a".repeat(64),
        apnsEnvironment: "sandbox",
        ciphertextBase64: "ZW5jcnlwdGVkLXBheWxvYWQtMQ==",
        contentEncoding: "aes128gcm",
        nowSeconds: 1_700_000_000,
      },
      mockFetch,
    );

    const res2 = await sendAlertPush(
      env,
      {
        channelId: secretChannelId,
        deviceToken: "a".repeat(64),
        apnsEnvironment: "sandbox",
        ciphertextBase64: "ZW5jcnlwdGVkLXBheWxvYWQtMg==",
        contentEncoding: "aes128gcm",
        nowSeconds: 1_700_000_001,
      },
      mockFetch,
    );

    expect(res1).toEqual({ ok: true, status: 200, apnsId: "apns-uuid-123" });
    expect(res2.ok).toBe(true);
    expect(mockFetch).toHaveBeenCalledTimes(2);

    const [url1] = mockFetch.mock.calls[0]!;
    expect(url1).toBe(`https://api.sandbox.push.apple.com/3/device/${"a".repeat(64)}`);
    expect(sentHeaders[0]!.get("authorization")).toMatch(
      /^bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/,
    );
    expect(sentHeaders[0]!.get("apns-topic")).toBe("com.davidsansome.fastermail");
    expect(sentHeaders[0]!.get("apns-push-type")).toBe("alert");
    expect(sentHeaders[0]!.get("apns-priority")).toBe("10");
    expect(sentHeaders[0]!.get("apns-expiration")).toBe(String(1_700_000_000 + 86400));

    // Distinct alert payloads produce distinct collapse IDs so notifications do not overwrite each other
    expect(sentHeaders[0]!.get("apns-collapse-id")).toBeTruthy();
    expect(sentHeaders[1]!.get("apns-collapse-id")).toBeTruthy();
    expect(sentHeaders[0]!.get("apns-collapse-id")).not.toBe(
      sentHeaders[1]!.get("apns-collapse-id"),
    );

    // Bearer channelId secret MUST NOT appear anywhere in payload or collapse-id
    const serialized = JSON.stringify(sentBodies[0]);
    expect(serialized).not.toContain(secretChannelId);
    expect(sentHeaders[0]!.get("apns-collapse-id")).not.toContain(secretChannelId);

    expect(sentBodies[0]!.aps).toEqual({
      "mutable-content": 1,
      alert: {
        title: "Fastermail",
        body: "New message received",
      },
    });
    expect(sentBodies[0]!.fm).toEqual({
      v: 1,
      channelHint: expectedHint,
      kind: "alert",
      ciphertext: "ZW5jcnlwdGVkLXBheWxvYWQtMQ==",
      contentEncoding: "aes128gcm",
    });
  });

  it("sends silent sync push with ONLY background/priority-5/content-available and never alert, mutable-content, or raw channelId", async () => {
    const mockFetch = vi.fn<typeof fetch>(async () => {
      return new Response(null, { status: 200, headers: { "apns-id": "sync-1" } });
    });

    const { env } = createTestEnv({ apnsPrivateKeyPem: keyPair.pkcs8Pem });
    const secretChannelId = "chan_sync_secret_bearer_123456";
    const expectedHint = await deriveChannelHint(secretChannelId);

    const res = await sendSyncPush(
      env,
      {
        channelId: secretChannelId,
        deviceToken: "b".repeat(64),
        apnsEnvironment: "production",
        nowSeconds: 1_700_000_000,
      },
      mockFetch,
    );

    expect(res.ok).toBe(true);
    const [url, init] = mockFetch.mock.calls[0]!;
    expect(url).toBe(`https://api.push.apple.com/3/device/${"b".repeat(64)}`);

    const headers = new Headers(init?.headers);
    expect(headers.get("apns-topic")).toBe("com.davidsansome.fastermail");
    expect(headers.get("apns-push-type")).toBe("background");
    expect(headers.get("apns-priority")).toBe("5");
    expect(headers.get("apns-collapse-id")).toBe(`sync-${expectedHint}`);
    expect(headers.get("apns-expiration")).toBe(String(1_700_000_000 + 3600));

    const bodyStr = init?.body as string;
    expect(bodyStr).not.toContain(secretChannelId);
    const body = JSON.parse(bodyStr) as {
      aps: Record<string, unknown>;
      fm: Record<string, unknown>;
    };
    expect(body.aps).toEqual({ "content-available": 1 });
    expect(body.aps.alert).toBeUndefined();
    expect(body.aps["mutable-content"]).toBeUndefined();
    expect(body.fm).toEqual({
      v: 1,
      channelHint: expectedHint,
      kind: "sync",
    });
  });

  it("handles 403 InvalidProviderToken by invalidating cached JWT and retrying with fresh token", async () => {
    let nowMs = 1_700_000_000_000;
    let attempt = 0;
    const seenAuths: string[] = [];

    const mockFetch = vi.fn<typeof fetch>(async (_url, init) => {
      attempt++;
      seenAuths.push(new Headers(init?.headers).get("authorization") ?? "");
      if (attempt === 1) {
        nowMs += 5000; // advance iat so fresh JWT differs
        return new Response(JSON.stringify({ reason: "InvalidProviderToken" }), {
          status: 403,
        });
      }
      return new Response(null, { status: 200, headers: { "apns-id": "recovered" } });
    });

    const { env } = createTestEnv({
      apnsPrivateKeyPem: keyPair.pkcs8Pem,
      nowFn: () => nowMs,
    });
    resetIsolateJwtCache();

    const res = await sendAlertPush(
      env,
      {
        channelId: "chan_token_recovery_12345678",
        deviceToken: "f".repeat(64),
        apnsEnvironment: "production",
        ciphertextBase64: "abc",
        nowSeconds: Math.floor(nowMs / 1000),
      },
      mockFetch,
    );

    expect(res).toEqual({ ok: true, status: 200, apnsId: "recovered" });
    expect(mockFetch).toHaveBeenCalledTimes(2);
    expect(seenAuths[0]).not.toBe(seenAuths[1]);
  });

  it("rejects oversized ciphertext exceeding APNs 4096-byte limit instead of emitting truncated flag", async () => {
    const hugeCiphertext = "A".repeat(6000);
    const payloadStr = await buildAlertApnsPayload({
      channelId: "chan_1234567890abcdef123456",
      ciphertextBase64: hugeCiphertext,
    });
    expect(payloadStr).toBeNull();

    const mockFetch = vi.fn<typeof fetch>();
    const { env } = createTestEnv({ apnsPrivateKeyPem: keyPair.pkcs8Pem });
    const res = await sendAlertPush(
      env,
      {
        channelId: "chan_1234567890abcdef123456",
        deviceToken: "a".repeat(64),
        apnsEnvironment: "production",
        ciphertextBase64: hugeCiphertext,
      },
      mockFetch,
    );
    expect(res).toEqual({
      ok: false,
      status: 413,
      reason: "PayloadTooLarge",
    });
    expect(mockFetch).not.toHaveBeenCalled();

    const normalPayload = await buildAlertApnsPayload({
      channelId: "chan_1234567890abcdef123456",
      ciphertextBase64: "ZW5jcnlwdGVkLXBheWxvYWQtMQ==",
    });
    expect(normalPayload).not.toBeNull();
    expect(utf8Encode(normalPayload!).byteLength).toBeLessThanOrEqual(
      MAX_APNS_PAYLOAD_BYTES,
    );

    const syncPayload = JSON.parse(await buildSyncApnsPayload("chan_1")) as {
      aps: Record<string, unknown>;
    };
    expect(syncPayload.aps).toEqual({ "content-available": 1 });
  });

  it("supports optional FASTERMAIL_APNS_FORWARDER_URL fallback with forwarder headers", async () => {
    const mockFetch = vi.fn<typeof fetch>(async () => {
      return new Response(null, { status: 200, headers: { "apns-id": "fwd-1" } });
    });

    const { env } = createTestEnv({
      apnsPrivateKeyPem: keyPair.pkcs8Pem,
      overrides: {
        FASTERMAIL_APNS_FORWARDER_URL: "https://apns-fwd.example.com/relay",
        FASTERMAIL_APNS_FORWARDER_AUTH: "fwd-secret-token",
      },
    });

    const res = await sendAlertPush(
      env,
      {
        channelId: "chan_fwd_1234567890abcdef",
        deviceToken: "c".repeat(64),
        apnsEnvironment: "production",
        ciphertextBase64: "abc",
      },
      mockFetch,
    );

    expect(res.ok).toBe(true);
    const [url, init] = mockFetch.mock.calls[0]!;
    expect(url).toBe("https://apns-fwd.example.com/relay");
    const headers = new Headers(init?.headers);
    expect(headers.get("x-apns-target-url")).toBe(
      `https://api.push.apple.com/3/device/${"c".repeat(64)}`,
    );
    expect(headers.get("x-apns-environment")).toBe("production");
    expect(headers.get("x-forwarder-auth")).toBe("fwd-secret-token");
  });

  it("classifies APNs 410 Unregistered, 400 BadDeviceToken, and 429 TooManyRequests accurately", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: keyPair.pkcs8Pem });

    const r410 = await sendAlertPush(
      env,
      {
        channelId: "chan_1234567890abcdef123456",
        deviceToken: "d".repeat(64),
        apnsEnvironment: "production",
        ciphertextBase64: "abc",
      },
      async () =>
        new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 }),
    );
    expect(r410.ok).toBe(false);
    expect(r410.shouldDeleteChannel).toBe(true);
    expect(r410.reason).toBe("Unregistered");

    const rBadToken = await sendAlertPush(
      env,
      {
        channelId: "chan_1234567890abcdef123456",
        deviceToken: "d".repeat(64),
        apnsEnvironment: "production",
        ciphertextBase64: "abc",
      },
      async () =>
        new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 }),
    );
    expect(rBadToken.ok).toBe(false);
    expect(rBadToken.shouldDeleteChannel).toBe(true);
    expect(rBadToken.reason).toBe("BadDeviceToken");

    const r429 = await sendAlertPush(
      env,
      {
        channelId: "chan_1234567890abcdef123456",
        deviceToken: "d".repeat(64),
        apnsEnvironment: "production",
        ciphertextBase64: "abc",
      },
      async () =>
        new Response(JSON.stringify({ reason: "TooManyRequests" }), {
          status: 429,
          headers: { "retry-after": "90" },
        }),
    );
    expect(r429.ok).toBe(false);
    expect(r429.shouldBackoff).toBe(true);
    expect(r429.retryAfterSeconds).toBe(90);
  });
});
