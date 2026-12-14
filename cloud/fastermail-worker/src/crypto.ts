const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });

export function utf8Encode(input: string): Uint8Array {
  return textEncoder.encode(input);
}

export function utf8Decode(bytes: Uint8Array): string {
  return textDecoder.decode(bytes);
}

export function base64Encode(bytes: Uint8Array): string {
  let binary = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const chunk = bytes.subarray(i, i + chunkSize);
    binary += String.fromCharCode(...chunk);
  }
  return btoa(binary);
}

export function base64Decode(input: string): Uint8Array {
  const cleaned = input.replace(/\s+/g, "");
  const binary = atob(cleaned);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

export function base64UrlEncode(bytes: Uint8Array): string {
  return base64Encode(bytes)
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/g, "");
}

export function base64UrlDecode(input: string): Uint8Array {
  if (!/^[A-Za-z0-9_-]*$/.test(input)) {
    throw new Error("Invalid base64url characters");
  }
  const rem = input.length % 4;
  if (rem === 1) {
    throw new Error("Invalid base64url length");
  }
  const padded = input + (rem === 0 ? "" : "=".repeat(4 - rem));
  const base64 = padded.replace(/-/g, "+").replace(/_/g, "/");
  return base64Decode(base64);
}

export function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i]!.toString(16).padStart(2, "0");
  }
  return out;
}

export function hexToBytes(hex: string): Uint8Array {
  if (hex.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(hex)) {
    throw new Error("Invalid hex string");
  }
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

/**
 * Constant-time comparison of two byte arrays.
 */
export function timingSafeEqual(a: Uint8Array, b: Uint8Array): boolean {
  const maxLen = Math.max(a.length, b.length);
  let diff = a.length ^ b.length;
  for (let i = 0; i < maxLen; i++) {
    const byteA = i < a.length ? a[i]! : 0;
    const byteB = i < b.length ? b[i]! : 0;
    diff |= byteA ^ byteB;
  }
  return diff === 0;
}

export function timingSafeEqualStrings(a: string, b: string): boolean {
  return timingSafeEqual(utf8Encode(a), utf8Encode(b));
}

export async function sha256(data: Uint8Array): Promise<Uint8Array> {
  const digest = await crypto.subtle.digest("SHA-256", data);
  return new Uint8Array(digest);
}

export async function hmacSha256(
  keyBytes: Uint8Array,
  message: Uint8Array,
): Promise<Uint8Array> {
  const cryptoKey = await crypto.subtle.importKey(
    "raw",
    keyBytes,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", cryptoKey, message);
  return new Uint8Array(sig);
}

/**
 * Statelessly derives per-device 32-byte proxy HMAC key:
 *   deviceKey = HMAC-SHA256(masterSecret, deviceId)
 */
export async function deriveDeviceKey(
  masterSecret: string,
  deviceId: string,
): Promise<Uint8Array> {
  if (!masterSecret) {
    throw new Error("FASTERMAIL_MASTER_SECRET is not configured");
  }
  return hmacSha256(utf8Encode(masterSecret), utf8Encode(deviceId));
}

/**
 * Signs a proxy message with deviceKey and returns canonical base64url HMAC-SHA256.
 */
export async function signProxyMessage(
  deviceKey: Uint8Array,
  message: string,
): Promise<string> {
  const mac = await hmacSha256(deviceKey, utf8Encode(message));
  return base64UrlEncode(mac);
}

/**
 * Verifies a proxy signature in constant time.
 * Accepts canonical 43-char base64url (unpadded 32-byte digest) or 64-char hex.
 */
export async function verifyProxySignature(
  deviceKey: Uint8Array,
  message: string,
  sig: string,
): Promise<boolean> {
  if (!sig) return false;
  let actualBytes: Uint8Array;
  try {
    if (sig.length === 43 && /^[A-Za-z0-9_-]{43}$/.test(sig)) {
      actualBytes = base64UrlDecode(sig);
    } else if (sig.length === 64 && /^[0-9a-fA-F]{64}$/.test(sig)) {
      actualBytes = hexToBytes(sig);
    } else {
      return false;
    }
  } catch {
    return false;
  }

  if (actualBytes.length !== 32) {
    return false;
  }

  const expectedBytes = await hmacSha256(deviceKey, utf8Encode(message));
  return timingSafeEqual(expectedBytes, actualBytes);
}

/**
 * Generates a high-entropy 192-bit (>= 128-bit) base64url channel ID (32 chars).
 */
export function generateHighEntropyChannelId(): string {
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  return base64UrlEncode(bytes);
}

/**
 * Converts an ASN.1 DER-encoded ECDSA P-256 signature into a 64-byte raw IEEE P1363 (r || s)
 * buffer expected by WebCrypto `crypto.subtle.verify`.
 */
export function derToRawEcdsaP256(der: Uint8Array): Uint8Array {
  if (der.length < 8 || der[0] !== 0x30) {
    throw new Error("Invalid DER ECDSA signature: missing SEQUENCE tag");
  }

  let offset = 1;
  let seqLen = der[offset++]!;
  if (seqLen & 0x80) {
    const numBytes = seqLen & 0x7f;
    if (numBytes === 0 || numBytes > 2 || offset + numBytes > der.length) {
      throw new Error("Invalid DER ECDSA signature: malformed length");
    }
    seqLen = 0;
    for (let i = 0; i < numBytes; i++) {
      seqLen = (seqLen << 8) | der[offset++]!;
    }
  }
  if (offset + seqLen !== der.length) {
    throw new Error("Invalid DER ECDSA signature: length mismatch");
  }

  const readInt = (): Uint8Array => {
    if (offset >= der.length || der[offset++] !== 0x02) {
      throw new Error("Invalid DER ECDSA signature: expected INTEGER");
    }
    if (offset >= der.length) {
      throw new Error("Invalid DER ECDSA signature: truncated INTEGER length");
    }
    const len = der[offset++]!;
    if (len === 0 || offset + len > der.length) {
      throw new Error("Invalid DER ECDSA signature: invalid INTEGER length");
    }
    let slice = der.subarray(offset, offset + len);
    offset += len;

    // Strip single leading 0x00 sign padding byte if present
    while (slice.length > 32 && slice[0] === 0x00) {
      slice = slice.subarray(1);
    }
    if (slice.length > 32) {
      throw new Error("Invalid DER ECDSA signature: integer exceeds 32 bytes");
    }
    const padded = new Uint8Array(32);
    padded.set(slice, 32 - slice.length);
    return padded;
  };

  const r = readInt();
  const s = readInt();
  if (offset !== der.length) {
    throw new Error("Invalid DER ECDSA signature: trailing bytes");
  }

  const raw = new Uint8Array(64);
  raw.set(r, 0);
  raw.set(s, 32);
  return raw;
}

/**
 * Converts a 64-byte raw IEEE P1363 (r || s) ECDSA P-256 signature to ASN.1 DER.
 * Useful for tests generating Apple App Attest assertions.
 */
export function rawToDerEcdsaP256(raw: Uint8Array): Uint8Array {
  if (raw.length !== 64) {
    throw new Error("Expected 64-byte raw ECDSA P-256 signature");
  }

  const encodeInt = (part: Uint8Array): Uint8Array => {
    let start = 0;
    while (start < part.length - 1 && part[start] === 0x00) {
      start++;
    }
    const trimmed = part.subarray(start);
    const needsLeadingZero = (trimmed[0]! & 0x80) !== 0;
    const len = trimmed.length + (needsLeadingZero ? 1 : 0);
    const out = new Uint8Array(2 + len);
    out[0] = 0x02;
    out[1] = len;
    if (needsLeadingZero) {
      out[2] = 0x00;
      out.set(trimmed, 3);
    } else {
      out.set(trimmed, 2);
    }
    return out;
  };

  const r = encodeInt(raw.subarray(0, 32));
  const s = encodeInt(raw.subarray(32, 64));
  const totalLen = r.length + s.length;
  const out = new Uint8Array(2 + totalLen);
  out[0] = 0x30;
  out[1] = totalLen;
  out.set(r, 2);
  out.set(s, 2 + r.length);
  return out;
}
