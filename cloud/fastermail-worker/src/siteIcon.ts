import { jsonResponse, readBoundedBytes } from "./http.js";
import {
  DEFAULT_IMG_RATE_LIMIT_PER_MIN,
  defaultImageRateLimiter,
  fetchFollowingRedirects,
  getDefaultEdgeCache,
  type ImageProxyDeps,
  RATE_WINDOW_MS,
  sniffRasterMimeType,
  verifySignedProxyRequest,
} from "./imageProxy.js";
import { getWorkerHostnames, parsePositiveInt, validateProxyTargetUrl } from "./ssrf.js";
import type { Env } from "./types.js";

const MAX_PAGE_BYTES = 512 * 1024;
const MAX_ICON_BYTES = 1024 * 1024;
const MAX_ICONS_TRIED = 5;
const FETCH_TIMEOUT_MS = 5_000;
const FOUND_MAX_AGE = 7 * 24 * 60 * 60;
const MISSING_MAX_AGE = 24 * 60 * 60;

/** Second-level labels that belong to a registry, as in `example.co.uk`. */
const REGISTRY_LABELS = new Set([
  "ac", "co", "com", "edu", "go", "gob", "gouv", "gov", "id", "ltd", "me", "mil", "ne", "net", "nhs", "or", "org", "plc", "sch",
]);

/** Where people have personal addresses, so the provider's icon would say nothing about the sender. */
const PERSONAL_MAIL_DOMAINS = new Set([
  "163.com", "aol.com", "bigpond.com", "btinternet.com", "comcast.net", "fastmail.com", "fastmail.fm", "gmail.com",
  "gmx.com", "gmx.de", "gmx.net", "googlemail.com", "hey.com", "hotmail.com", "icloud.com", "iinet.net.au", "live.com",
  "mac.com", "mail.com", "mail.ru", "me.com", "msn.com", "optusnet.com.au", "outlook.com", "pm.me", "proton.me",
  "protonmail.com", "qq.com", "rocketmail.com", "tutanota.com", "web.de", "yahoo.com", "yandex.com", "yandex.ru", "ymail.com",
]);
/** Providers with a domain per country, such as `yahoo.co.uk`. */
const PERSONAL_MAIL_NAMES = new Set(["hotmail", "live", "outlook", "yahoo"]);

/**
 * The domain whose website stands for a sender, or null if there isn't one.
 *
 * Mail often comes from a subdomain such as `email.example.com`, which has no website or belongs to
 * a mailing service, so this is the part of the domain that was registered.
 */
export function siteDomain(rawDomain: string): string | null {
  const domain = rawDomain.trim().toLowerCase().replace(/\.+$/, "");
  if (domain.length > 253 || !/^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$/.test(domain)) return null;
  const labels = domain.split(".");
  const hasRegistryLabel =
    labels.length > 2 && labels.at(-1)!.length === 2 && REGISTRY_LABELS.has(labels.at(-2)!);
  const site = labels.slice(hasRegistryLabel ? -3 : -2);
  const name = site.join(".");
  if (PERSONAL_MAIL_DOMAINS.has(name) || PERSONAL_MAIL_NAMES.has(site[0]!)) return null;
  return name;
}

function attribute(tag: string, name: string): string | null {
  const match = tag.match(new RegExp(`\\s${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))`, "i"));
  const value = match?.[1] ?? match?.[2] ?? match?.[3];
  return value === undefined ? null : value.replace(/&amp;/g, "&").trim();
}

function resolveUrl(href: string, base: URL): URL | null {
  try {
    return new URL(href, base);
  } catch {
    return null;
  }
}

/** Icon URLs a page declares, best first: icons for a phone's home screen, then the largest. */
export function iconLinks(html: string, pageUrl: URL): string[] {
  let base = pageUrl;
  const baseTag = html.match(/<base\s[^>]*>/i)?.[0];
  const baseHref = baseTag ? attribute(baseTag, "href") : null;
  if (baseHref) base = resolveUrl(baseHref, pageUrl) ?? pageUrl;

  const icons: { url: string; score: number }[] = [];
  for (const [tag] of html.matchAll(/<link\s[^>]*>/gi)) {
    const rel = (attribute(tag, "rel") ?? "").toLowerCase().split(/\s+/);
    const isTouchIcon = rel.some((r) => r.startsWith("apple-touch-icon"));
    const href = attribute(tag, "href");
    const url = href ? resolveUrl(href, base) : null;
    if ((!isTouchIcon && !rel.includes("icon")) || !url) continue;
    if (url.pathname.toLowerCase().endsWith(".svg") || attribute(tag, "type") === "image/svg+xml") continue;
    const size = Number.parseInt(attribute(tag, "sizes") ?? "", 10) || 0;
    icons.push({ url: url.toString(), score: size + (isTouchIcon ? 10_000 : 0) });
  }
  return icons.sort((a, b) => b.score - a.score).map((icon) => icon.url);
}

function iconMimeType(bytes: Uint8Array): string | null {
  const isIco = bytes[0] === 0 && bytes[1] === 0 && bytes[2] === 1 && bytes[3] === 0;
  return isIco ? "image/x-icon" : sniffRasterMimeType(bytes);
}

/** Reads the start of a page, where its `<head>` is. */
async function readPageStart(response: Response): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const decoder = new TextDecoder();
  let html = "";
  for (let total = 0; total < MAX_PAGE_BYTES; ) {
    const { done, value } = await reader.read();
    if (done) return html;
    total += value.byteLength;
    html += decoder.decode(value, { stream: true });
  }
  await reader.cancel().catch(() => {});
  return html;
}

type Fetcher = (url: string, accept: string) => Promise<{ response: Response; url: URL } | null>;

async function findIcon(domain: string, get: Fetcher): Promise<{ bytes: Uint8Array; mimeType: string } | null> {
  let page: { response: Response; url: URL } | null = null;
  for (const host of [domain, `www.${domain}`]) {
    page = await get(`https://${host}/`, "text/html");
    if (page) break;
  }
  const site = page?.url ?? new URL(`https://${domain}/`);
  const declared = page ? iconLinks(await readPageStart(page.response).catch(() => ""), page.url) : [];
  const usual = ["/apple-touch-icon.png", "/favicon.ico"].map((path) => new URL(path, site).toString());
  const candidates = [...new Set([...declared.slice(0, MAX_ICONS_TRIED - usual.length), ...usual])];

  for (const candidate of candidates) {
    const found = await get(candidate, "image/png,image/webp,image/jpeg,image/x-icon;q=0.8");
    const bytes = found && (await readBoundedBytes(found.response, MAX_ICON_BYTES).catch(() => null));
    const mimeType = bytes && iconMimeType(bytes);
    if (bytes && mimeType) return { bytes, mimeType };
  }
  return null;
}

/** `GET /icon`: the icon of the website at an email sender's domain, or 404. */
export async function handleSiteIcon(
  request: Request,
  env: Env,
  ctx?: ExecutionContext,
  deps?: ImageProxyDeps,
): Promise<Response> {
  if (request.method !== "GET") {
    return jsonResponse({ error: "Method not allowed" }, 405, { allow: "GET" });
  }
  const nowMs = deps?.nowMs ? deps.nowMs() : Date.now();
  const signed = await verifySignedProxyRequest(request, env, "v1|icon", nowMs);
  if (!signed.ok) return signed.response;

  const workerHostnames = getWorkerHostnames(request, env);
  const domain = siteDomain(signed.target);
  if (!domain || !validateProxyTargetUrl(`https://${domain}/`, workerHostnames).ok) {
    return jsonResponse({ error: "No website for this domain" }, 404);
  }

  const cache = getDefaultEdgeCache(deps?.cache);
  const cacheKey = new Request(`https://cache.fastermail-worker.internal/icon?domain=${domain}`);
  const cached = await cache?.match(cacheKey);
  if (cached) return cached;

  const rate = (deps?.rateLimiter ?? defaultImageRateLimiter).check(
    `img:${signed.did}`,
    parsePositiveInt(env.IMG_RATE_LIMIT_PER_MIN, DEFAULT_IMG_RATE_LIMIT_PER_MIN),
    RATE_WINDOW_MS,
    nowMs,
  );
  if (!rate.allowed) {
    return jsonResponse({ error: "Rate limit exceeded" }, 429, { "retry-after": String(rate.retryAfterSeconds) });
  }

  const icon = await findIcon(domain, async (url, accept) => {
    const target = validateProxyTargetUrl(url, workerHostnames);
    if (!target.ok) return null;
    const fetched = await fetchFollowingRedirects(target.url, {
      accept,
      fetchFn: deps?.fetchFn ?? fetch,
      workerHostnames,
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });
    if (!fetched.ok) return null;
    if (fetched.upstream.status !== 200) {
      await fetched.upstream.body?.cancel().catch(() => {});
      return null;
    }
    return { response: fetched.upstream, url: fetched.url };
  });

  const response = icon
    ? new Response(icon.bytes, {
        headers: {
          "content-type": icon.mimeType,
          "x-content-type-options": "nosniff",
          "content-security-policy": "default-src 'none'; sandbox",
          "content-disposition": 'inline; filename="icon"',
          "cache-control": `public, max-age=${FOUND_MAX_AGE}`,
        },
      })
    : jsonResponse({ error: "No icon found" }, 404, { "cache-control": `public, max-age=${MISSING_MAX_AGE}` });
  const stored = cache?.put(cacheKey, response.clone()).catch(() => {});
  if (stored) ctx?.waitUntil(stored);
  return response;
}
