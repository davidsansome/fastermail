import {
  base64UrlDecode,
  deriveDeviceKey,
  utf8Decode,
  verifyProxySignature,
} from "./crypto.js";
import { jsonResponse, readBoundedBytes } from "./http.js";
import {
  getWorkerHostnames,
  isDeviceDenied,
  parsePositiveInt,
  SlidingWindowRateLimiter,
  validateProxyTargetUrl,
} from "./ssrf.js";
import {
  MAX_EXP_AHEAD_SECONDS,
  MAX_REDIRECT_HOPS,
  type Env,
} from "./types.js";

// Only 307/308 preserve POST method & body per RFC 9110 / RFC 8058.
// Never blindly re-POST on 301/302/303 (303 requires GET and could POST to unintended endpoints).
const POST_PRESERVING_REDIRECTS = new Set([307, 308]);
const BASE64URL_PARAM_REGEX = /^[A-Za-z0-9_-]+$/;
const DEFAULT_UNSUB_RATE_LIMIT_PER_MIN = 20;
const RATE_WINDOW_MS = 60_000;
const MAX_UNSUB_JSON_BYTES = 16 * 1024;
const ONE_CLICK_BODY = "List-Unsubscribe=One-Click";

export interface UnsubProxyDeps {
  fetchFn?: typeof fetch;
  rateLimiter?: SlidingWindowRateLimiter;
  nowMs?: () => number;
}

export const defaultUnsubRateLimiter = new SlidingWindowRateLimiter();

async function extractParams(
  request: Request,
): Promise<
  | { ok: true; params: { did: string; u: string; exp: string; sig: string } }
  | { ok: false; status: number; error: string }
> {
  const url = new URL(request.url);
  const qDid = url.searchParams.get("did")?.trim();
  const qU = url.searchParams.get("u")?.trim();
  const qExp = url.searchParams.get("exp")?.trim();
  const qSig = url.searchParams.get("sig")?.trim();

  if (qDid && qU && qExp && qSig) {
    return { ok: true, params: { did: qDid, u: qU, exp: qExp, sig: qSig } };
  }

  const contentType = request.headers.get("content-type")?.toLowerCase() ?? "";
  if (contentType.includes("application/json")) {
    const raw = await readBoundedBytes(request, MAX_UNSUB_JSON_BYTES);
    if (raw === null) {
      return { ok: false, status: 413, error: "Request body too large" };
    }
    try {
      const body = JSON.parse(utf8Decode(raw)) as Record<string, unknown>;
      const did = typeof body.did === "string" ? body.did.trim() : "";
      const u = typeof body.u === "string" ? body.u.trim() : "";
      const exp =
        typeof body.exp === "number"
          ? String(body.exp)
          : typeof body.exp === "string"
            ? body.exp.trim()
            : "";
      const sig = typeof body.sig === "string" ? body.sig.trim() : "";
      if (did && u && exp && sig) {
        return { ok: true, params: { did, u, exp, sig } };
      }
    } catch {
      return { ok: false, status: 400, error: "Invalid JSON body" };
    }
  }

  return {
    ok: false,
    status: 400,
    error: "Missing required parameters: did, u, exp, sig",
  };
}

/**
 * Authenticated RFC 8058 One-Click Unsubscribe Proxy (`POST /unsub`).
 * Uses per-device HMAC over `v1|unsub|u|exp`, enforces denylist, rate limits,
 * and full SSRF/redirect/port/IP-literal/Worker-loop guards, and sends ONLY
 * fixed body `List-Unsubscribe=One-Click` (`application/x-www-form-urlencoded`)
 * with zero cookies or client headers.
 */
export async function handleUnsubProxy(
  request: Request,
  env: Env,
  deps?: UnsubProxyDeps,
): Promise<Response> {
  if (request.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405, { allow: "POST" });
  }

  const extracted = await extractParams(request);
  if (!extracted.ok) {
    return jsonResponse({ error: extracted.error }, extracted.status);
  }

  const { did, u, exp: expRaw, sig } = extracted.params;
  if (!BASE64URL_PARAM_REGEX.test(u)) {
    return jsonResponse({ error: "Invalid base64url target URL" }, 400);
  }

  const nowMs = deps?.nowMs ? deps.nowMs() : Date.now();
  const nowSeconds = Math.floor(nowMs / 1000);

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

  const signingMessage = `v1|unsub|${u}|${expRaw}`;
  const sigValid = await verifyProxySignature(deviceKey, signingMessage, sig);
  if (!sigValid) {
    return jsonResponse({ error: "Invalid HMAC signature" }, 403);
  }

  const rateLimiter = deps?.rateLimiter ?? defaultUnsubRateLimiter;
  const limitPerMin = parsePositiveInt(
    env.UNSUB_RATE_LIMIT_PER_MIN,
    DEFAULT_UNSUB_RATE_LIMIT_PER_MIN,
  );
  const rate = rateLimiter.check(`unsub:${did}`, limitPerMin, RATE_WINDOW_MS, nowMs);
  if (!rate.allowed) {
    return jsonResponse(
      { error: "Rate limit exceeded", retryAfterSeconds: rate.retryAfterSeconds },
      429,
      { "retry-after": String(rate.retryAfterSeconds) },
    );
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

  const fetchFn = deps?.fetchFn ?? fetch;
  let currentUrl = initialValidation.url;

  for (let hop = 0; hop <= MAX_REDIRECT_HOPS; hop++) {
    let upstream: Response;
    try {
      upstream = await fetchFn(currentUrl.toString(), {
        method: "POST",
        redirect: "manual",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          "user-agent": "FastermailUnsubscribe/1.0",
        },
        body: ONE_CLICK_BODY,
      });
    } catch {
      return jsonResponse({ error: "Upstream unsubscribe request failed" }, 502);
    }

    if (upstream.body) {
      await upstream.body.cancel().catch(() => {});
    }

    if (POST_PRESERVING_REDIRECTS.has(upstream.status)) {
      if (hop === MAX_REDIRECT_HOPS) {
        return jsonResponse(
          { error: "Too many upstream redirects (max 3 hops)" },
          502,
        );
      }

      const location = upstream.headers.get("location");
      if (!location) {
        return jsonResponse(
          { error: "Upstream redirect missing Location header" },
          502,
        );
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

    const ok = upstream.status >= 200 && upstream.status < 300;
    return jsonResponse(
      { ok, upstreamStatus: upstream.status },
      ok ? 200 : 502,
    );
  }

  return jsonResponse({ error: "Upstream unsubscribe failed" }, 502);
}
