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

export const ALLOWED_RASTER_MIME_TYPES = new Set<string>([
  "image/png",
  "image/jpeg",
  "image/gif",
  "image/webp",
  "image/avif",
]);

const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
const BASE64URL_PARAM_REGEX = /^[A-Za-z0-9_-]+$/;
const DEFAULT_IMG_RATE_LIMIT_PER_MIN = 120;
const RATE_WINDOW_MS = 60_000;

export class PayloadTooLargeError extends Error {
  constructor(maxBytes: number) {
    super(`Upstream image exceeded hard ${maxBytes}-byte streaming limit`);
    this.name = "PayloadTooLargeError";
  }
}

/**
 * Normalizes a Content-Type header (stripping parameters, lowercasing) and
 * validates it against the strict raster allowlist.
 * Explicitly rejects `image/svg+xml` and all non-raster types.
 */
export function parseAllowedRasterContentType(
  rawHeader: string | null,
): string | null {
  if (!rawHeader) return null;
  const mediaType = rawHeader.split(";")[0]?.trim().toLowerCase() ?? "";
  if (ALLOWED_RASTER_MIME_TYPES.has(mediaType)) {
    return mediaType;
  }
  return null;
}

/**
 * Verifies leading magic bytes match one of the 5 allowed raster image formats
 * (PNG, JPEG, GIF, WebP, AVIF) so an attacker cannot spoof `Content-Type: image/png`
 * while serving HTML or SVG bytes.
 */
export function matchesRasterMagicBytes(
  headerBytes: Uint8Array,
  declaredMime: string,
): boolean {
  if (headerBytes.length < 3) return false;

  switch (declaredMime) {
    case "image/png":
      return (
        headerBytes.length >= 8 &&
        headerBytes[0] === 0x89 &&
        headerBytes[1] === 0x50 &&
        headerBytes[2] === 0x4e &&
        headerBytes[3] === 0x47 &&
        headerBytes[4] === 0x0d &&
        headerBytes[5] === 0x0a &&
        headerBytes[6] === 0x1a &&
        headerBytes[7] === 0x0a
      );
    case "image/jpeg":
      return (
        headerBytes[0] === 0xff &&
        headerBytes[1] === 0xd8 &&
        headerBytes[2] === 0xff
      );
    case "image/gif":
      return (
        headerBytes.length >= 6 &&
        headerBytes[0] === 0x47 && // G
        headerBytes[1] === 0x49 && // I
        headerBytes[2] === 0x46 && // F
        headerBytes[3] === 0x38 && // 8
        (headerBytes[4] === 0x37 || headerBytes[4] === 0x39) && // 7 or 9
        headerBytes[5] === 0x61 // a
      );
    case "image/webp":
      return (
        headerBytes.length >= 12 &&
        headerBytes[0] === 0x52 && // R
        headerBytes[1] === 0x49 && // I
        headerBytes[2] === 0x46 && // F
        headerBytes[3] === 0x46 && // F
        headerBytes[8] === 0x57 && // W
        headerBytes[9] === 0x45 && // E
        headerBytes[10] === 0x42 && // B
        headerBytes[11] === 0x50 // P
      );
    case "image/avif":
      // ISO BMFF box: bytes 4..7 == "ftyp", followed by avif/avis/mif1/miaf brand
      return (
        headerBytes.length >= 12 &&
        headerBytes[4] === 0x66 && // f
        headerBytes[5] === 0x74 && // t
        headerBytes[6] === 0x79 && // y
        headerBytes[7] === 0x70 // p
      );
    default:
      return false;
  }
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

function getDefaultEdgeCache(override?: Cache | null): Cache | undefined {
  if (override === null) return undefined;
  if (override !== undefined) return override;
  if (typeof caches !== "undefined" && "default" in caches) {
    return (caches as unknown as { default: Cache }).default;
  }
  return undefined;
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
  const nowSeconds = Math.floor(nowMs / 1000);
  const url = new URL(request.url);

  const did = url.searchParams.get("did")?.trim() ?? "";
  const u = url.searchParams.get("u")?.trim() ?? "";
  const expRaw = url.searchParams.get("exp")?.trim() ?? "";
  const sig = url.searchParams.get("sig")?.trim() ?? "";

  if (!did || !u || !expRaw || !sig) {
    return jsonResponse(
      { error: "Missing required query parameters: did, u, exp, sig" },
      400,
    );
  }

  // Strictly validate base64url charset BEFORE HMAC to prevent any delimiter (`|`) injection
  // across signing domains (`v1|u|exp` vs `v1|unsub|u|exp`).
  if (!BASE64URL_PARAM_REGEX.test(u)) {
    return jsonResponse({ error: "Invalid base64url target URL" }, 400);
  }

  if (isDeviceDenied(did, env)) {
    return jsonResponse({ error: "Device is revoked" }, 403);
  }

  if (!/^\d+$/.test(expRaw)) {
    return jsonResponse({ error: "Invalid exp parameter" }, 400);
  }
  const exp = Number.parseInt(expRaw, 10);
  if (!Number.isSafeInteger(exp)) {
    return jsonResponse({ error: "Invalid exp parameter" }, 400);
  }
  if (exp < nowSeconds) {
    return jsonResponse({ error: "Signature expired" }, 403);
  }
  if (exp > nowSeconds + MAX_EXP_AHEAD_SECONDS) {
    return jsonResponse({ error: "Expiry exceeds maximum 14-day window" }, 400);
  }

  let deviceKey: Uint8Array;
  try {
    deviceKey = await deriveDeviceKey(env.FASTERMAIL_MASTER_SECRET, did);
  } catch {
    return jsonResponse({ error: "Worker proxy secret not configured" }, 500);
  }

  const signingMessage = `v1|${u}|${expRaw}`;
  const sigValid = await verifyProxySignature(deviceKey, signingMessage, sig);
  if (!sigValid) {
    return jsonResponse({ error: "Invalid HMAC signature" }, 403);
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

  let decodedTargetUrl: string;
  try {
    decodedTargetUrl = utf8Decode(base64UrlDecode(u));
  } catch {
    return jsonResponse({ error: "Invalid base64url target URL" }, 400);
  }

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

  const fetchFn = deps?.fetchFn ?? fetch;
  let currentUrl = initialValidation.url;
  let upstream: Response | null = null;

  for (let hop = 0; hop <= MAX_REDIRECT_HOPS; hop++) {
    let res: Response;
    try {
      res = await fetchFn(currentUrl.toString(), {
        method: "GET",
        redirect: "manual",
        headers: {
          accept: "image/avif,image/webp,image/png,image/jpeg,image/gif;q=0.9",
          "user-agent": "FastermailImageProxy/1.0",
        },
      });
    } catch {
      return jsonResponse({ error: "Failed to fetch upstream image" }, 502);
    }

    if (REDIRECT_STATUSES.has(res.status)) {
      if (res.body) {
        await res.body.cancel().catch(() => {});
      }

      if (hop === MAX_REDIRECT_HOPS) {
        return jsonResponse({ error: "Too many upstream redirects (max 3 hops)" }, 502);
      }

      const location = res.headers.get("location");
      if (!location) {
        return jsonResponse({ error: "Upstream redirect missing Location header" }, 502);
      }

      let resolvedNext: string;
      try {
        resolvedNext = new URL(location, currentUrl).toString();
      } catch {
        return jsonResponse({ error: "Malformed upstream redirect URL" }, 400);
      }

      const hopValidation = validateProxyTargetUrl(resolvedNext, workerHostnames);
      if (!hopValidation.ok) {
        return jsonResponse(
          { error: `Blocked redirect target: ${hopValidation.error}` },
          400,
        );
      }

      currentUrl = hopValidation.url;
      continue;
    }

    upstream = res;
    break;
  }

  if (!upstream) {
    return jsonResponse({ error: "Upstream fetch failed" }, 502);
  }

  if (upstream.status !== 200) {
    if (upstream.body) {
      await upstream.body.cancel().catch(() => {});
    }
    return jsonResponse({ error: `Upstream returned HTTP ${upstream.status}` }, 502);
  }

  const validatedMime = parseAllowedRasterContentType(
    upstream.headers.get("content-type"),
  );
  if (!validatedMime) {
    if (upstream.body) {
      await upstream.body.cancel().catch(() => {});
    }
    return jsonResponse(
      {
        error:
          "Unsupported media type: only raster images (png, jpeg, gif, webp, avif) are allowed",
      },
      415,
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

  const responseHeaders = new Headers({
    "content-type": validatedMime,
    "x-content-type-options": "nosniff",
    "content-security-policy": "default-src 'none'; sandbox",
    "content-disposition": 'inline; filename="img"',
    "cache-control": "public, max-age=604800",
  });

  if (request.method === "HEAD") {
    if (upstream.body) {
      await upstream.body.cancel().catch(() => {});
    }
    return new Response(null, { status: 200, headers: responseHeaders });
  }

  if (!upstream.body) {
    return jsonResponse({ error: "Upstream returned empty image body" }, 502);
  }

  // Peek leading magic bytes before returning 200 to reject spoofed Content-Type payloads (e.g. SVG/HTML)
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

  if (!matchesRasterMagicBytes(peeked.headerBytes, validatedMime)) {
    await peeked.stream.cancel().catch(() => {});
    return jsonResponse(
      { error: "Upstream body magic bytes do not match allowed raster format" },
      415,
    );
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
