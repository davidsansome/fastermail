import { beforeAll, describe, expect, it } from "vitest";
import { base64UrlEncode, deriveDeviceKey, utf8Encode } from "../src/crypto.js";
import { handleRequest } from "../src/index.js";
import { SlidingWindowRateLimiter } from "../src/ssrf.js";
import {
  createAppAttestAssertionBase64,
  createAppAttestAttestationBase64,
  createTestEnv,
  generateTestP256KeyPair,
} from "./helpers/mockDO.js";

const URL_BASE = "https://push.fastermail.test";

type TestEnv = ReturnType<typeof createTestEnv>["env"];
type KeyPair = Awaited<ReturnType<typeof generateTestP256KeyPair>>;

describe("POST /push/proxy-key", () => {
  let apnsKey: KeyPair;
  let rootCaKey: KeyPair;
  let attestKey: KeyPair;

  beforeAll(async () => {
    apnsKey = await generateTestP256KeyPair();
    rootCaKey = await generateTestP256KeyPair();
    attestKey = await generateTestP256KeyPair();
  });

  function send(
    env: TestEnv,
    path: string,
    body: string,
    headers: Record<string, string> = {},
    registerRateLimiter = new SlidingWindowRateLimiter(),
  ) {
    return handleRequest(
      new Request(`${URL_BASE}${path}`, {
        method: "POST",
        headers: { "content-type": "application/json", ...headers },
        body,
      }),
      env,
      undefined,
      { registerRateLimiter },
    );
  }

  /** Attests `attestKey` and returns the server-derived deviceId. */
  async function attest(env: TestEnv): Promise<string> {
    const keyId = attestKey.keyIdBase64;
    const challengeRes = await send(env, "/push/attest/challenge", JSON.stringify({ keyId }));
    const { challenge } = (await challengeRes.json()) as { challenge: string };
    const attestationObject = await createAppAttestAttestationBase64({
      leafKeyPair: attestKey,
      rootCaPrivateKey: rootCaKey.privateKey,
      appId: env.APP_ATTEST_APP_ID!,
      challenge,
      environment: "production",
    });
    const res = await send(env, "/push/attest", JSON.stringify({ keyId, challenge, attestationObject }));
    return ((await res.json()) as { deviceId: string }).deviceId;
  }

  async function assertionHeaders(env: TestEnv, body: string, counter: number) {
    return {
      "x-app-attest-key-id": attestKey.keyIdBase64,
      "x-app-attest-assertion": await createAppAttestAssertionBase64({
        privateKey: attestKey.privateKey,
        appId: env.APP_ATTEST_APP_ID!,
        counter,
        clientDataBytes: utf8Encode(body),
      }),
    };
  }

  function attestEnv(overrides: Record<string, string> = {}) {
    return createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      overrides: {
        DEV_MODE: "false",
        APP_ATTEST_ROOT_CA_SPKI_BASE64: rootCaKey.spkiBase64,
        ...overrides,
      },
    }).env;
  }

  it("issues the attested device its own key, without a push channel", async () => {
    const env = attestEnv();
    const deviceId = await attest(env);

    const body = "{}";
    const res = await send(env, "/push/proxy-key", body, await assertionHeaders(env, body, 1));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      deviceId,
      deviceKey: base64UrlEncode(await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, deviceId)),
    });
  });

  it("refuses unauthenticated and replayed requests", async () => {
    const env = attestEnv();
    await attest(env);
    const body = "{}";

    expect((await send(env, "/push/proxy-key", body)).status).toBe(401);
    const bypass = await send(env, "/push/proxy-key", JSON.stringify({ deviceId: "spoofed-device" }), {
      "x-dev-attest-bypass": "local-dev-bypass-secret",
    });
    expect(bypass.status).toBe(401);

    const headers = await assertionHeaders(env, body, 1);
    expect((await send(env, "/push/proxy-key", body, headers)).status).toBe(200);
    expect((await send(env, "/push/proxy-key", body, headers)).status).toBe(401);
  });

  it("never issues the key of a deviceId the caller has not proven", async () => {
    const env = attestEnv();
    await attest(env);
    const body = JSON.stringify({ deviceId: "someone-elses-device" });

    const res = await send(env, "/push/proxy-key", body, await assertionHeaders(env, body, 1));
    expect(res.status).toBe(403);
    expect(await res.json()).not.toHaveProperty("deviceKey");
  });

  it("is rate limited like registration and refuses revoked devices", async () => {
    const env = attestEnv({ REGISTER_RATE_LIMIT_PER_MIN: "2" });
    const deviceId = await attest(env);
    const limiter = new SlidingWindowRateLimiter();
    const statuses: number[] = [];
    for (let counter = 1; counter <= 3; counter++) {
      const res = await send(env, "/push/proxy-key", "{}", await assertionHeaders(env, "{}", counter), limiter);
      statuses.push(res.status);
    }
    expect(statuses).toEqual([200, 200, 429]);

    env.FASTERMAIL_DENIED_DEVICE_IDS = deviceId;
    const revoked = await send(env, "/push/proxy-key", "{}", await assertionHeaders(env, "{}", 4));
    expect(revoked.status).toBe(403);
  });

  it("rejects a body that isn't an object, and keeps the key out of caches", async () => {
    const env = attestEnv();
    await attest(env);

    let counter = 1;
    for (const body of ["null", "[]", "1"]) {
      const res = await send(env, "/push/proxy-key", body, await assertionHeaders(env, body, counter++));
      expect(res.status).toBe(400);
    }
    const res = await send(env, "/push/proxy-key", "{}", await assertionHeaders(env, "{}", counter));
    expect(res.status).toBe(200);
    expect(res.headers.get("cache-control")).toBe("no-store");
  });
});
