import {
  base64UrlDecode,
  deriveDeviceKey,
  utf8Decode,
  verifyProxySignature,
} from "./crypto.js";
import { jsonResponse } from "./http.js";
import {
  getWorkerHostnames,
  isDeviceDenied,
  parsePositiveInt,
  SlidingWindowRateLimiter,
  validateProxyTargetUrl,
} from "./ssrf.js";
import {
  MAX_EXP_AHEAD_SECONDS,
  MAX_IMAGE_BYTES,
  MAX_REDIRECT_HOPS,
  type Env,
} from "./types.js";

const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
const BASE64URL_PARAM_REGEX = /^[A-Za-z0-9_-]+$/;
// Counts only cache misses. One newsletter can hold 100 images, so this allows opening several a minute.
export const DEFAULT_IMG_RATE_LIMIT_PER_MIN = 1000;
export const RATE_WINDOW_MS = 60_000;

export class PayloadTooLargeError extends Error {
  constructor(maxBytes: number) {
    super(`Upstream image exceeded hard ${maxBytes}-byte streaming limit`);
    this.name = "PayloadTooLargeError";
  }
}

const AVIF_BRANDS = new Set(["avif", "avis", "mif1", "miaf"]);

/**
 * Identifies an allowed raster image format from its leading bytes, or returns null.
 *
 * The upstream `Content-Type` is deliberately ignored: many image hosts mislabel images (`image/jpg`,
 * `application/octet-stream`, or `image/png` for a JPEG). Serving the sniffed type stays safe because
 * HTML and SVG never match, and we send `nosniff`.
 */
export function sniffRasterMimeType(bytes: Uint8Array): string | null {
  const ascii = (start: number, end: number): string =>
    String.fromCharCode(...bytes.subarray(start, end));

  if (ascii(0, 8) === "\x89PNG\r\n\x1a\n") return "image/png";
  if (ascii(0, 3) === "\xff\xd8\xff") return "image/jpeg";
  if (/^GIF8[79]a$/.test(ascii(0, 6))) return "image/gif";
  if (ascii(0, 4) === "RIFF" && ascii(8, 12) === "WEBP") return "image/webp";
  if (ascii(4, 8) === "ftyp" && AVIF_BRANDS.has(ascii(8, 12))) return "image/avif";
  return null;
}

/**
 * Peeks up to `minBytes` from the upstream ReadableStream without buffering the
 * rest of the body, returning the peeked header bytes plus a reconstituted stream
 * that replays the peeked chunks seamlessly before continuing to stream upstream.
 */
async function peekAndReconstructStream(
  source: ReadableStream<Uint8Array>,
  minBytes: number,
  maxBytes: number,
): Promise<
  | { ok: true; headerBytes: Uint8Array; stream: ReadableStream<Uint8Array> }
  | { ok: false; tooLarge: boolean }
> {
  const reader = source.getReader();
  const buffered: Uint8Array[] = [];
  let total = 0;

  try {
    while (total < minBytes) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value && value.byteLength > 0) {
        total += value.byteLength;
        if (total > maxBytes) {
          await reader.cancel();
          return { ok: false, tooLarge: true };
        }
        buffered.push(value);
      }
    }
  } catch {
    reader.releaseLock();
    return { ok: false, tooLarge: false };
  }

  const headerBytes = new Uint8Array(Math.min(total, Math.max(minBytes, 16)));
  let offset = 0;
  for (const chunk of buffered) {
    const remaining = headerBytes.length - offset;
    if (remaining <= 0) break;
    const take = Math.min(remaining, chunk.byteLength);
    headerBytes.set(chunk.subarray(0, take), offset);
    offset += take;
  }

  let idx = 0;
  const reconstructed = new ReadableStream<Uint8Array>({
    async pull(controller) {
      if (idx < buffered.length) {
        controller.enqueue(buffered[idx++]!);
        return;
      }
      const { done, value } = await reader.read();
      if (done) {
        controller.close();
        return;
      }
      if (value) {
        controller.enqueue(value);
      }
    },
    async cancel(reason) {
      await reader.cancel(reason);
    },
  });

  return { ok: true, headerBytes: headerBytes.subarray(0, offset), stream: reconstructed };
}

/**
 * Creates a counting TransformStream that enforces a hard byte cap without
 * trusting upstream Content-Length headers and without buffering the full body.
 * Errors and aborts the stream the instant cumulative bytes exceed `maxBytes`.
 */
export function createByteLimitTransformStream(
  maxBytes: number = MAX_IMAGE_BYTES,
): TransformStream<Uint8Array, Uint8Array> {
  let totalBytes = 0;
  return new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      totalBytes += chunk.byteLength;
      if (totalBytes > maxBytes) {
        controller.error(new PayloadTooLargeError(maxBytes));
        return;
      }
      controller.enqueue(chunk);
    },
  });
}

export interface ImageProxyDeps {
  fetchFn?: typeof fetch;
  cache?: Cache | null;
  rateLimiter?: SlidingWindowRateLimiter;
  nowMs?: () => number;
  maxBytes?: number;
}

export const defaultImageRateLimiter = new SlidingWindowRateLimiter();

export function getDefaultEdgeCache(override?: Cache | null): Cache | undefined {
  if (override === null) return undefined;
  if (override !== undefined) return override;
  if (typeof caches !== "undefined" && "default" in caches) {
    return (caches as unknown as { default: Cache }).default;
  }
  return undefined;
}

export type SignedProxyRequest =
  | { ok: true; did: string; target: string }
  | { ok: false; response: Response };

/** Checks a proxy request's signature and expiry, and returns the device and the decoded `u` it asks for. */
export async function verifySignedProxyRequest(
  request: Request,
  env: Env,
  messagePrefix: "v1" | "v1|icon",
  nowMs: number,
): Promise<SignedProxyRequest> {
  const refuse = (body: unknown, status: number): SignedProxyRequest => ({
    ok: false,
    response: jsonResponse(body, status),
  });
  const nowSeconds = Math.floor(nowMs / 1000);
  const url = new URL(request.url);

  const did = url.searchParams.get("did")?.trim() ?? "";
  const u = url.searchParams.get("u")?.trim() ?? "";
  const expRaw = url.searchParams.get("exp")?.trim() ?? "";
  const sig = url.searchParams.get("sig")?.trim() ?? "";

  if (!did || !u || !expRaw || !sig) {
    return refuse({ error: "Missing required query parameters: did, u, exp, sig" }, 400);
  }

  // Strictly validate base64url charset BEFORE HMAC to prevent any delimiter (`|`) injection
  // across signing domains (`v1|u|exp` vs `v1|unsub|u|exp`).
  if (!BASE64URL_PARAM_REGEX.test(u)) {
    return refuse({ error: "Invalid base64url target URL" }, 400);
  }

  if (isDeviceDenied(did, env)) {
    return refuse({ error: "Device is revoked" }, 403);
  }

  if (!/^\d+$/.test(expRaw)) {
    return refuse({ error: "Invalid exp parameter" }, 400);
  }
  const exp = Number.parseInt(expRaw, 10);
  if (!Number.isSafeInteger(exp)) {
    return refuse({ error: "Invalid exp parameter" }, 400);
  }
  if (exp < nowSeconds) {
    return refuse({ error: "Signature expired" }, 403);
  }
  if (exp > nowSeconds + MAX_EXP_AHEAD_SECONDS) {
    return refuse({ error: "Expiry exceeds maximum 14-day window" }, 400);
  }

  let deviceKey: Uint8Array;
  try {
    deviceKey = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, did);
  } catch {
    return refuse({ error: "Worker proxy secret not configured" }, 500);
  }

  const signingMessage = `${messagePrefix}|${u}|${expRaw}`;
  const sigValid = await verifyProxySignature(deviceKey, signingMessage, sig);
  if (!sigValid) {
    return refuse({ error: "Invalid HMAC signature" }, 403);
  }

  try {
    return { ok: true, did, target: utf8Decode(base64UrlDecode(u)) };
  } catch {
    return refuse({ error: "Invalid base64url target URL" }, 400);
  }
}

export type FetchedUpstream =
  | { ok: true; upstream: Response; url: URL }
  | { ok: false; response: Response };

/** Fetches an already validated URL, validating every redirect the same way. */
export async function fetchFollowingRedirects(
  startUrl: URL,
  options: {
    accept: string;
    fetchFn: typeof fetch;
    workerHostnames: ReadonlySet<string>;
    signal?: AbortSignal;
  },
): Promise<FetchedUpstream> {
  const refuse = (body: unknown, status: number): FetchedUpstream => ({
    ok: false,
    response: jsonResponse(body, status),
  });
  // Workers only allow `fetch` to be called on its own, not as a property.
  const { fetchFn } = options;
  let currentUrl = startUrl;


  for (let hop = 0; hop <= MAX_REDIRECT_HOPS; hop++) {
    let res: Response;
    try {
      res = await fetchFn(currentUrl.toString(), {
        method: "GET",
        redirect: "manual",
        signal: options.signal,
        headers: {
          accept: options.accept,
          "user-agent": "Mozilla/5.0 (compatible; FastermailImageProxy/1.0)",
        },
      });
    } catch {
      return refuse({ error: "Failed to fetch upstream image" }, 502);
    }

    if (REDIRECT_STATUSES.has(res.status)) {
      if (res.body) {
        await res.body.cancel().catch(() => {});
      }

      if (hop === MAX_REDIRECT_HOPS) {
        return refuse({ error: "Too many upstream redirects (max 3 hops)" }, 502);
      }

      const location = res.headers.get("location");
      if (!location) {
        return refuse({ error: "Upstream redirect missing Location header" }, 502);
      }

      let resolvedNext: string;
      try {
        resolvedNext = new URL(location, currentUrl).toString();
      } catch {
        return refuse({ error: "Malformed upstream redirect URL" }, 400);
      }

      const hopValidation = validateProxyTargetUrl(resolvedNext, options.workerHostnames);
      if (!hopValidation.ok) {
        return refuse({ error: `Blocked redirect target: ${hopValidation.error}` }, 400);
      }

      currentUrl = hopValidation.url;
      continue;
    }

    return { ok: true, upstream: res, url: currentUrl };
  }

  return refuse({ error: "Upstream fetch failed" }, 502);
}

export async function handleImageProxy(
  request: Request,
  env: Env,
  ctx?: ExecutionContext,
  deps?: ImageProxyDeps,
): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return jsonResponse({ error: "Method not allowed" }, 405, { allow: "GET, HEAD" });
  }

  const nowMs = deps?.nowMs ? deps.nowMs() : Date.now();
  const signed = await verifySignedProxyRequest(request, env, "v1", nowMs);
  if (!signed.ok) return signed.response;
  const { did, target: decodedTargetUrl } = signed;

  const workerHostnames = getWorkerHostnames(request, env);
  const initialValidation = validateProxyTargetUrl(decodedTargetUrl, workerHostnames);
  if (!initialValidation.ok) {
    return jsonResponse({ error: initialValidation.error }, 400);
  }

  const cache = getDefaultEdgeCache(deps?.cache);
  const cacheKey = new Request(
    `https://cache.fastermail-worker.internal/img?u=${encodeURIComponent(initialValidation.url.toString())}`,
    { method: "GET" },
  );

  if (cache) {
    const cached = await cache.match(cacheKey);
    if (cached) {
      if (request.method === "HEAD") {
        return new Response(null, {
          status: cached.status,
          headers: cached.headers,
        });
      }
      return cached;
    }
  }

  const rateLimiter = deps?.rateLimiter ?? defaultImageRateLimiter;
  const limitPerMin = parsePositiveInt(
    env.IMG_RATE_LIMIT_PER_MIN,
    DEFAULT_IMG_RATE_LIMIT_PER_MIN,
  );
  const rate = rateLimiter.check(`img:${did}`, limitPerMin, RATE_WINDOW_MS, nowMs);
  if (!rate.allowed) {
    return jsonResponse({ error: "Rate limit exceeded" }, 429, {
      "retry-after": String(rate.retryAfterSeconds),
    });
  }

  const fetched = await fetchFollowingRedirects(initialValidation.url, {
    accept: "image/avif,image/webp,image/png,image/jpeg,image/gif;q=0.9",
    fetchFn: deps?.fetchFn ?? fetch,
    workerHostnames,
  });
  if (!fetched.ok) return fetched.response;
  const upstream = fetched.upstream;

  if (upstream.status !== 200) {
    if (upstream.body) {
      await upstream.body.cancel().catch(() => {});
    }
    // Pass "no such image" through, so the app can tell it apart from a temporary failure.
    const isMissing = upstream.status === 404 || upstream.status === 410;
    return jsonResponse(
      { error: `Upstream returned HTTP ${upstream.status}` },
      isMissing ? 404 : 502,
    );
  }

  const maxBytes = deps?.maxBytes ?? MAX_IMAGE_BYTES;
  const declaredLength = upstream.headers.get("content-length");
  if (declaredLength !== null && /^\d+$/.test(declaredLength.trim())) {
    const parsedLen = Number.parseInt(declaredLength.trim(), 10);
    if (parsedLen > maxBytes) {
      if (upstream.body) {
        await upstream.body.cancel().catch(() => {});
      }
      return jsonResponse({ error: "Upstream image exceeds 10 MB limit" }, 413);
    }
  }

  if (!upstream.body) {
    return jsonResponse({ error: "Upstream returned empty image body" }, 502);
  }

  // Peek leading magic bytes to identify the format and reject anything that is not a raster image
  const peeked = await peekAndReconstructStream(upstream.body, 12, maxBytes);
  if (!peeked.ok) {
    return jsonResponse(
      {
        error: peeked.tooLarge
          ? "Upstream image exceeds 10 MB limit"
          : "Failed to read upstream image stream",
      },
      peeked.tooLarge ? 413 : 502,
    );
  }

  const mimeType = sniffRasterMimeType(peeked.headerBytes);
  if (!mimeType) {
    await peeked.stream.cancel().catch(() => {});
    return jsonResponse(
      {
        error:
          "Unsupported media type: only raster images (png, jpeg, gif, webp, avif) are allowed",
      },
      415,
    );
  }

  const responseHeaders = new Headers({
    "content-type": mimeType,
    "x-content-type-options": "nosniff",
    "content-security-policy": "default-src 'none'; sandbox",
    "content-disposition": 'inline; filename="img"',
    "cache-control": "public, max-age=604800",
  });

  if (request.method === "HEAD") {
    await peeked.stream.cancel().catch(() => {});
    return new Response(null, { status: 200, headers: responseHeaders });
  }

  // Enforce hard 10 MB streaming cap via counting TransformStream (never trusting Content-Length)
  const limitedStream = peeked.stream.pipeThrough(
    createByteLimitTransformStream(maxBytes),
  );

  if (cache) {
    const [clientStream, cacheStream] = limitedStream.tee();
    const cachePutPromise = cache
      .put(
        cacheKey,
        new Response(cacheStream, { status: 200, headers: responseHeaders }),
      )
      .catch(() => {
        // Ignore cache write errors (e.g. if stream aborted on 10 MB limit)
      });

    if (ctx) {
      ctx.waitUntil(cachePutPromise);
    }

    return new Response(clientStream, { status: 200, headers: responseHeaders });
  }

  return new Response(limitedStream, { status: 200, headers: responseHeaders });
}
