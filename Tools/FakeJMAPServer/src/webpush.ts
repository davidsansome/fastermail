import {
  createCipheriv,
  createDecipheriv,
  createECDH,
  hkdfSync,
  randomBytes,
} from "node:crypto";

export interface WebPushKeys {
  p256dh: string;
  auth: string;
}

export function base64urlToBuffer(input: string): Buffer {
  const normalized = input.replace(/-/g, "+").replace(/_/g, "/");
  const pad = normalized.length % 4 === 0 ? "" : "=".repeat(4 - (normalized.length % 4));
  return Buffer.from(normalized + pad, "base64");
}

export function bufferToBase64url(buf: Buffer): string {
  return buf.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/**
 * Validates RFC 8291 client keys (p256dh 65-byte uncompressed point on P-256 + 16-byte auth secret).
 */
export function validateWebPushKeys(keys: WebPushKeys): { ok: true } | { ok: false; reason: string } {
  let uaPublic: Buffer;
  let authSecret: Buffer;
  try {
    uaPublic = base64urlToBuffer(keys.p256dh);
    authSecret = base64urlToBuffer(keys.auth);
  } catch {
    return { ok: false, reason: "Invalid base64url encoding in push keys" };
  }

  if (uaPublic.length !== 65 || uaPublic[0] !== 0x04) {
    return { ok: false, reason: "Invalid p256dh key: expected 65-byte uncompressed P-256 public key" };
  }
  if (authSecret.length !== 16) {
    return { ok: false, reason: "Invalid auth key: expected 16-byte authentication secret" };
  }
  try {
    const testEcdh = createECDH("prime256v1");
    testEcdh.generateKeys();
    testEcdh.computeSecret(uaPublic);
  } catch {
    return { ok: false, reason: "Invalid p256dh key: not a valid point on P-256 curve" };
  }
  return { ok: true };
}

/**
 * Encrypts a UTF-8 JSON payload according to RFC 8291 (Web Push, aes128gcm).
 */
export function encryptWebPushPayload(payload: Buffer, keys: WebPushKeys): Buffer {
  const check = validateWebPushKeys(keys);
  if (!check.ok) {
    throw new Error(check.reason);
  }
  const uaPublic = base64urlToBuffer(keys.p256dh);
  const authSecret = base64urlToBuffer(keys.auth);

  const ecdh = createECDH("prime256v1");
  ecdh.generateKeys();
  const asPublic = ecdh.getPublicKey();
  const ecdhSecret = ecdh.computeSecret(uaPublic);

  const keyInfo = Buffer.concat([
    Buffer.from("WebPush: info\0", "utf8"),
    uaPublic,
    asPublic,
  ]);
  const ikm = Buffer.from(hkdfSync("sha256", ecdhSecret, authSecret, keyInfo, 32));

  const salt = randomBytes(16);
  const cek = Buffer.from(
    hkdfSync("sha256", ikm, salt, Buffer.from("Content-Encoding: aes128gcm\0", "utf8"), 16),
  );
  const nonce = Buffer.from(
    hkdfSync("sha256", ikm, salt, Buffer.from("Content-Encoding: nonce\0", "utf8"), 12),
  );

  const paddedPlaintext = Buffer.concat([payload, Buffer.from([0x02])]);
  const cipher = createCipheriv("aes-128-gcm", cek, nonce);
  const ciphertext = Buffer.concat([cipher.update(paddedPlaintext), cipher.final()]);
  const tag = cipher.getAuthTag();

  const rs = Math.max(4096, payload.length + 17);
  const header = Buffer.alloc(16 + 4 + 1 + asPublic.length);
  salt.copy(header, 0);
  header.writeUInt32BE(rs, 16);
  header[20] = asPublic.length;
  asPublic.copy(header, 21);

  return Buffer.concat([header, ciphertext, tag]);
}

/**
 * Decrypts an RFC 8291 (aes128gcm) payload given the client's P-256 private key and auth secret.
 * Used in automated tests to verify real RFC 8291 encryption end-to-end.
 */
export function decryptWebPushPayload(
  encrypted: Buffer,
  uaPrivateKey: Buffer,
  authSecret: Buffer,
): Buffer {
  const salt = encrypted.subarray(0, 16);
  const idlen = encrypted[20];
  const asPublic = encrypted.subarray(21, 21 + idlen);
  const body = encrypted.subarray(21 + idlen);
  const ciphertext = body.subarray(0, body.length - 16);
  const tag = body.subarray(body.length - 16);

  const ecdh = createECDH("prime256v1");
  ecdh.setPrivateKey(uaPrivateKey);
  const uaPublic = ecdh.getPublicKey();
  const ecdhSecret = ecdh.computeSecret(asPublic);

  const keyInfo = Buffer.concat([
    Buffer.from("WebPush: info\0", "utf8"),
    uaPublic,
    asPublic,
  ]);
  const ikm = Buffer.from(hkdfSync("sha256", ecdhSecret, authSecret, keyInfo, 32));

  const cek = Buffer.from(
    hkdfSync("sha256", ikm, salt, Buffer.from("Content-Encoding: aes128gcm\0", "utf8"), 16),
  );
  const nonce = Buffer.from(
    hkdfSync("sha256", ikm, salt, Buffer.from("Content-Encoding: nonce\0", "utf8"), 12),
  );

  const decipher = createDecipheriv("aes-128-gcm", cek, nonce);
  decipher.setAuthTag(tag);
  const padded = Buffer.concat([decipher.update(ciphertext), decipher.final()]);

  // Strip trailing 0x00 padding and 0x02 delimiter
  let end = padded.length - 1;
  while (end >= 0 && padded[end] === 0x00) {
    end--;
  }
  if (end < 0 || padded[end] !== 0x02) {
    throw new Error("Invalid RFC 8291 padding delimiter");
  }
  return padded.subarray(0, end);
}
