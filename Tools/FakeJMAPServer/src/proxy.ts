import { createHmac, timingSafeEqual } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { AccountStore, ServerRegistry } from "./store.ts";
import { base64urlToBuffer, bufferToBase64url } from "./webpush.ts";

const MAX_PROXY_BYTES = 10 * 1024 * 1024; // 10 MB hard streaming cap
const MAX_EXP_AHEAD_SECONDS = 14 * 86400; // 14 days
const ALLOWED_RASTER_MIMES = new Set([
  "image/png",
  "image/jpeg",
  "image/gif",
  "image/webp",
  "image/avif",
]);

export function deriveDeviceKey(
  masterSecret: string,
  did: string,
  overrides?: Record<string, string>,
): Buffer {
  const override = overrides?.[did];
  if (override) {
    if (/^[0-9a-f]{64}$/i.test(override)) {
      return Buffer.from(override, "hex");
    }
    const b64 = base64urlToBuffer(override);
    if (b64.length === 32) {
      return b64;
    }
    return Buffer.from(override, "utf8");
  }
  return createHmac("sha256", masterSecret).update(did, "utf8").digest();
}

export function signProxyMessage(deviceKey: Buffer, message: string): string {
  const mac = createHmac("sha256", deviceKey).update(message, "utf8").digest();
  return bufferToBase64url(mac);
}

export function signProxyMessageHex(deviceKey: Buffer, message: string): string {
  return createHmac("sha256", deviceKey).update(message, "utf8").digest("hex");
}

function decodeSignatureTo32Bytes(sig: string): Buffer | null {
  if (/^[0-9a-f]{64}$/i.test(sig)) {
    return Buffer.from(sig, "hex");
  }
  if (/^[A-Za-z0-9_-]{43}=?$/.test(sig)) {
    const buf = base64urlToBuffer(sig);
    if (buf.length === 32) return buf;
  }
  return null;
}

export function verifyProxySignature(
  deviceKey: Buffer,
  message: string,
  sig: string,
): boolean {
  const provided = decodeSignatureTo32Bytes(sig);
  if (!provided) return false;
  const expected = createHmac("sha256", deviceKey).update(message, "utf8").digest();
  if (provided.length !== expected.length) return false;
  return timingSafeEqual(provided, expected);
}

function sendJson(res: ServerResponse, status: number, body: Record<string, unknown>): void {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(payload),
  });
  res.end(payload);
}

export async function handleImageProxy(
  req: IncomingMessage,
  res: ServerResponse,
  url: URL,
  store: AccountStore,
  registry: ServerRegistry,
): Promise<void> {
  if (req.method !== "GET") {
    sendJson(res, 405, { error: "Method Not Allowed" });
    return;
  }

  const did = url.searchParams.get("did");
  const u = url.searchParams.get("u");
  const expRaw = url.searchParams.get("exp");
  const sig = url.searchParams.get("sig");

  if (!did || !u || !expRaw || !sig) {
    sendJson(res, 400, { error: "Missing required query parameters (did, u, exp, sig)" });
    return;
  }

  if (!/^[A-Za-z0-9_-]+$/.test(u)) {
    sendJson(res, 400, { error: "Invalid base64url characters in u" });
    return;
  }

  const exp = Number(expRaw);
  const nowSec = Math.floor(
    (store.config.proxyUseFakeClock ? store.nowMs : Date.now()) / 1000,
  );
  if (!Number.isInteger(exp) || exp < nowSec || exp > nowSec + MAX_EXP_AHEAD_SECONDS) {
    sendJson(res, 403, { error: "Expired or out-of-range exp timestamp" });
    return;
  }

  const deviceKey = deriveDeviceKey(
    store.config.deviceMasterSecret,
    did,
    store.config.deviceKeys,
  );
  const message = `v1|${u}|${expRaw}`;
  if (!verifyProxySignature(deviceKey, message, sig)) {
    sendJson(res, 403, { error: "Invalid HMAC signature" });
    return;
  }

  let targetUrlStr: string;
  let targetUrl: URL;
  try {
    targetUrlStr = base64urlToBuffer(u).toString("utf8");
    targetUrl = new URL(targetUrlStr);
  } catch {
    sendJson(res, 400, { error: "Invalid base64url target URL" });
    return;
  }

  if (targetUrl.protocol !== "http:" && targetUrl.protocol !== "https:") {
    sendJson(res, 400, { error: "Unsupported target URL protocol" });
    return;
  }

  // Serve local /static/<name> fixtures directly so simulator & local tests run 100% offline
  const serverBase = new URL(registry.getBaseUrl());
  if (targetUrl.origin === serverBase.origin && targetUrl.pathname.startsWith("/static/")) {
    const assetName = decodeURIComponent(targetUrl.pathname.slice("/static/".length));
    const asset = registry.getFixtures()[assetName];
    if (!asset) {
      sendJson(res, 404, { error: `Static asset not found: ${assetName}` });
      return;
    }
    if (!ALLOWED_RASTER_MIMES.has(asset.mimeType)) {
      sendJson(res, 415, { error: `Unsupported image type: ${asset.mimeType}` });
      return;
    }
    res.writeHead(200, {
      "Content-Type": asset.mimeType,
      "Content-Length": asset.data.length,
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": "default-src 'none'; sandbox",
      "Content-Disposition": 'inline; filename="img"',
      "Cache-Control": "public, max-age=604800",
    });
    res.end(asset.data);
    return;
  }

  // Prevent proxy loops onto our own /img endpoint
  if (targetUrl.origin === serverBase.origin && targetUrl.pathname === "/img") {
    sendJson(res, 400, { error: "Proxy loop rejected" });
    return;
  }

  // Fetch upstream (for local test upstream servers during integration tests)
  try {
    const upstream = await fetch(targetUrl.toString(), {
      method: "GET",
      redirect: "manual",
      headers: {
        "User-Agent": "Fastermail-ImageProxy/1.0",
      },
    });
    if (upstream.status >= 300 && upstream.status < 400) {
      sendJson(res, 502, { error: "Upstream redirect rejected by fake proxy" });
      return;
    }
    if (!upstream.ok) {
      sendJson(res, 502, { error: `Upstream returned ${upstream.status}` });
      return;
    }
    const rawContentType = (upstream.headers.get("content-type") ?? "")
      .split(";")[0]
      .trim()
      .toLowerCase();
    if (!ALLOWED_RASTER_MIMES.has(rawContentType)) {
      sendJson(res, 415, { error: `Disallowed content type: ${rawContentType}` });
      return;
    }

    const chunks: Buffer[] = [];
    let total = 0;
    const reader = upstream.body?.getReader();
    if (reader) {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.byteLength;
        if (total > MAX_PROXY_BYTES) {
          await reader.cancel();
          sendJson(res, 413, { error: "Image exceeds 10 MB limit" });
          return;
        }
        chunks.push(Buffer.from(value));
      }
    }
    const imgBuf = Buffer.concat(chunks);
    res.writeHead(200, {
      "Content-Type": rawContentType,
      "Content-Length": imgBuf.length,
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": "default-src 'none'; sandbox",
      "Content-Disposition": 'inline; filename="img"',
      "Cache-Control": "public, max-age=604800",
    });
    res.end(imgBuf);
  } catch (err) {
    sendJson(res, 502, {
      error: `Upstream fetch failed: ${err instanceof Error ? err.message : String(err)}`,
    });
  }
}

export async function handleUnsubProxy(
  req: IncomingMessage,
  res: ServerResponse,
  url: URL,
  rawBody: Buffer,
  store: AccountStore,
  registry: ServerRegistry,
): Promise<void> {
  if (req.method !== "POST") {
    sendJson(res, 405, { error: "Method Not Allowed" });
    return;
  }

  let did = url.searchParams.get("did");
  let u = url.searchParams.get("u");
  let expRaw = url.searchParams.get("exp");
  let sig = url.searchParams.get("sig");

  if ((!did || !u || !expRaw || !sig) && rawBody.length > 0) {
    try {
      const parsed = JSON.parse(rawBody.toString("utf8")) as Record<string, unknown>;
      did = did ?? (typeof parsed.did === "string" ? parsed.did : null);
      u = u ?? (typeof parsed.u === "string" ? parsed.u : null);
      expRaw =
        expRaw ??
        (typeof parsed.exp === "string" || typeof parsed.exp === "number"
          ? String(parsed.exp)
          : null);
      sig = sig ?? (typeof parsed.sig === "string" ? parsed.sig : null);
    } catch {
      // ignore non-JSON body
    }
  }

  if (!did || !u || !expRaw || !sig) {
    sendJson(res, 400, { error: "Missing required parameters (did, u, exp, sig)" });
    return;
  }

  if (!/^[A-Za-z0-9_-]+$/.test(u)) {
    sendJson(res, 400, { error: "Invalid base64url characters in u" });
    return;
  }

  const exp = Number(expRaw);
  const nowSec = Math.floor(
    (store.config.proxyUseFakeClock ? store.nowMs : Date.now()) / 1000,
  );
  if (!Number.isInteger(exp) || exp < nowSec || exp > nowSec + MAX_EXP_AHEAD_SECONDS) {
    sendJson(res, 403, { error: "Expired or out-of-range exp timestamp" });
    return;
  }

  const deviceKey = deriveDeviceKey(
    store.config.deviceMasterSecret,
    did,
    store.config.deviceKeys,
  );
  const message = `v1|unsub|${u}|${expRaw}`;
  if (!verifyProxySignature(deviceKey, message, sig)) {
    sendJson(res, 403, { error: "Invalid HMAC signature" });
    return;
  }

  let targetUrl: URL;
  try {
    targetUrl = new URL(base64urlToBuffer(u).toString("utf8"));
  } catch {
    sendJson(res, 400, { error: "Invalid base64url target URL" });
    return;
  }
  if (targetUrl.protocol !== "http:" && targetUrl.protocol !== "https:") {
    sendJson(res, 400, { error: "Unsupported target URL protocol" });
    return;
  }

  const postBody = "List-Unsubscribe=One-Click";
  const serverBase = new URL(registry.getBaseUrl());
  if (targetUrl.origin === serverBase.origin && targetUrl.pathname.startsWith("/unsub-target/")) {
    store.recordedUnsubHits.push({
      timestamp: store.nowIso(),
      target: targetUrl.pathname,
      body: postBody,
    });
    sendJson(res, 200, { ok: true, status: 200, target: targetUrl.toString() });
    return;
  }

  try {
    const upstream = await fetch(targetUrl.toString(), {
      method: "POST",
      redirect: "manual",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
        "User-Agent": "Fastermail-UnsubProxy/1.0",
      },
      body: postBody,
    });
    store.recordedUnsubHits.push({
      timestamp: store.nowIso(),
      target: targetUrl.toString(),
      body: postBody,
    });
    sendJson(res, 200, { ok: upstream.ok, status: upstream.status });
  } catch (err) {
    sendJson(res, 502, {
      error: `Unsubscribe upstream failed: ${err instanceof Error ? err.message : String(err)}`,
    });
  }
}
