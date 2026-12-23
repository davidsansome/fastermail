import { beforeAll, describe, expect, it, vi } from "vitest";
import {
  base64UrlEncode,
  bytesToHex,
  deriveDeviceKey,
  hmacSha256,
  signProxyMessage,
  utf8Encode,
} from "../src/crypto.js";
import { handleImageProxy, PayloadTooLargeError } from "../src/imageProxy.js";
import { SlidingWindowRateLimiter } from "../src/ssrf.js";
import { MAX_EXP_AHEAD_SECONDS, MAX_IMAGE_BYTES } from "../src/types.js";
import {
  createTestEnv,
  generateTestP256KeyPair,
  MockEdgeCache,
} from "./helpers/mockDO.js";

const BASE_NOW_MS = 1_700_000_000_000;
const BASE_NOW_SEC = Math.floor(BASE_NOW_MS / 1000);

// Valid leading magic bytes for each of the 5 allowed raster formats
const MAGIC_PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0]);
const MAGIC_JPEG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0, 0x10, 0x4a, 0x46, 0x49, 0x46, 0, 1]);
const MAGIC_GIF = new Uint8Array([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 1, 0, 1, 0, 0, 0]);
const MAGIC_WEBP = new Uint8Array([
  0x52, 0x49, 0x46, 0x46, 0x1a, 0, 0, 0, 0x57, 0x45, 0x42, 0x50,
]);
const MAGIC_AVIF = new Uint8Array([
  0, 0, 0, 0x1c, 0x66, 0x74, 0x79, 0x70, 0x61, 0x76, 0x69, 0x66,
]);

async function makeSignedImgRequest(params: {
  masterSecret: string;
  did: string;
  targetUrl: string;
  exp?: number;
  sigFormat?: "base64url" | "hex";
  workerHost?: string;
  extraHeaders?: Record<string, string>;
}): Promise<Request> {
  const u = base64UrlEncode(utf8Encode(params.targetUrl));
  const exp = String(params.exp ?? BASE_NOW_SEC + 3600);
  const deviceKey = await deriveDeviceKey(params.masterSecret, params.did);
  const msg = `v1|${u}|${exp}`;
  const sig =
    params.sigFormat === "hex"
      ? bytesToHex(await hmacSha256(deviceKey, utf8Encode(msg)))
      : await signProxyMessage(deviceKey, msg);

  const host = params.workerHost ?? "proxy.fastermail.test";
  const url = `https://${host}/img?did=${encodeURIComponent(params.did)}&u=${encodeURIComponent(u)}&exp=${exp}&sig=${encodeURIComponent(sig)}`;
  return new Request(url, {
    method: "GET",
    headers: params.extraHeaders,
  });
}

describe("Stateless Per-Device Signed Image Proxy (GET /img)", () => {
  let apnsKey: Awaited<ReturnType<typeof generateTestP256KeyPair>>;

  beforeAll(async () => {
    apnsKey = await generateTestP256KeyPair();
  });

  it("proxies valid signed raster images, strips client headers, sets strict security headers, and caches in caches.default", async () => {
    const upstreamFetch = vi.fn<typeof fetch>(async (_url, init) => {
      const h = new Headers(init?.headers);
      expect(h.get("cookie")).toBeNull();
      expect(h.get("referer")).toBeNull();
      expect(h.get("authorization")).toBeNull();
      expect(h.get("x-client-secret")).toBeNull();
      expect(init?.redirect).toBe("manual");

      return new Response(MAGIC_PNG, {
        status: 200,
        headers: {
          "content-type": "image/png; charset=binary",
          "set-cookie": "tracker=evil",
        },
      });
    });

    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });
    const cache = new MockEdgeCache();
    const waitUntilPromises: Promise<unknown>[] = [];
    const ctx = {
      waitUntil: (p: Promise<unknown>) => waitUntilPromises.push(p),
    } as unknown as ExecutionContext;

    const req1 = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "device-img-1",
      targetUrl: "https://cdn.example.com/photo.png",
      extraHeaders: {
        cookie: "session=secret",
        referer: "https://mail.private.example/",
        authorization: "Bearer should-strip",
        "x-client-secret": "nope",
      },
    });

    const res1 = await handleImageProxy(req1, env, ctx, {
      fetchFn: upstreamFetch,
      cache: cache as unknown as Cache,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });

    expect(res1.status).toBe(200);
    expect(res1.headers.get("content-type")).toBe("image/png");
    expect(res1.headers.get("x-content-type-options")).toBe("nosniff");
    expect(res1.headers.get("content-security-policy")).toBe(
      "default-src 'none'; sandbox",
    );
    expect(res1.headers.get("content-disposition")).toBe('inline; filename="img"');
    expect(res1.headers.get("cache-control")).toBe("public, max-age=604800");
    expect(res1.headers.get("set-cookie")).toBeNull();

    const body1 = new Uint8Array(await res1.arrayBuffer());
    expect(body1).toEqual(MAGIC_PNG);
    await Promise.all(waitUntilPromises);
    expect(upstreamFetch).toHaveBeenCalledTimes(1);
    expect(cache.size()).toBe(1);

    // Second authenticated request (hex fallback) hits edge cache with 0 upstream calls
    const req2 = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "device-img-2",
      targetUrl: "https://cdn.example.com/photo.png",
      sigFormat: "hex",
    });
    const res2 = await handleImageProxy(req2, env, ctx, {
      fetchFn: upstreamFetch,
      cache: cache as unknown as Cache,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(res2.status).toBe(200);
    expect(new Uint8Array(await res2.arrayBuffer())).toEqual(MAGIC_PNG);
    expect(upstreamFetch).toHaveBeenCalledTimes(1);

    // Unauthenticated caller cannot read cached entry
    const badReq = new Request(
      `https://proxy.fastermail.test/img?did=device-img-1&u=${base64UrlEncode(utf8Encode("https://cdn.example.com/photo.png"))}&exp=${BASE_NOW_SEC + 3600}&sig=${"A".repeat(43)}`,
    );
    const badRes = await handleImageProxy(badReq, env, ctx, {
      fetchFn: upstreamFetch,
      cache: cache as unknown as Cache,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(badRes.status).toBe(403);
  });

  it("rejects delimiter injection (unsub signature replayed on /img), expired exp, exp > 14 days, revoked did, and rate limits", async () => {
    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      overrides: {
        FASTERMAIL_DENIED_DEVICE_IDS: "revoked-dev-1,revoked-dev-2",
        IMG_RATE_LIMIT_PER_MIN: "2",
      },
    });
    const upstreamFetch = vi.fn<typeof fetch>(
      async () =>
        new Response(MAGIC_JPEG, {
          status: 200,
          headers: { "content-type": "image/jpeg" },
        }),
    );
    const rateLimiter = new SlidingWindowRateLimiter();

    // Delimiter injection attempt: valid /unsub signature replayed with u = "unsub|<target>"
    const uReal = base64UrlEncode(utf8Encode("https://cdn.example.com/a.jpg"));
    const expStr = String(BASE_NOW_SEC + 3600);
    const key = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, "dev-ok");
    const unsubSig = await signProxyMessage(key, `v1|unsub|${uReal}|${expStr}`);
    const delimiterAttack = new Request(
      `https://proxy.fastermail.test/img?did=dev-ok&u=${encodeURIComponent(`unsub|${uReal}`)}&exp=${expStr}&sig=${unsubSig}`,
    );
    expect(
      (
        await handleImageProxy(delimiterAttack, env, undefined, {
          fetchFn: upstreamFetch,
          cache: null,
          rateLimiter,
          nowMs: () => BASE_NOW_MS,
        })
      ).status,
    ).toBe(400);

    // Expired
    const expiredReq = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-ok",
      targetUrl: "https://cdn.example.com/a.jpg",
      exp: BASE_NOW_SEC - 1,
    });
    expect(
      (
        await handleImageProxy(expiredReq, env, undefined, {
          fetchFn: upstreamFetch,
          cache: null,
          rateLimiter,
          nowMs: () => BASE_NOW_MS,
        })
      ).status,
    ).toBe(403);

    // > 14 days ahead
    const tooFarReq = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-ok",
      targetUrl: "https://cdn.example.com/a.jpg",
      exp: BASE_NOW_SEC + MAX_EXP_AHEAD_SECONDS + 1,
    });
    expect(
      (
        await handleImageProxy(tooFarReq, env, undefined, {
          fetchFn: upstreamFetch,
          cache: null,
          rateLimiter,
          nowMs: () => BASE_NOW_MS,
        })
      ).status,
    ).toBe(400);

    // Revoked device
    const revokedReq = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "revoked-dev-1",
      targetUrl: "https://cdn.example.com/a.jpg",
    });
    expect(
      (
        await handleImageProxy(revokedReq, env, undefined, {
          fetchFn: upstreamFetch,
          cache: null,
          rateLimiter,
          nowMs: () => BASE_NOW_MS,
        })
      ).status,
    ).toBe(403);

    // Rate limit: 2 allowed, 3rd returns 429
    for (let i = 0; i < 2; i++) {
      const okReq = await makeSignedImgRequest({
        masterSecret: env.FASTERMAIL_MASTER_SECRET,
        did: "dev-rl",
        targetUrl: `https://cdn.example.com/${i}.jpg`,
      });
      expect(
        (
          await handleImageProxy(okReq, env, undefined, {
            fetchFn: upstreamFetch,
            cache: null,
            rateLimiter,
            nowMs: () => BASE_NOW_MS,
          })
        ).status,
      ).toBe(200);
    }

    const thirdReq = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-rl",
      targetUrl: "https://cdn.example.com/3.jpg",
    });
    const thirdRes = await handleImageProxy(thirdReq, env, undefined, {
      fetchFn: upstreamFetch,
      cache: null,
      rateLimiter,
      nowMs: () => BASE_NOW_MS,
    });
    expect(thirdRes.status).toBe(429);
    expect(Number(thirdRes.headers.get("retry-after"))).toBeGreaterThan(0);
  });

  it("blocks IP literals (IPv4/IPv6/numeric), non-80/443 ports, non-http(s) schemes, localhost, and Worker self-loops", async () => {
    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      overrides: { WORKER_HOSTNAMES: "alt-proxy.fastermail.test" },
    });
    const upstreamFetch = vi.fn<typeof fetch>();

    const blockedUrls = [
      "http://127.0.0.1/secret.png",
      "http://169.254.169.254/latest/meta-data/",
      "http://10.0.0.1/internal.png",
      "http://2130706433/int-ip.png",
      "http://0x7f000001/hex-ip.png",
      "http://127.1/short-ip.png",
      "http://[::1]/ipv6-loopback.png",
      "http://[::ffff:127.0.0.1]/ipv6-mapped.png",
      "http://localhost/local.png",
      "https://metadata.google.internal/computeMetadata/v1/",
      "https://printer.local/img.png",
      "https://cdn.example.com:8080/nonstandard-port.png",
      "http://cdn.example.com:22/ssh.png",
      "ftp://cdn.example.com/file.png",
      "file:///etc/passwd",
      "https://user:pass@cdn.example.com/creds.png",
      "https://proxy.fastermail.test/img?did=loop",
      "https://alt-proxy.fastermail.test/img?did=loop",
    ];

    for (const targetUrl of blockedUrls) {
      const req = await makeSignedImgRequest({
        masterSecret: env.FASTERMAIL_MASTER_SECRET,
        did: "dev-ssrf",
        targetUrl,
      });
      const res = await handleImageProxy(req, env, undefined, {
        fetchFn: upstreamFetch,
        cache: null,
        rateLimiter: new SlidingWindowRateLimiter(),
        nowMs: () => BASE_NOW_MS,
      });
      expect(res.status, `Expected ${targetUrl} to be blocked`).toBe(400);
    }

    expect(upstreamFetch).not.toHaveBeenCalled();
  });

  it("re-validates every redirect hop (blocks SSRF redirect to IP literal / Worker host and enforces max 3 hops)", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });

    const ssrfRedirectFetch = vi.fn<typeof fetch>(async () => {
      return new Response(null, {
        status: 302,
        headers: { location: "http://169.254.169.254/latest/meta-data" },
      });
    });
    const req1 = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-redir",
      targetUrl: "https://legit.example.com/start.png",
    });
    const res1 = await handleImageProxy(req1, env, undefined, {
      fetchFn: ssrfRedirectFetch,
      cache: null,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(res1.status).toBe(400);
    expect(ssrfRedirectFetch).toHaveBeenCalledTimes(1);

    let hops = 0;
    const threeHopFetch = vi.fn<typeof fetch>(async () => {
      hops++;
      if (hops <= 3) {
        return new Response(null, {
          status: 302,
          headers: { location: `https://hop${hops}.example.com/img.webp` },
        });
      }
      return new Response(MAGIC_WEBP, {
        status: 200,
        headers: { "content-type": "image/webp" },
      });
    });
    const req2 = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-redir",
      targetUrl: "https://hop0.example.com/img.webp",
    });
    const res2 = await handleImageProxy(req2, env, undefined, {
      fetchFn: threeHopFetch,
      cache: null,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(res2.status).toBe(200);
    expect(res2.headers.get("content-type")).toBe("image/webp");
    expect(threeHopFetch).toHaveBeenCalledTimes(4);

    const fourHopFetch = vi.fn<typeof fetch>(async (url) => {
      return new Response(null, {
        status: 302,
        headers: { location: `${url.toString()}x` },
      });
    });
    const req3 = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-redir",
      targetUrl: "https://loop.example.com/a",
    });
    const res3 = await handleImageProxy(req3, env, undefined, {
      fetchFn: fourHopFetch,
      cache: null,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(res3.status).toBe(502);
    expect(fourHopFetch).toHaveBeenCalledTimes(4);
  });

  it("allows ONLY raster image MIME types + matching magic bytes, rejecting SVG and spoofed Content-Type with 415", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });

    const allowedCases: Array<[string, Uint8Array]> = [
      ["image/png", MAGIC_PNG],
      ["image/jpeg", MAGIC_JPEG],
      ["image/gif", MAGIC_GIF],
      ["image/webp", MAGIC_WEBP],
      ["image/avif", MAGIC_AVIF],
    ];

    for (const [allowed, bytes] of allowedCases) {
      const req = await makeSignedImgRequest({
        masterSecret: env.FASTERMAIL_MASTER_SECRET,
        did: "dev-mime",
        targetUrl: "https://cdn.example.com/pic",
      });
      const res = await handleImageProxy(req, env, undefined, {
        fetchFn: async () =>
          new Response(bytes, {
            status: 200,
            headers: { "content-type": `${allowed}; charset=utf-8` },
          }),
        cache: null,
        rateLimiter: new SlidingWindowRateLimiter(),
        nowMs: () => BASE_NOW_MS,
      });
      expect(res.status, `Expected ${allowed} to pass`).toBe(200);
      expect(res.headers.get("content-type")).toBe(allowed);
    }

    // Spoofed Content-Type: image/png carrying SVG/HTML bytes -> rejected with 415!
    const spoofReq = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-mime",
      targetUrl: "https://cdn.example.com/spoofed.png",
    });
    const spoofRes = await handleImageProxy(spoofReq, env, undefined, {
      fetchFn: async () =>
        new Response("<svg xmlns='http://www.w3.org/2000/svg' onload=alert(1)/>", {
          status: 200,
          headers: { "content-type": "image/png" },
        }),
      cache: null,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(spoofRes.status).toBe(415);

    for (const rejected of [
      "image/svg+xml",
      "image/svg+xml; charset=utf-8",
      "text/html",
      "application/javascript",
      "application/pdf",
      "image/x-icon",
    ]) {
      const req = await makeSignedImgRequest({
        masterSecret: env.FASTERMAIL_MASTER_SECRET,
        did: "dev-mime",
        targetUrl: "https://cdn.example.com/evil",
      });
      const res = await handleImageProxy(req, env, undefined, {
        fetchFn: async () =>
          new Response("<svg onload=alert(1)/>", {
            status: 200,
            headers: { "content-type": rejected },
          }),
        cache: null,
        rateLimiter: new SlidingWindowRateLimiter(),
        nowMs: () => BASE_NOW_MS,
      });
      expect(res.status, `Expected ${rejected} to return 415`).toBe(415);
    }
  });

  it("serves mislabelled raster images using the type found in their bytes", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });
    const cases: Array<[string | null, Uint8Array, string]> = [
      ["image/jpg", MAGIC_JPEG, "image/jpeg"],
      ["image/png", MAGIC_JPEG, "image/jpeg"],
      ["application/octet-stream", MAGIC_PNG, "image/png"],
      [null, MAGIC_GIF, "image/gif"],
    ];
    for (const [declared, bytes, expected] of cases) {
      const req = await makeSignedImgRequest({
        masterSecret: env.FASTERMAIL_MASTER_SECRET,
        did: "dev-mislabelled",
        targetUrl: "https://cdn.example.com/pic",
      });
      const res = await handleImageProxy(req, env, undefined, {
        fetchFn: async () =>
          new Response(bytes, declared ? { headers: { "content-type": declared } } : undefined),
        cache: null,
        rateLimiter: new SlidingWindowRateLimiter(),
        nowMs: () => BASE_NOW_MS,
      });
      expect(res.status, `declared ${declared}`).toBe(200);
      expect(res.headers.get("content-type")).toBe(expected);
    }
  });

  it("does not rate limit cached images, and passes a missing image through as 404", async () => {
    const { env } = createTestEnv({
      apnsPrivateKeyPem: apnsKey.pkcs8Pem,
      overrides: { IMG_RATE_LIMIT_PER_MIN: "1" },
    });
    const rateLimiter = new SlidingWindowRateLimiter();
    const cache = {
      match: async () => new Response(MAGIC_PNG, { headers: { "content-type": "image/png" } }),
    } as unknown as Cache;
    const send = async (cacheOverride: Cache | null) =>
      handleImageProxy(
        await makeSignedImgRequest({
          masterSecret: env.FASTERMAIL_MASTER_SECRET,
          did: "dev-cached",
          targetUrl: "https://cdn.example.com/pic",
        }),
        env,
        undefined,
        {
          fetchFn: async () => new Response("gone", { status: 404 }),
          cache: cacheOverride,
          rateLimiter,
          nowMs: () => BASE_NOW_MS,
        },
      );
    for (let i = 0; i < 5; i++) {
      expect((await send(cache)).status).toBe(200);
    }
    expect((await send(null)).status).toBe(404);
    expect((await send(null)).status).toBe(429);
  });

  it("enforces hard 10 MB streaming byte cap via counting TransformStream even when Content-Length lies", async () => {
    const { env } = createTestEnv({ apnsPrivateKeyPem: apnsKey.pkcs8Pem });

    // 1. Declared Content-Length > 10 MB -> rejected immediately with 413
    const reqDeclared = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-size",
      targetUrl: "https://cdn.example.com/huge.png",
    });
    const resDeclared = await handleImageProxy(reqDeclared, env, undefined, {
      fetchFn: async () =>
        new Response(MAGIC_PNG, {
          status: 200,
          headers: {
            "content-type": "image/png",
            "content-length": String(MAX_IMAGE_BYTES + 1),
          },
        }),
      cache: null,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    expect(resDeclared.status).toBe(413);

    // 2. Lying upstream: valid PNG header + Content-Length: 100, streams 10 MB + 1 byte
    const cache = new MockEdgeCache();
    const waitUntilPromises: Promise<unknown>[] = [];
    const ctx = {
      waitUntil: (p: Promise<unknown>) => waitUntilPromises.push(p),
    } as unknown as ExecutionContext;

    const firstChunk1MB = new Uint8Array(1024 * 1024);
    firstChunk1MB.set(MAGIC_PNG, 0);
    const restChunk1MB = new Uint8Array(1024 * 1024);

    let chunksSent = 0;
    const lyingStream = new ReadableStream<Uint8Array>({
      pull(controller) {
        if (chunksSent === 0) {
          chunksSent++;
          controller.enqueue(firstChunk1MB);
        } else if (chunksSent < 10) {
          chunksSent++;
          controller.enqueue(restChunk1MB);
        } else if (chunksSent === 10) {
          chunksSent++;
          controller.enqueue(new Uint8Array([0xff])); // 10 MB + 1 byte!
        } else {
          controller.close();
        }
      },
    });

    const reqLying = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-size",
      targetUrl: "https://cdn.example.com/liar.png",
    });
    const resLying = await handleImageProxy(reqLying, env, ctx, {
      fetchFn: async () =>
        new Response(lyingStream, {
          status: 200,
          headers: {
            "content-type": "image/png",
            "content-length": "100",
          },
        }),
      cache: cache as unknown as Cache,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });

    await expect(resLying.arrayBuffer()).rejects.toThrow(PayloadTooLargeError);
    await Promise.all(waitUntilPromises);
    expect(cache.size()).toBe(0);

    // 3. Exactly 10 MB (10 * 1024 * 1024 bytes) succeeds cleanly
    let exactChunks = 0;
    const exactStream = new ReadableStream<Uint8Array>({
      pull(controller) {
        if (exactChunks === 0) {
          exactChunks++;
          controller.enqueue(firstChunk1MB);
        } else if (exactChunks < 10) {
          exactChunks++;
          controller.enqueue(restChunk1MB);
        } else {
          controller.close();
        }
      },
    });
    const reqExact = await makeSignedImgRequest({
      masterSecret: env.FASTERMAIL_MASTER_SECRET,
      did: "dev-size",
      targetUrl: "https://cdn.example.com/exact10mb.png",
    });
    const resExact = await handleImageProxy(reqExact, env, undefined, {
      fetchFn: async () =>
        new Response(exactStream, {
          status: 200,
          headers: { "content-type": "image/png" },
        }),
      cache: null,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => BASE_NOW_MS,
    });
    const exactBuf = await resExact.arrayBuffer();
    expect(exactBuf.byteLength).toBe(MAX_IMAGE_BYTES);
  });
});
