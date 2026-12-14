import { beforeAll, describe, expect, it, vi } from "vitest";
import {
  base64UrlEncode,
  deriveDeviceKey,
  signProxyMessage,
  utf8Encode,
} from "../src/crypto.js";
import { SlidingWindowRateLimiter } from "../src/ssrf.js";
import { handleUnsubProxy } from "../src/unsubProxy.js";
import { createTestEnv, generateTestP256KeyPair } from "./helpers/mockDO.js";

const BASE_NOW_MS = 1_700_000_000_000;
const BASE_NOW_SEC = Math.floor(BASE_NOW_MS / 1000);

describe("Authenticated One-Click Unsubscribe Proxy (POST /unsub)", () => {
  let apnsKey: Awaited<ReturnType<typeof generateTestP256KeyPair>>;

  beforeAll(async () => {
    apnsKey = await generateTestP256KeyPair();
  });

  it("verifies v1|unsub|u|exp HMAC and sends fixed List-Unsubscribe=One-Click POST with zero cookies/client headers", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });

    const targetUrl = "https://lists.example.org/unsubscribe?id=9981";
    const u = base64UrlEncode(utf8Encode(targetUrl));
    const exp = String(BASE_NOW_SEC + 600);
    const deviceKey = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, "dev-unsub-1");
    const sig = await signProxyMessage(deviceKey, `v1|unsub|${u}|${exp}`);

    const upstreamFetch = vi.fn<typeof fetch>(async (url, init) => {
      expect(url).toBe(targetUrl);
      expect(init?.method).toBe("POST");
      expect(init?.redirect).toBe("manual");
      expect(init?.body).toBe("List-Unsubscribe=One-Click");
      const h = new Headers(init?.headers);
      expect(h.get("content-type")).toBe("application/x-www-form-urlencoded");
      expect(h.get("cookie")).toBeNull();
      expect(h.get("referer")).toBeNull();
      expect(h.get("authorization")).toBeNull();
      return new Response("Unsubscribed", { status: 200 });
    });

    const req = new Request(
      `https://proxy.fastermail.test/unsub?did=dev-unsub-1&u=${encodeURIComponent(u)}&exp=${exp}&sig=${encodeURIComponent(sig)}`,
      {
        method: "POST",
        headers: {
          cookie: "should-not-forward=1",
          referer: "https://mail.private.example/",
          authorization: "Bearer should-not-forward",
        },
      },
    );

    const res = await handleUnsubProxy(req, env, {
      fetchFn: upstreamFetch,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ ok: true, upstreamStatus: 200 });
    expect(upstreamFetch).toHaveBeenCalledTimes(1);
  });

  it("accepts JSON body parameters, enforces domain separation against /img, and only follows 307/308 redirects (never re-POSTing on 303)", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });
    const targetUrl = "https://lists.example.org/one-click";
    const u = base64UrlEncode(utf8Encode(targetUrl));
    const exp = BASE_NOW_SEC + 600;
    const deviceKey = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, "dev-unsub-2");

    // Signature created for /img (`v1|u|exp`) MUST NOT validate on /unsub (`v1|unsub|u|exp`)
    const imgSig = await signProxyMessage(deviceKey, `v1|${u}|${exp}`);
    const upstreamFetch = vi.fn<typeof fetch>(
      async () => new Response(null, { status: 204 }),
    );

    const badReq = new Request("https://proxy.fastermail.test/unsub", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ did: "dev-unsub-2", u, exp, sig: imgSig }),
    });
    const badRes = await handleUnsubProxy(badReq, env, {
      fetchFn: upstreamFetch,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(badRes.status).toBe(403);
    expect(upstreamFetch).not.toHaveBeenCalled();

    // Proper unsub signature succeeds via JSON body
    const unsubSig = await signProxyMessage(deviceKey, `v1|unsub|${u}|${exp}`);
    const goodReq = new Request("https://proxy.fastermail.test/unsub", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ did: "dev-unsub-2", u, exp, sig: unsubSig }),
    });
    const goodRes = await handleUnsubProxy(goodReq, env, {
      fetchFn: upstreamFetch,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(goodRes.status).toBe(200);
    expect(await goodRes.json()).toEqual({ ok: true, upstreamStatus: 204 });

    // 303 See Other MUST NOT be followed with another POST
    const seeOtherFetch = vi.fn<typeof fetch>(
      async () =>
        new Response(null, {
          status: 303,
          headers: { location: "https://lists.example.org/other-action" },
        }),
    );
    const seeOtherReq = new Request("https://proxy.fastermail.test/unsub", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ did: "dev-unsub-2", u, exp, sig: unsubSig }),
    });
    const seeOtherRes = await handleUnsubProxy(seeOtherReq, env, {
      fetchFn: seeOtherFetch,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(seeOtherFetch).toHaveBeenCalledTimes(1);
    expect(seeOtherRes.status).toBe(502);
    expect(await seeOtherRes.json()).toEqual({ ok: false, upstreamStatus: 303 });
  });

  it("blocks SSRF targets, SSRF 307/308 redirect hops, denied devices, and rate limit bursts", async () => {
    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      overrides: {
        FASTERMAIL_DENIED_DEVICE_IDS: "bad-dev",
        UNSUB_RATE_LIMIT_PER_MIN: "1",
      },
    });
    const upstreamFetch = vi.fn<typeof fetch>();

    const makeReq = async (did: string, targetUrl: string) => {
      const u = base64UrlEncode(utf8Encode(targetUrl));
      const exp = String(BASE_NOW_SEC + 300);
      const key = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, did);
      const sig = await signProxyMessage(key, `v1|unsub|${u}|${exp}`);
      return new Request(
        `https://proxy.fastermail.test/unsub?did=${did}&u=${u}&exp=${exp}&sig=${sig}`,
        { method: "POST" },
      );
    };

    expect(
      (
        await handleUnsubProxy(
          await makeReq("bad-dev", "https://lists.example.org/u"),
          env,
          { fetchFn: upstreamFetch, rateLimiter: new SlidingWindowRateLimiter(), nowMs: () => BASE_NOW_MS },
        )
      ).status,
    ).toBe(403);

    for (const evil of [
      "http://127.0.0.1/unsub",
      "http://[::1]/unsub",
      "https://lists.example.org:8443/unsub",
      "https://proxy.fastermail.test/unsub",
    ]) {
      expect(
        (
          await handleUnsubProxy(await makeReq("good-dev", evil), env, {
            fetchFn: upstreamFetch,
            rateLimiter: new SlidingWindowRateLimiter(),
            nowMs: () => BASE_NOW_MS,
          })
        ).status,
      ).toBe(400);
    }
    expect(upstreamFetch).not.toHaveBeenCalled();

    const redirectFetch = vi.fn<typeof fetch>(async () => {
      return new Response(null, {
        status: 307,
        headers: { location: "http://169.254.169.254/latest/meta-data" },
      });
    });
    const resRedir = await handleUnsubProxy(
      await makeReq("good-dev", "https://lists.example.org/start"),
      env,
      {
        fetchFn: redirectFetch,
        rateLimiter: new SlidingWindowRateLimiter(),
        nowMs: () => BASE_NOW_MS,
      },
    );
    expect(resRedir.status).toBe(400);
    expect(redirectFetch).toHaveBeenCalledTimes(1);

    const rl = new SlidingWindowRateLimiter();
    const okFetch = vi.fn<typeof fetch>(async () => new Response(null, { status: 200 }));
    const first = await handleUnsubProxy(
      await makeReq("rl-dev", "https://lists.example.org/1"),
      env,
      { fetchFn: okFetch, rateLimiter: rl, nowMs: () => BASE_NOW_MS },
    );
    expect(first.status).toBe(200);
    const second = await handleUnsubProxy(
      await makeReq("rl-dev", "https://lists.example.org/2"),
      env,
      { fetchFn: okFetch, rateLimiter: rl, nowMs: () => BASE_NOW_MS },
    );
    expect(second.status).toBe(429);
  });
});
