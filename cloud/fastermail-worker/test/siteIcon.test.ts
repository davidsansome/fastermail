import { beforeAll, describe, expect, it, vi } from "vitest";
import { base64UrlEncode, deriveDeviceKey, signProxyMessage, utf8Encode } from "../src/crypto.js";
import { handleImageProxy } from "../src/imageProxy.js";
import { handleSiteIcon, iconLinks, siteDomain } from "../src/siteIcon.js";
import { SlidingWindowRateLimiter } from "../src/ssrf.js";
import type { Env } from "../src/types.js";
import { createTestEnv, generateTestP256KeyPair, MockEdgeCache } from "./helpers/mockDO.js";

const NOW_MS = 1_700_000_000_000;
const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0]);
const ICO = new Uint8Array([0, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0]);

describe("Site icons (GET /icon)", () => {
  let env: Env;

  beforeAll(async () => {
    env = createTestEnv({ apnsPrivateKeyPem: (await generateTestP256KeyPair()).pkcs8Pem }).env;
  });

  async function signedRequest(domain: string, prefix = "v1|icon", path = "/icon"): Promise<Request> {
    const u = base64UrlEncode(utf8Encode(domain));
    const exp = NOW_MS / 1000 + 3600;
    const key = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, "dev");
    const sig = await signProxyMessage(key, `${prefix}|${u}|${exp}`);
    return new Request(`https://proxy.fastermail.test${path}?did=dev&u=${u}&exp=${exp}&sig=${sig}`);
  }

  /** Serves the given pages, and 404 for anything else. */
  function site(pages: Record<string, () => Response>) {
    const fetchFn = vi.fn<typeof fetch>(async (url) => pages[url.toString()]?.() ?? new Response("", { status: 404 }));
    const cache = new MockEdgeCache();
    const deps = {
      fetchFn,
      cache: cache as unknown as Cache,
      rateLimiter: new SlidingWindowRateLimiter(),
      nowMs: () => NOW_MS,
    };
    return { fetchFn, get: async (domain: string) => handleSiteIcon(await signedRequest(domain), env, undefined, deps), deps };
  }

  it("finds the registered domain, and skips personal mail providers and non-domains", () => {
    expect(siteDomain("Email.News.Example.com")).toBe("example.com");
    expect(siteDomain("mail.shop.co.uk")).toBe("shop.co.uk");
    expect(siteDomain("bigw.com.au")).toBe("bigw.com.au");
    for (const none of ["gmail.com", "yahoo.co.uk", "localhost", "127.0.0.1:80", "a.com/path", "user@a.com", ""]) {
      expect(siteDomain(none), none).toBeNull();
    }
  });

  it("prefers home screen icons, then the largest, and skips SVG", () => {
    const html = `
      <link rel="icon" href="/16.png" sizes="16x16"><link rel="shortcut icon" href="/192.png" sizes="192x192">
      <link rel="icon" type="image/svg+xml" href="/logo"><link rel="stylesheet" href="/a.css">
      <LINK href='https://cdn.example/t.png?a=1&amp;b=2' rel='apple-touch-icon'>`;
    expect(iconLinks(html, new URL("https://example.com/"))).toEqual([
      "https://cdn.example/t.png?a=1&b=2",
      "https://example.com/192.png",
      "https://example.com/16.png",
    ]);
  });

  it("serves the icon a site declares, following redirects, and caches it for later subdomains", async () => {
    const { fetchFn, get } = site({
      "https://example.com/": () => new Response(null, { status: 301, headers: { location: "https://www.example.com/" } }),
      "https://www.example.com/": () => new Response('<link rel="apple-touch-icon" href="touch.png">'),
      "https://www.example.com/touch.png": () => new Response(PNG, { headers: { "content-type": "text/plain" } }),
    });
    const response = await get("email.example.com");
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("image/png");
    expect(new Uint8Array(await response.arrayBuffer())).toEqual(PNG);
    const calls = fetchFn.mock.calls.length;
    expect((await get("example.com")).status).toBe(200);
    expect(fetchFn).toHaveBeenCalledTimes(calls);
  });

  it("falls back to favicon.ico", async () => {
    const { get } = site({ "https://example.org/favicon.ico": () => new Response(ICO) });
    expect((await get("example.org")).headers.get("content-type")).toBe("image/x-icon");
  });

  it("remembers that a site has no usable icon", async () => {
    const { fetchFn, get } = site({ "https://example.net/favicon.ico": () => new Response("<html>") });
    expect((await get("example.net")).status).toBe(404);
    const calls = fetchFn.mock.calls.length;
    expect((await get("example.net")).status).toBe(404);
    expect(fetchFn).toHaveBeenCalledTimes(calls);
  });

  it("never fetches internal addresses a page or redirect points at", async () => {
    const { fetchFn, get } = site({
      "https://evil.example/": () => new Response('<link rel="icon" href="http://169.254.169.254/x.png">'),
      "https://evil.example/favicon.ico": () => new Response(null, { status: 302, headers: { location: "http://localhost/" } }),
    });
    expect((await get("evil.example")).status).toBe(404);
    expect(fetchFn.mock.calls.every(([url]) => url.toString().startsWith("https://evil.example/"))).toBe(true);
  });

  it("doesn't accept a signature made for the image proxy, or the reverse", async () => {
    const { deps } = site({});
    expect((await handleSiteIcon(await signedRequest("example.com", "v1"), env, undefined, deps)).status).toBe(403);
    const image = await signedRequest("https://example.com/a.png", "v1|icon", "/img");
    expect((await handleImageProxy(image, env, undefined, deps)).status).toBe(403);
  });
});
