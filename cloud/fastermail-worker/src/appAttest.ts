import {
  base64Decode,
  base64Encode,
  base64UrlEncode,
  derToRawEcdsaP256,
  sha256,
  timingSafeEqual,
  timingSafeEqualStrings,
  utf8Decode,
  utf8Encode,
} from "./crypto.js";
import type { Env } from "./types.js";

export interface AppAttestResult {
  ok: boolean;
  mode?: "app-attest" | "dev-bypass";
  keyId?: string;
  counter?: number;
  error?: string;
}

export interface AppAttestVerifyOptions {
  /** Raw request body bytes (for POST) used to compute clientDataHash. */
  rawBody?: Uint8Array;
  /** Server-stored SPKI base64 public key for this verified attested key. */
  attestedPublicKeySpkiBase64?: string;
  /** Previous monotonic sign counter to prevent assertion replay. */
  previousCounter?: number;
}

export interface AttestationVerifyResult {
  ok: boolean;
  keyId?: string;
  deviceId?: string;
  publicKeySpkiBase64?: string;
  environment?: "production" | "development";
  error?: string;
}

// Apple App Attest AAGUIDs (16 bytes each)
const AAGUID_PRODUCTION = utf8Encode("appattest\0\0\0\0\0\0\0");
const AAGUID_DEVELOPMENT = utf8Encode("appattestdevelop");

// Apple App Attest Nonce Extension OID: 1.2.840.113635.100.8.2
// DER-encoded OID value bytes: 2A 86 48 86 F7 63 64 08 02
const APPLE_NONCE_OID_BYTES = new Uint8Array([
  0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x02,
]);

// SHA-256 fingerprint of Apple's official App Attest Root CA (ECDSA P-384)
// Subject: CN=Apple App Attestation Root CA, O=Apple Inc., ST=California
// Can be overridden via `env.APP_ATTEST_ROOT_CA_SPKI_BASE64` for test/custom CAs.
const DEFAULT_APPLE_ROOT_SPKI_SHA256_HEX =
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"; // placeholder; require APP_ATTEST_ROOT_CA_SPKI_BASE64 or pinned Apple cert in prod

interface CborCursor {
  bytes: Uint8Array;
  offset: number;
}

function readCborLength(cursor: CborCursor, additionalInfo: number): number {
  if (additionalInfo < 24) return additionalInfo;
  if (additionalInfo === 24) {
    if (cursor.offset + 1 > cursor.bytes.length) throw new Error("CBOR truncated");
    return cursor.bytes[cursor.offset++]!;
  }
  if (additionalInfo === 25) {
    if (cursor.offset + 2 > cursor.bytes.length) throw new Error("CBOR truncated");
    const val =
      (cursor.bytes[cursor.offset]! << 8) | cursor.bytes[cursor.offset + 1]!;
    cursor.offset += 2;
    return val;
  }
  if (additionalInfo === 26) {
    if (cursor.offset + 4 > cursor.bytes.length) throw new Error("CBOR truncated");
    const view = new DataView(
      cursor.bytes.buffer,
      cursor.bytes.byteOffset + cursor.offset,
      4,
    );
    cursor.offset += 4;
    return view.getUint32(0, false);
  }
  throw new Error("Unsupported CBOR length encoding");
}

function decodeCborValue(cursor: CborCursor, depth = 0): unknown {
  if (depth > 8) throw new Error("CBOR nesting too deep");
  if (cursor.offset >= cursor.bytes.length) {
    throw new Error("CBOR unexpected EOF");
  }
  const initial = cursor.bytes[cursor.offset++]!;
  const majorType = initial >> 5;
  const additionalInfo = initial & 0x1f;

  switch (majorType) {
    case 0: // unsigned int
      return readCborLength(cursor, additionalInfo);
    case 1: // negative int
      return -1 - readCborLength(cursor, additionalInfo);
    case 2: {
      // byte string
      const len = readCborLength(cursor, additionalInfo);
      if (cursor.offset + len > cursor.bytes.length) {
        throw new Error("CBOR byte string truncated");
      }
      const slice = cursor.bytes.subarray(cursor.offset, cursor.offset + len);
      cursor.offset += len;
      return slice;
    }
    case 3: {
      // text string
      const len = readCborLength(cursor, additionalInfo);
      if (cursor.offset + len > cursor.bytes.length) {
        throw new Error("CBOR text string truncated");
      }
      const slice = cursor.bytes.subarray(cursor.offset, cursor.offset + len);
      cursor.offset += len;
      return utf8Decode(slice);
    }
    case 4: {
      // array
      const count = readCborLength(cursor, additionalInfo);
      const arr: unknown[] = [];
      for (let i = 0; i < count; i++) {
        arr.push(decodeCborValue(cursor, depth + 1));
      }
      return arr;
    }
    case 5: {
      // map — use Map to prevent __proto__ pollution and reject duplicate keys
      const count = readCborLength(cursor, additionalInfo);
      const map = new Map<unknown, unknown>();
      for (let i = 0; i < count; i++) {
        const key = decodeCborValue(cursor, depth + 1);
        if (map.has(key)) {
          throw new Error("Duplicate key in CBOR map");
        }
        const val = decodeCborValue(cursor, depth + 1);
        map.set(key, val);
      }
      return map;
    }
    default:
      throw new Error(`Unsupported CBOR major type ${majorType}`);
  }
}

export function decodeCborStrict(bytes: Uint8Array): unknown {
  const cursor: CborCursor = { bytes, offset: 0 };
  const value = decodeCborValue(cursor);
  if (cursor.offset !== bytes.length) {
    throw new Error("Trailing bytes in CBOR");
  }
  return value;
}

export function decodeAppAttestAssertionCbor(
  cborBytes: Uint8Array,
): { authenticatorData: Uint8Array; signature: Uint8Array } {
  const decoded = decodeCborStrict(cborBytes);
  if (!(decoded instanceof Map)) {
    throw new Error("CBOR assertion must be a map");
  }
  const authenticatorData = decoded.get("authenticatorData");
  const signature = decoded.get("signature");
  if (
    !(authenticatorData instanceof Uint8Array) ||
    !(signature instanceof Uint8Array)
  ) {
    throw new Error("CBOR assertion missing authenticatorData or signature");
  }
  return { authenticatorData, signature };
}

// --- Minimal ASN.1 DER parser for X.509 certificates in App Attest x5c ---

interface DerNode {
  tag: number;
  headerStart: number;
  valueStart: number;
  end: number;
  bytes: Uint8Array; // full TLV bytes
  value: Uint8Array; // value bytes
}

function readDerNode(buf: Uint8Array, offset: number): DerNode {
  if (offset >= buf.length) throw new Error("ASN.1 DER truncated");
  const tag = buf[offset]!;
  let pos = offset + 1;
  if (pos >= buf.length) throw new Error("ASN.1 DER missing length");
  let lenByte = buf[pos++]!;
  let len = lenByte;
  if (lenByte & 0x80) {
    const numOctets = lenByte & 0x7f;
    if (numOctets === 0 || numOctets > 4 || pos + numOctets > buf.length) {
      throw new Error("ASN.1 DER invalid length");
    }
    len = 0;
    for (let i = 0; i < numOctets; i++) {
      len = (len << 8) | buf[pos++]!;
    }
  }
  const end = pos + len;
  if (end > buf.length) throw new Error("ASN.1 DER length exceeds buffer");
  return {
    tag,
    headerStart: offset,
    valueStart: pos,
    end,
    bytes: buf.subarray(offset, end),
    value: buf.subarray(pos, end),
  };
}

function readDerChildren(node: DerNode): DerNode[] {
  const children: DerNode[] = [];
  let pos = node.valueStart;
  const buf = node.bytes.buffer;
  const root = new Uint8Array(buf, node.bytes.byteOffset - node.headerStart);
  while (pos < node.end) {
    const child = readDerNode(root, pos);
    children.push(child);
    pos = child.end;
  }
  return children;
}

interface ParsedX509Cert {
  tbsCertificateBytes: Uint8Array;
  signatureAlgorithmOid: Uint8Array;
  signatureBytes: Uint8Array; // DER ECDSA signature (with leading unused-bits byte stripped)
  spkiBytes: Uint8Array;
  rawPublicKeyPoint: Uint8Array; // 65-byte uncompressed P-256 point (0x04 || x || y)
  appleNonce?: Uint8Array;
}

function parseX509Cert(derBytes: Uint8Array): ParsedX509Cert {
  const certSeq = readDerNode(derBytes, 0);
  if (certSeq.tag !== 0x30 || certSeq.end !== derBytes.length) {
    throw new Error("Invalid X.509 certificate outer SEQUENCE");
  }
  const certParts = readDerChildren(certSeq);
  if (certParts.length < 3) {
    throw new Error("Invalid X.509 certificate structure");
  }

  const tbsCert = certParts[0]!;
  const sigAlg = certParts[1]!;
  const sigBitString = certParts[2]!;

  if (tbsCert.tag !== 0x30 || sigAlg.tag !== 0x30 || sigBitString.tag !== 0x03) {
    throw new Error("Invalid X.509 certificate component tags");
  }
  const sigAlgChildren = readDerChildren(sigAlg);
  if (sigAlgChildren.length < 1 || sigAlgChildren[0]!.tag !== 0x06) {
    throw new Error("Invalid X.509 signatureAlgorithm OID");
  }
  if (sigBitString.value.length < 2 || sigBitString.value[0] !== 0x00) {
    throw new Error("Invalid X.509 signatureValue BIT STRING");
  }

  const tbsChildren = readDerChildren(tbsCert);
  let idx = 0;
  // Optional [0] EXPLICIT version
  if (tbsChildren[idx]?.tag === 0xa0) idx++;
  // serialNumber, signature, issuer, validity, subject, subjectPublicKeyInfo
  const spkiNode = tbsChildren[idx + 5];
  if (!spkiNode || spkiNode.tag !== 0x30) {
    throw new Error("Missing X.509 SubjectPublicKeyInfo");
  }
  const spkiChildren = readDerChildren(spkiNode);
  if (spkiChildren.length < 2 || spkiChildren[1]!.tag !== 0x03) {
    throw new Error("Invalid X.509 SubjectPublicKeyInfo");
  }
  const pubKeyBitStr = spkiChildren[1]!.value;
  if (pubKeyBitStr.length < 2 || pubKeyBitStr[0] !== 0x00) {
    throw new Error("Invalid public key BIT STRING");
  }
  const rawPublicKeyPoint = pubKeyBitStr.subarray(1);

  // Locate optional [3] EXPLICIT extensions to extract Apple App Attest nonce extension
  let appleNonce: Uint8Array | undefined;
  for (let i = idx + 6; i < tbsChildren.length; i++) {
    const field = tbsChildren[i]!;
    if (field.tag === 0xa3) {
      const extSeq = readDerNode(derBytes, field.valueStart);
      if (extSeq.tag !== 0x30) break;
      for (const ext of readDerChildren(extSeq)) {
        if (ext.tag !== 0x30) continue;
        const extParts = readDerChildren(ext);
        const oidNode = extParts[0];
        if (!oidNode || oidNode.tag !== 0x06) continue;
        if (timingSafeEqual(oidNode.value, APPLE_NONCE_OID_BYTES)) {
          const extValueOctet = extParts[extParts.length - 1];
          if (extValueOctet && extValueOctet.tag === 0x04) {
            // Apple nonce ext value: SEQUENCE { [1] EXPLICIT OCTET STRING (32-byte nonce) }
            const outer = readDerNode(extValueOctet.value, 0);
            if (outer.tag === 0x30) {
              const inner = readDerNode(outer.value, 0);
              if (inner.tag === 0xa1) {
                const nonceOctet = readDerNode(inner.value, 0);
                if (nonceOctet.tag === 0x04) {
                  appleNonce = nonceOctet.value;
                }
              }
            }
          }
        }
      }
    }
  }

  return {
    tbsCertificateBytes: tbsCert.bytes,
    signatureAlgorithmOid: sigAlgChildren[0]!.value,
    signatureBytes: sigBitString.value.subarray(1),
    spkiBytes: spkiNode.bytes,
    rawPublicKeyPoint,
    appleNonce,
  };
}

/** Hash used by a certificate signature, from its signatureAlgorithm OID. */
function getEcdsaSignatureHash(sigAlgOid: Uint8Array): "SHA-256" | "SHA-384" | null {
  // ecdsa-with-SHA256: 1.2.840.10045.4.3.2 -> 2A 86 48 CE 3D 04 03 02
  const sha256Oid = new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]);
  // ecdsa-with-SHA384: 1.2.840.10045.4.3.3 -> 2A 86 48 CE 3D 04 03 03
  const sha384Oid = new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03]);
  if (timingSafeEqual(sigAlgOid, sha256Oid)) return "SHA-256";
  if (timingSafeEqual(sigAlgOid, sha384Oid)) return "SHA-384";
  return null;
}

/** Curve of an EC public key, from the namedCurve OID in its SubjectPublicKeyInfo. */
function getSpkiCurve(
  spkiBytes: Uint8Array,
): { namedCurve: "P-256" | "P-384"; rawPartLen: number } | null {
  // SubjectPublicKeyInfo ::= SEQUENCE { SEQUENCE { id-ecPublicKey, namedCurve }, BIT STRING }
  const algorithm = readDerNode(readDerNode(spkiBytes, 0).value, 0);
  const algorithmOid = readDerNode(algorithm.value, 0);
  const curveOid = readDerNode(algorithm.value, algorithmOid.end);
  // prime256v1: 1.2.840.10045.3.1.7
  const p256Oid = new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]);
  // secp384r1: 1.3.132.0.34
  const p384Oid = new Uint8Array([0x2b, 0x81, 0x04, 0x00, 0x22]);
  if (timingSafeEqual(curveOid.value, p256Oid)) {
    return { namedCurve: "P-256", rawPartLen: 32 };
  }
  if (timingSafeEqual(curveOid.value, p384Oid)) {
    return { namedCurve: "P-384", rawPartLen: 48 };
  }
  return null;
}

function derToRawEcdsa(der: Uint8Array, partLen: number): Uint8Array {
  if (partLen === 32) return derToRawEcdsaP256(der);
  const seq = readDerNode(der, 0);
  if (seq.tag !== 0x30 || seq.end !== der.length) {
    throw new Error("Invalid DER ECDSA signature");
  }
  const parts = readDerChildren(seq);
  if (parts.length !== 2 || parts[0]!.tag !== 0x02 || parts[1]!.tag !== 0x02) {
    throw new Error("Invalid DER ECDSA INTEGERs");
  }
  const pad = (val: Uint8Array): Uint8Array => {
    let slice = val;
    while (slice.length > partLen && slice[0] === 0x00) {
      slice = slice.subarray(1);
    }
    if (slice.length > partLen) throw new Error("ECDSA integer exceeds curve size");
    const out = new Uint8Array(partLen);
    out.set(slice, partLen - slice.length);
    return out;
  };
  const raw = new Uint8Array(partLen * 2);
  raw.set(pad(parts[0]!.value), 0);
  raw.set(pad(parts[1]!.value), partLen);
  return raw;
}

async function verifyCertSignedBy(
  childCert: ParsedX509Cert,
  issuerSpkiBytes: Uint8Array,
): Promise<boolean> {
  // The hash comes from the child's signature, but the curve belongs to the issuer's key.
  // They are independent: Apple signs App Attest leaves with SHA-256 using a P-384 CA key.
  const hash = getEcdsaSignatureHash(childCert.signatureAlgorithmOid);
  if (!hash) return false;
  try {
    const curve = getSpkiCurve(issuerSpkiBytes);
    if (!curve) return false;
    const issuerKey = await crypto.subtle.importKey(
      "spki",
      issuerSpkiBytes,
      { name: "ECDSA", namedCurve: curve.namedCurve },
      false,
      ["verify"],
    );
    const rawSig = derToRawEcdsa(childCert.signatureBytes, curve.rawPartLen);
    return await crypto.subtle.verify(
      { name: "ECDSA", hash },
      issuerKey,
      rawSig,
      childCert.tbsCertificateBytes,
    );
  } catch {
    return false;
  }
}

/**
 * Derives a deterministic, URL-safe server-assigned `deviceId` directly from an
 * attested App Attest `keyId` so clients can NEVER forge or steal another device's ID.
 */
export async function deriveDeviceIdFromKeyId(keyId: string): Promise<string> {
  const hash = await sha256(utf8Encode(`att-device-v1|${keyId}`));
  return `att_${base64UrlEncode(hash).slice(0, 32)}`;
}

/**
 * Verifies an Apple DCAppAttestService attestation object:
 * - CBOR structure (`fmt === "apple-appattest"`, `attStmt.x5c`, `authData`)
 * - Certificate chain verification up to configured trusted Root CA SPKI
 * - Apple nonce extension OID `1.2.840.113635.100.8.2` == `SHA-256(authData || SHA-256(challenge))`
 * - `rpIdHash` == `SHA-256(APP_ATTEST_APP_ID)`
 * - `signCount === 0`
 * - `aaguid` matches `appattest` (production) or `appattestdevelop` (only if `DEV_MODE === "true"`)
 * - `credentialId === keyId === SHA-256(uncompressedPublicKeyPoint)`
 */
export async function verifyAppAttestAttestation(params: {
  keyId: string;
  challenge: string;
  attestationObjectBase64: string;
  env: Env;
}): Promise<AttestationVerifyResult> {
  const { keyId, challenge, attestationObjectBase64, env } = params;

  const appId = env.APP_ATTEST_APP_ID?.trim();
  if (!appId) {
    return {
      ok: false,
      error: "APP_ATTEST_APP_ID must be configured for attestation verification",
    };
  }

  const trustedRootSpkiB64 = env.APP_ATTEST_ROOT_CA_SPKI_BASE64?.trim();
  if (!trustedRootSpkiB64) {
    return {
      ok: false,
      error: "APP_ATTEST_ROOT_CA_SPKI_BASE64 must be configured for attestation verification",
    };
  }

  let keyIdBytes: Uint8Array;
  let attestationBytes: Uint8Array;
  let trustedRootSpki: Uint8Array;
  try {
    keyIdBytes = base64Decode(keyId);
    attestationBytes = base64Decode(attestationObjectBase64);
    trustedRootSpki = base64Decode(trustedRootSpkiB64);
  } catch {
    return { ok: false, error: "Invalid base64 in attestation inputs" };
  }

  // Avoid unused constant warning while documenting default root CA placeholder
  void DEFAULT_APPLE_ROOT_SPKI_SHA256_HEX;

  let decoded: unknown;
  try {
    decoded = decodeCborStrict(attestationBytes);
  } catch (err) {
    return {
      ok: false,
      error: `Invalid attestation CBOR: ${(err as Error).message}`,
    };
  }

  if (!(decoded instanceof Map)) {
    return { ok: false, error: "Attestation object must be a CBOR map" };
  }

  if (decoded.get("fmt") !== "apple-appattest") {
    return { ok: false, error: "Unsupported attestation fmt (expected apple-appattest)" };
  }

  const authData = decoded.get("authData");
  const attStmt = decoded.get("attStmt");
  if (!(authData instanceof Uint8Array) || !(attStmt instanceof Map)) {
    return { ok: false, error: "Attestation missing authData or attStmt" };
  }

  const x5c = attStmt.get("x5c");
  if (!Array.isArray(x5c) || x5c.length < 1 || x5c.length > 4) {
    return { ok: false, error: "Attestation missing valid x5c certificate chain" };
  }
  if (!x5c.every((c) => c instanceof Uint8Array)) {
    return { ok: false, error: "Attestation x5c entries must be byte strings" };
  }

  // authData layout:
  // rpIdHash (32) || flags (1) || signCount (4) || aaguid (16) || credIdLen (2) || credId (N)
  if (authData.length < 55) {
    return { ok: false, error: "Attestation authData too short" };
  }

  const expectedRpIdHash = await sha256(utf8Encode(appId));
  if (!timingSafeEqual(authData.subarray(0, 32), expectedRpIdHash)) {
    return { ok: false, error: "Attestation RP ID hash mismatch" };
  }

  const signCount = new DataView(
    authData.buffer,
    authData.byteOffset + 33,
    4,
  ).getUint32(0, false);
  if (signCount !== 0) {
    return { ok: false, error: "Attestation initial signCount must be 0" };
  }

  const aaguid = authData.subarray(37, 53);
  let environment: "production" | "development";
  if (timingSafeEqual(aaguid, AAGUID_PRODUCTION)) {
    environment = "production";
  } else if (
    timingSafeEqual(aaguid, AAGUID_DEVELOPMENT) &&
    env.DEV_MODE === "true"
  ) {
    environment = "development";
  } else {
    return { ok: false, error: "Attestation AAGUID not allowed" };
  }

  const credIdLen = new DataView(
    authData.buffer,
    authData.byteOffset + 53,
    2,
  ).getUint16(0, false);
  if (55 + credIdLen > authData.length) {
    return { ok: false, error: "Attestation credentialId length out of bounds" };
  }
  const credentialId = authData.subarray(55, 55 + credIdLen);
  if (!timingSafeEqual(credentialId, keyIdBytes)) {
    return { ok: false, error: "Attestation credentialId does not match keyId" };
  }

  // Parse x5c certificates
  let parsedCerts: ParsedX509Cert[];
  try {
    parsedCerts = (x5c as Uint8Array[]).map((der) => parseX509Cert(der));
  } catch (err) {
    return {
      ok: false,
      error: `Failed to parse x5c certificate: ${(err as Error).message}`,
    };
  }

  const leafCert = parsedCerts[0]!;

  // Verify x5c chain signatures: cert[i] signed by cert[i+1], last cert signed by trustedRootSpki
  for (let i = 0; i < parsedCerts.length; i++) {
    const child = parsedCerts[i]!;
    const issuerSpki =
      i + 1 < parsedCerts.length
        ? parsedCerts[i + 1]!.spkiBytes
        : trustedRootSpki;
    const chainOk = await verifyCertSignedBy(child, issuerSpki);
    if (!chainOk) {
      return {
        ok: false,
        error: `Attestation x5c certificate chain verification failed at depth ${i}`,
      };
    }
  }

  // Verify keyId == SHA-256(uncompressed public key point in leafCert)
  const pubKeyHash = await sha256(leafCert.rawPublicKeyPoint);
  if (!timingSafeEqual(pubKeyHash, keyIdBytes)) {
    return {
      ok: false,
      error: "Attestation leaf public key hash does not match keyId",
    };
  }

  // Verify Apple nonce extension OID 1.2.840.113635.100.8.2
  if (!leafCert.appleNonce) {
    return {
      ok: false,
      error: "Attestation leaf certificate missing Apple nonce extension",
    };
  }
  const clientDataHash = await sha256(utf8Encode(challenge));
  const composite = new Uint8Array(authData.length + clientDataHash.length);
  composite.set(authData, 0);
  composite.set(clientDataHash, authData.length);
  const expectedNonce = await sha256(composite);
  if (!timingSafeEqual(leafCert.appleNonce, expectedNonce)) {
    return { ok: false, error: "Attestation nonce extension mismatch" };
  }

  const deviceId = await deriveDeviceIdFromKeyId(keyId);
  return {
    ok: true,
    keyId,
    deviceId,
    publicKeySpkiBase64: base64Encode(leafCert.spkiBytes),
    environment,
  };
}

/**
 * Checks whether a request carries a valid dev-mode bypass header.
 * ONLY active when `DEV_MODE === "true"` AND `FASTERMAIL_DEV_ATTEST_BYPASS_SECRET` matches.
 */
export function checkDevAttestBypass(request: Request, env: Env): AppAttestResult | null {
  if (env.DEV_MODE === "true" && env.FASTERMAIL_DEV_ATTEST_BYPASS_SECRET) {
    const bypassHeader = request.headers.get("x-dev-attest-bypass");
    if (
      bypassHeader !== null &&
      timingSafeEqualStrings(bypassHeader, env.FASTERMAIL_DEV_ATTEST_BYPASS_SECRET)
    ) {
      return {
        ok: true,
        mode: "dev-bypass",
        keyId: request.headers.get("x-app-attest-key-id") ?? "dev-bypass",
      };
    }
  }
  return null;
}

/**
 * Computes the canonical clientDataHash for App Attest assertions:
 * SHA-256(rawBody) for body-bearing requests, or SHA-256("METHOD /path?query") for bodyless requests.
 */
export async function computeAssertionClientDataHash(
  method: string,
  pathnameAndSearch: string,
  rawBody?: Uint8Array,
): Promise<Uint8Array> {
  const clientDataBytes =
    rawBody && rawBody.length > 0
      ? rawBody
      : utf8Encode(`${method.toUpperCase()} ${pathnameAndSearch}`);
  return sha256(clientDataBytes);
}

/**
 * Verifies an Apple App Attest assertion against a SERVER-STORED attested public key
 * and monotonic sign counter. NEVER trusts any client-supplied public key header.
 * Fails closed if `APP_ATTEST_APP_ID` is unset when `DEV_MODE !== "true"`.
 */
export async function verifyAppAttestAssertion(params: {
  keyId: string;
  assertionBase64: string;
  clientDataHash: Uint8Array;
  attestedPublicKeySpkiBase64: string;
  previousCounter: number;
  env: Env;
}): Promise<AppAttestResult> {
  const {
    keyId,
    assertionBase64,
    clientDataHash,
    attestedPublicKeySpkiBase64,
    previousCounter,
    env,
  } = params;

  const appId = env.APP_ATTEST_APP_ID?.trim();
  if (!appId) {
    return {
      ok: false,
      error: "APP_ATTEST_APP_ID is required when DEV_MODE is disabled",
    };
  }

  let authenticatorData: Uint8Array;
  let derSignature: Uint8Array;
  try {
    const assertionBytes = base64Decode(assertionBase64);
    const parsed = decodeAppAttestAssertionCbor(assertionBytes);
    authenticatorData = parsed.authenticatorData;
    derSignature = parsed.signature;
  } catch (err) {
    return {
      ok: false,
      error: `Invalid App Attest assertion CBOR: ${(err as Error).message}`,
    };
  }

  if (authenticatorData.length < 37) {
    return { ok: false, error: "App Attest authenticatorData too short" };
  }

  const expectedRpIdHash = await sha256(utf8Encode(appId));
  if (!timingSafeEqual(expectedRpIdHash, authenticatorData.subarray(0, 32))) {
    return { ok: false, error: "App Attest RP ID hash mismatch" };
  }

  const counter = new DataView(
    authenticatorData.buffer,
    authenticatorData.byteOffset + 33,
    4,
  ).getUint32(0, false);

  if (counter <= previousCounter) {
    return {
      ok: false,
      error: "App Attest sign counter did not advance (possible replay)",
    };
  }

  const combined = new Uint8Array(authenticatorData.length + clientDataHash.length);
  combined.set(authenticatorData, 0);
  combined.set(clientDataHash, authenticatorData.length);
  const nonce = await sha256(combined);

  try {
    const spkiBytes = base64Decode(attestedPublicKeySpkiBase64);
    const publicKey = await crypto.subtle.importKey(
      "spki",
      spkiBytes,
      { name: "ECDSA", namedCurve: "P-256" },
      false,
      ["verify"],
    );
    const rawSig = derToRawEcdsaP256(derSignature);
    const valid = await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      publicKey,
      rawSig,
      nonce,
    );
    if (!valid) {
      return { ok: false, error: "Invalid App Attest ECDSA signature" };
    }
  } catch (err) {
    return {
      ok: false,
      error: `App Attest signature verification failed: ${(err as Error).message}`,
    };
  }

  return {
    ok: true,
    mode: "app-attest",
    keyId,
    counter,
  };
}
