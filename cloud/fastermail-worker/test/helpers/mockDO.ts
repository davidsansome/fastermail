import { resetIsolateJwtCache } from "../../src/apnsSender.js";
import { ApnsTokenDO } from "../../src/apnsTokenDO.js";
import {
  base64Encode,
  rawToDerEcdsaP256,
  sha256,
  utf8Encode,
} from "../../src/crypto.js";
import { PushChannelDO } from "../../src/pushChannelDO.js";
import type { Env } from "../../src/types.js";

/**
 * In-memory DurableObjectStorage implementation supporting get, put, delete,
 * deleteAll, and alarm scheduling for deterministic unit/integration tests.
 */
export class MockDurableObjectStorage {
  readonly data = new Map<string, unknown>();
  alarmTime: number | null = null;

  async get<T = unknown>(key: string): Promise<T | undefined> {
    const val = this.data.get(key);
    return val === undefined ? undefined : (structuredClone(val) as T);
  }

  async put(key: string, value: unknown): Promise<void> {
    this.data.set(key, structuredClone(value));
  }

  async delete(key: string): Promise<boolean> {
    return this.data.delete(key);
  }

  async deleteAll(): Promise<void> {
    this.data.clear();
  }

  async getAlarm(): Promise<number | null> {
    return this.alarmTime;
  }

  async setAlarm(scheduledTime: number | Date): Promise<void> {
    this.alarmTime =
      scheduledTime instanceof Date ? scheduledTime.getTime() : scheduledTime;
  }

  async deleteAlarm(): Promise<void> {
    this.alarmTime = null;
  }
}

export class MockDurableObjectState {
  readonly storage = new MockDurableObjectStorage();
  readonly id: DurableObjectId;

  constructor(name: string) {
    this.id = {
      toString: () => name,
      equals: (other: DurableObjectId) => other.toString() === name,
      name,
    } as DurableObjectId;
  }

  blockConcurrencyWhile<T>(cb: () => Promise<T>): Promise<T> {
    return cb();
  }

  waitUntil(_promise: Promise<unknown>): void {
    // no-op in tests
  }
}

export interface ManagedDOInstance<T> {
  instance: T;
  state: MockDurableObjectState;
}

export class MockDurableObjectNamespace<
  T extends { fetch(req: Request): Promise<Response>; alarm?: () => Promise<void> },
> {
  readonly instances = new Map<string, ManagedDOInstance<T>>();
  private readonly factory: (state: MockDurableObjectState) => T;

  constructor(factory: (state: MockDurableObjectState) => T) {
    this.factory = factory;
  }

  idFromName(name: string): DurableObjectId {
    return {
      toString: () => name,
      equals: (other: DurableObjectId) => other.toString() === name,
      name,
    } as DurableObjectId;
  }

  get(id: DurableObjectId): DurableObjectStub {
    const name = id.toString();
    let entry = this.instances.get(name);
    if (!entry) {
      const state = new MockDurableObjectState(name);
      entry = { state, instance: this.factory(state) };
      this.instances.set(name, entry);
    }

    const managed = entry;
    return {
      id,
      name,
      fetch: (input: RequestInfo | URL, init?: RequestInit) => {
        const reqInit =
          init && init.body instanceof ReadableStream
            ? ({ ...init, duplex: "half" } as RequestInit)
            : init;
        const req =
          input instanceof Request ? input : new Request(input.toString(), reqInit);
        return managed.instance.fetch(req);
      },
    } as unknown as DurableObjectStub;
  }

  getInstance(name: string): ManagedDOInstance<T> | undefined {
    return this.instances.get(name);
  }
}

/**
 * In-memory Edge Cache mock faithfully consuming Response streams on `put`
 * so stream aborts reject `put` and never cache partial bodies.
 */
export class MockEdgeCache {
  private readonly store = new Map<
    string,
    { status: number; headers: [string, string][]; body: Uint8Array }
  >();

  async match(request: RequestInfo | URL): Promise<Response | undefined> {
    const key = request instanceof Request ? request.url : request.toString();
    const entry = this.store.get(key);
    if (!entry) return undefined;
    return new Response(entry.body.slice(), {
      status: entry.status,
      headers: entry.headers,
    });
  }

  async put(request: RequestInfo | URL, response: Response): Promise<void> {
    const key = request instanceof Request ? request.url : request.toString();
    const buf = new Uint8Array(await response.arrayBuffer());
    const headers: [string, string][] = [];
    response.headers.forEach((v, k) => headers.push([k, v]));
    this.store.set(key, { status: response.status, headers, body: buf });
  }

  size(): number {
    return this.store.size;
  }
}

/**
 * Generates a real ECDSA P-256 keypair and exports PKCS#8 `.p8` PEM, SPKI, and raw uncompressed point.
 */
export async function generateTestP256KeyPair(): Promise<{
  privateKey: CryptoKey;
  publicKey: CryptoKey;
  pkcs8Pem: string;
  spkiBytes: Uint8Array;
  spkiBase64: string;
  rawPublicKeyPoint: Uint8Array;
  keyIdBase64: string;
}> {
  const keyPair = (await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  )) as CryptoKeyPair;

  const pkcs8Buf = new Uint8Array(
    (await crypto.subtle.exportKey("pkcs8", keyPair.privateKey)) as ArrayBuffer,
  );
  const b64 = base64Encode(pkcs8Buf);
  const lines = b64.match(/.{1,64}/g)?.join("\n") ?? b64;
  const pkcs8Pem = `-----BEGIN PRIVATE KEY-----\n${lines}\n-----END PRIVATE KEY-----`;

  const spkiBytes = new Uint8Array(
    (await crypto.subtle.exportKey("spki", keyPair.publicKey)) as ArrayBuffer,
  );
  const rawPublicKeyPoint = new Uint8Array(
    (await crypto.subtle.exportKey("raw", keyPair.publicKey)) as ArrayBuffer,
  );
  const keyIdBytes = await sha256(rawPublicKeyPoint);

  return {
    privateKey: keyPair.privateKey,
    publicKey: keyPair.publicKey,
    pkcs8Pem,
    spkiBytes,
    spkiBase64: base64Encode(spkiBytes),
    rawPublicKeyPoint,
    keyIdBase64: base64Encode(keyIdBytes),
  };
}

// --- Minimal DER & CBOR encoders for building genuine Apple App Attest test fixtures ---

function concatBytes(...arrays: Uint8Array[]): Uint8Array {
  const total = arrays.reduce((sum, a) => sum + a.length, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const a of arrays) {
    out.set(a, offset);
    offset += a.length;
  }
  return out;
}

function derLen(length: number): Uint8Array {
  if (length < 0x80) return new Uint8Array([length]);
  if (length < 0x100) return new Uint8Array([0x81, length]);
  return new Uint8Array([0x82, (length >> 8) & 0xff, length & 0xff]);
}

function derTlv(tag: number, value: Uint8Array): Uint8Array {
  return concatBytes(new Uint8Array([tag]), derLen(value.length), value);
}

function derSeq(...items: Uint8Array[]): Uint8Array {
  return derTlv(0x30, concatBytes(...items));
}

function encodeCborHeader(majorType: number, length: number): Uint8Array {
  const prefix = majorType << 5;
  if (length < 24) return new Uint8Array([prefix | length]);
  if (length < 256) return new Uint8Array([prefix | 24, length]);
  return new Uint8Array([prefix | 25, (length >> 8) & 0xff, length & 0xff]);
}

function cborText(str: string): Uint8Array {
  const b = utf8Encode(str);
  return concatBytes(encodeCborHeader(3, b.length), b);
}

function cborBytes(b: Uint8Array): Uint8Array {
  return concatBytes(encodeCborHeader(2, b.length), b);
}

/** DER-encodes a raw `r || s` ECDSA signature of any curve size. */
function rawToDerEcdsa(raw: Uint8Array): Uint8Array {
  const integer = (part: Uint8Array): Uint8Array => {
    let start = 0;
    while (start < part.length - 1 && part[start] === 0) start++;
    const trimmed = part.subarray(start);
    return derTlv(
      0x02,
      trimmed[0]! & 0x80 ? concatBytes(new Uint8Array([0]), trimmed) : trimmed,
    );
  };
  const half = raw.length / 2;
  return derSeq(integer(raw.subarray(0, half)), integer(raw.subarray(half)));
}

export async function generateTestP384KeyPair(): Promise<{
  privateKey: CryptoKey;
  spkiBytes: Uint8Array;
  spkiBase64: string;
}> {
  const keyPair = (await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-384" },
    true,
    ["sign", "verify"],
  )) as CryptoKeyPair;
  const spkiBytes = new Uint8Array(
    (await crypto.subtle.exportKey("spki", keyPair.publicKey)) as ArrayBuffer,
  );
  return { privateKey: keyPair.privateKey, spkiBytes, spkiBase64: base64Encode(spkiBytes) };
}

/** Builds a CA certificate signed with ecdsa-with-SHA384, like "Apple App Attestation CA 1". */
async function buildSignedIntermediateCert(
  spkiBytes: Uint8Array,
  issuerPrivateKey: CryptoKey,
): Promise<Uint8Array> {
  const sigAlgSeq = derSeq(
    derTlv(0x06, new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03])),
  );
  const tbsCertificate = derSeq(
    derTlv(0xa0, derTlv(0x02, new Uint8Array([0x02]))),
    derTlv(0x02, new Uint8Array([0x02])),
    sigAlgSeq,
    derSeq(),
    derSeq(
      derTlv(0x17, utf8Encode("250101000000Z")),
      derTlv(0x17, utf8Encode("350101000000Z")),
    ),
    derSeq(),
    spkiBytes,
  );
  const rawSig = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-384" },
      issuerPrivateKey,
      tbsCertificate,
    ),
  );
  return derSeq(
    tbsCertificate,
    sigAlgSeq,
    derTlv(0x03, concatBytes(new Uint8Array([0x00]), rawToDerEcdsa(rawSig))),
  );
}

/**
 * Builds a minimal valid DER X.509v3 certificate containing the leaf SPKI and
 * Apple App Attest nonce extension (OID 1.2.840.113635.100.8.2), signed by `issuerPrivateKey`.
 */
async function buildSignedAppAttestLeafCert(params: {
  leafSpkiBytes: Uint8Array;
  issuerPrivateKey: CryptoKey;
  appleNonce: Uint8Array;
}): Promise<Uint8Array> {
  // ecdsa-with-SHA256 OID: 1.2.840.10045.4.3.2
  const sigAlgSeq = derSeq(
    derTlv(0x06, new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])),
  );
  // Apple Nonce Extension: OID 1.2.840.113635.100.8.2 -> OCTET STRING(SEQUENCE([1] OCTET STRING(nonce)))
  const nonceExtValue = derTlv(
    0x04,
    derSeq(derTlv(0xa1, derTlv(0x04, params.appleNonce))),
  );
  const nonceExtension = derSeq(
    derTlv(
      0x06,
      new Uint8Array([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x02]),
    ),
    nonceExtValue,
  );
  const extensionsField = derTlv(0xa3, derSeq(nonceExtension));

  const version = derTlv(0xa0, derTlv(0x02, new Uint8Array([0x02]))); // v3
  const serial = derTlv(0x02, new Uint8Array([0x01]));
  const emptyName = derSeq();
  const validity = derSeq(
    derTlv(0x17, utf8Encode("250101000000Z")),
    derTlv(0x17, utf8Encode("350101000000Z")),
  );

  const tbsCertificate = derSeq(
    version,
    serial,
    sigAlgSeq,
    emptyName, // issuer
    validity,
    emptyName, // subject
    params.leafSpkiBytes,
    extensionsField,
  );

  const rawSig = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      params.issuerPrivateKey,
      tbsCertificate,
    ),
  );
  const derSig = rawToDerEcdsa(rawSig);
  const sigBitString = derTlv(0x03, concatBytes(new Uint8Array([0x00]), derSig));

  return derSeq(tbsCertificate, sigAlgSeq, sigBitString);
}

/**
 * Generates a full Apple App Attest CBOR attestation object (`fmt: "apple-appattest"`)
 * verifiable by `verifyAppAttestAttestation` using a test Root CA keypair.
 */
export async function createAppAttestAttestationBase64(params: {
  leafKeyPair: Awaited<ReturnType<typeof generateTestP256KeyPair>>;
  rootCaPrivateKey: CryptoKey;
  /** When set, the leaf is issued by this CA and x5c is [leaf, intermediate], as Apple sends. */
  intermediate?: { privateKey: CryptoKey; spkiBytes: Uint8Array };
  appId: string;
  challenge: string;
  environment?: "production" | "development";
}): Promise<string> {
  const rpIdHash = await sha256(utf8Encode(params.appId));
  const flags = new Uint8Array([0x40]); // AT flag
  const signCount = new Uint8Array(4); // 0
  const aaguid = utf8Encode(
    params.environment === "development"
      ? "appattestdevelop"
      : "appattest\0\0\0\0\0\0\0",
  );
  const credId = await sha256(params.leafKeyPair.rawPublicKeyPoint);
  const credIdLen = new Uint8Array([(credId.length >> 8) & 0xff, credId.length & 0xff]);
  const authData = concatBytes(rpIdHash, flags, signCount, aaguid, credIdLen, credId);

  const clientDataHash = await sha256(utf8Encode(params.challenge));
  const appleNonce = await sha256(concatBytes(authData, clientDataHash));

  const leafCert = await buildSignedAppAttestLeafCert({
    leafSpkiBytes: params.leafKeyPair.spkiBytes,
    issuerPrivateKey: params.intermediate?.privateKey ?? params.rootCaPrivateKey,
    appleNonce,
  });

  const x5c = [leafCert];
  if (params.intermediate) {
    x5c.push(
      await buildSignedIntermediateCert(
        params.intermediate.spkiBytes,
        params.rootCaPrivateKey,
      ),
    );
  }

  // CBOR map: { fmt: "apple-appattest", attStmt: { x5c }, authData }
  const attStmtCbor = concatBytes(
    encodeCborHeader(5, 1),
    cborText("x5c"),
    encodeCborHeader(4, x5c.length),
    ...x5c.map(cborBytes),
  );

  const attestationCbor = concatBytes(
    encodeCborHeader(5, 3),
    cborText("fmt"),
    cborText("apple-appattest"),
    cborText("attStmt"),
    attStmtCbor,
    cborText("authData"),
    cborBytes(authData),
  );

  return base64Encode(attestationCbor);
}

export async function createAppAttestAssertionBase64(params: {
  privateKey: CryptoKey;
  appId: string;
  counter: number;
  clientDataBytes: Uint8Array;
}): Promise<string> {
  const rpIdHash = await sha256(utf8Encode(params.appId));
  const authData = new Uint8Array(37);
  authData.set(rpIdHash, 0);
  authData[32] = 0x01; // flags
  new DataView(authData.buffer).setUint32(33, params.counter, false);

  const clientDataHash = await sha256(params.clientDataBytes);
  const nonce = await sha256(concatBytes(authData, clientDataHash));

  const rawSig = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      params.privateKey,
      nonce,
    ),
  );
  const derSig = rawToDerEcdsaP256(rawSig);

  const cbor = concatBytes(
    encodeCborHeader(5, 2),
    cborText("authenticatorData"),
    cborBytes(authData),
    cborText("signature"),
    cborBytes(derSig),
  );

  return base64Encode(cbor);
}

export function createTestEnv(params: {
  apnsPrivateKeyPem: string;
  fetchFn?: typeof fetch;
  nowFn?: () => number;
  overrides?: Partial<Env>;
}): {
  env: Env;
  pushChannels: MockDurableObjectNamespace<PushChannelDO>;
  apnsTokens: MockDurableObjectNamespace<ApnsTokenDO>;
} {
  resetIsolateJwtCache();
  const nowFn = params.nowFn ?? (() => Date.now());

  const env = {
    FASTERMAIL_MASTER_SECRET: "super-secret-master-key-at-least-32-bytes-long-0123456789",
    FASTERMAIL_APNS_PRIVATE_KEY_P8: params.apnsPrivateKeyPem,
    APNS_KEY_ID: "ABC1234567",
    APNS_TEAM_ID: "TEAM987654",
    APNS_TOPIC: "com.davidsansome.fastermail",
    APP_ATTEST_APP_ID: "TEAM987654.com.davidsansome.fastermail",
    DEV_MODE: "true",
    FASTERMAIL_DEV_ATTEST_BYPASS_SECRET: "local-dev-bypass-secret",
    ...params.overrides,
  } as Env;

  const apnsTokens = new MockDurableObjectNamespace<ApnsTokenDO>(
    (state) =>
      new ApnsTokenDO(state as unknown as DurableObjectState, env, {
        nowSecondsFn: () => Math.floor(nowFn() / 1000),
      }),
  );

  const pushChannels = new MockDurableObjectNamespace<PushChannelDO>(
    (state) =>
      new PushChannelDO(state as unknown as DurableObjectState, env, {
        fetchFn: params.fetchFn,
        nowFn,
        sleepFn: async () => {},
      }),
  );

  env.APNS_TOKEN_DO = apnsTokens as unknown as DurableObjectNamespace;
  env.PUSH_CHANNEL_DO = pushChannels as unknown as DurableObjectNamespace;

  return { env, pushChannels, apnsTokens };
}
