import type { Env } from "./types.js";

export type UrlValidationResult =
  | { ok: true; url: URL }
  | { ok: false; error: string };

/**
 * Checks whether a hostname is an IPv4 literal (standard dotted decimal, shorthand
 * like `127.1`, octal `0177.0.0.1`, hex `0x7f000001`, or integer `2130706433`).
 * Also rejects any hostname whose final TLD label is purely numeric.
 */
function isIpOrNumericHostname(hostname: string): boolean {
  const lower = hostname.toLowerCase().replace(/\.+$/, "");
  if (!lower) return true;

  // IPv6 literals appear wrapped in brackets (`[::1]`) or contain colons
  if (lower.startsWith("[") || lower.endsWith("]") || lower.includes(":")) {
    return true;
  }

  const labels = lower.split(".");
  if (labels.some((l) => l.length === 0)) {
    return true;
  }

  // Every label is numeric (decimal, hex, or octal) -> IPv4 literal or numeric shorthand
  const isNumericLabel = (label: string): boolean =>
    /^(0x[0-9a-f]+|0[0-7]*|[0-9]+)$/i.test(label);

  if (labels.every(isNumericLabel)) {
    return true;
  }

  // Per RFC 1123 / ICANN rules, valid public DNS TLDs are never purely numeric
  const tld = labels[labels.length - 1]!;
  if (/^[0-9]+$/.test(tld)) {
    return true;
  }

  return false;
}

/**
 * Rejects localhost, single-label, and reserved internal hostnames.
 */
function isLocalOrInternalHostname(hostname: string): boolean {
  const lower = hostname.toLowerCase().replace(/\.+$/, "");
  if (!lower.includes(".")) {
    return true;
  }
  if (
    lower === "localhost" ||
    lower.endsWith(".localhost") ||
    lower.endsWith(".local") ||
    lower.endsWith(".localdomain") ||
    lower.endsWith(".internal") ||
    lower.endsWith(".arpa")
  ) {
    return true;
  }
  return false;
}

/**
 * Collects the set of hostnames belonging to this Worker (from the incoming request
 * plus any `WORKER_HOSTNAMES` env var) for SSRF loop prevention.
 */
export function getWorkerHostnames(request: Request, env: Env): Set<string> {
  const hosts = new Set<string>();
  try {
    const reqUrl = new URL(request.url);
    hosts.add(reqUrl.hostname.toLowerCase().replace(/\.+$/, ""));
  } catch {
    // ignore
  }
  if (env.WORKER_HOSTNAMES) {
    for (const raw of env.WORKER_HOSTNAMES.split(",")) {
      const cleaned = raw.trim().toLowerCase().replace(/\.+$/, "");
      if (cleaned) hosts.add(cleaned);
    }
  }
  return hosts;
}

/**
 * Validates an outbound proxy target URL against SSRF, protocol smuggling,
 * non-standard ports, IP literals (IPv4/IPv6), internal hostnames, and Worker self-loops.
 */
export function validateProxyTargetUrl(
  rawUrl: string,
  workerHostnames: ReadonlySet<string>,
): UrlValidationResult {
  if (!rawUrl || rawUrl.length > 4096) {
    return { ok: false, error: "Target URL missing or too long" };
  }

  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return { ok: false, error: "Malformed target URL" };
  }

  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return { ok: false, error: "Only http: and https: protocols are allowed" };
  }

  if (parsed.username !== "" || parsed.password !== "") {
    return { ok: false, error: "URLs with embedded credentials are not allowed" };
  }

  // Strictly allow only ports 80 and 443 (note: URL normalizes default ports to "")
  if (parsed.port !== "" && parsed.port !== "80" && parsed.port !== "443") {
    return { ok: false, error: "Only ports 80 and 443 are allowed" };
  }

  const normalizedHost = parsed.hostname.toLowerCase().replace(/\.+$/, "");
  if (!normalizedHost) {
    return { ok: false, error: "Missing hostname" };
  }

  if (isIpOrNumericHostname(normalizedHost)) {
    return { ok: false, error: "IP literal hostnames are not allowed" };
  }

  if (isLocalOrInternalHostname(normalizedHost)) {
    return { ok: false, error: "Local or internal hostnames are not allowed" };
  }

  if (workerHostnames.has(normalizedHost)) {
    return { ok: false, error: "Requests to Worker hostname are blocked (loop prevention)" };
  }

  return { ok: true, url: parsed };
}

export function isDeviceDenied(deviceId: string, env: Env): boolean {
  if (!env.FASTERMAIL_DENIED_DEVICE_IDS) return false;
  const denied = env.FASTERMAIL_DENIED_DEVICE_IDS.split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  return denied.includes(deviceId);
}

/**
 * Lightweight per-isolate sliding-window rate limiter with bounded memory.
 */
export class SlidingWindowRateLimiter {
  private readonly buckets = new Map<string, number[]>();
  private readonly maxKeys: number;

  constructor(maxKeys = 10_000) {
    this.maxKeys = maxKeys;
  }

  check(
    key: string,
    limit: number,
    windowMs: number,
    now = Date.now(),
  ): { allowed: boolean; retryAfterSeconds: number; remaining: number } {
    const cutoff = now - windowMs;
    const existing = this.buckets.get(key);
    const active = existing ? existing.filter((ts) => ts > cutoff) : [];

    if (active.length >= limit) {
      const oldest = active[0] ?? now;
      const retryAfterMs = Math.max(1000, oldest + windowMs - now);
      this.buckets.set(key, active);
      return {
        allowed: false,
        retryAfterSeconds: Math.ceil(retryAfterMs / 1000),
        remaining: 0,
      };
    }

    active.push(now);
    this.buckets.set(key, active);

    // Prevent unbounded growth under cardinality spikes
    if (this.buckets.size > this.maxKeys) {
      const firstKey = this.buckets.keys().next().value;
      if (firstKey !== undefined) {
        this.buckets.delete(firstKey);
      }
    }

    return {
      allowed: true,
      retryAfterSeconds: 0,
      remaining: Math.max(0, limit - active.length),
    };
  }

  reset(): void {
    this.buckets.clear();
  }
}

export function parsePositiveInt(
  raw: string | undefined,
  fallback: number,
): number {
  if (!raw) return fallback;
  const parsed = Number.parseInt(raw, 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
}
