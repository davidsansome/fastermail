import { base64Decode, base64UrlEncode, utf8Encode } from "./crypto.js";
import {
  APNS_JWT_MIN_REFRESH_SECONDS,
  APNS_JWT_ROTATION_SECONDS,
  type Env,
} from "./types.js";

export interface CachedApnsJwt {
  token: string;
  issuedAt: number; // unix seconds
  expiresAt: number; // unix seconds (rotation threshold = issuedAt + 30m)
}

const STORAGE_KEY = "apns_jwt_cache";

/**
 * Strips PEM armor from a PKCS#8 `.p8` key and returns raw DER bytes.
 */
export function pemToPkcs8Der(pem: string): Uint8Array {
  const normalized = pem
    .replace(/\\n/g, "\n")
    .replace(/-----BEGIN PRIVATE KEY-----/g, "")
    .replace(/-----END PRIVATE KEY-----/g, "")
    .replace(/\s+/g, "");
  if (!normalized) {
    throw new Error("Empty APNs PKCS#8 private key");
  }
  return base64Decode(normalized);
}

/**
 * Imports a PKCS#8 ECDSA P-256 private key from `.p8` PEM using WebCrypto.
 */
export async function importApnsPrivateKey(pem: string): Promise<CryptoKey> {
  const der = pemToPkcs8Der(pem);
  return crypto.subtle.importKey(
    "pkcs8",
    der,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
}

/**
 * Mints an Apple Push Notification Service ES256 provider JWT.
 * WebCrypto returns raw 64-byte IEEE P1363 (r || s) signatures, which is the exact
 * format mandated by JWS ES256 (RFC 7518 §3.4).
 */
export async function mintApnsJwt(params: {
  privateKeyPem: string;
  keyId: string;
  teamId: string;
  nowSeconds?: number;
  importedKey?: CryptoKey;
}): Promise<CachedApnsJwt> {
  const { privateKeyPem, keyId, teamId } = params;
  if (!keyId || !teamId) {
    throw new Error("APNS_KEY_ID and APNS_TEAM_ID must be configured");
  }
  const issuedAt = params.nowSeconds ?? Math.floor(Date.now() / 1000);

  const header = base64UrlEncode(
    utf8Encode(JSON.stringify({ alg: "ES256", kid: keyId })),
  );
  const payload = base64UrlEncode(
    utf8Encode(JSON.stringify({ iss: teamId, iat: issuedAt })),
  );
  const signingInput = `${header}.${payload}`;

  const key = params.importedKey ?? (await importApnsPrivateKey(privateKeyPem));
  const signatureBuf = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    utf8Encode(signingInput),
  );
  const signature = base64UrlEncode(new Uint8Array(signatureBuf));

  return {
    token: `${signingInput}.${signature}`,
    issuedAt,
    expiresAt: issuedAt + APNS_JWT_ROTATION_SECONDS,
  };
}

/**
 * Singleton Durable Object that mints and caches the APNs provider ES256 JWT,
 * rotating every 30 minutes so concurrent Worker isolates never trigger APNs
 * `429 TooManyProviderTokenUpdates`.
 */
export class ApnsTokenDO {
  private readonly state: DurableObjectState;
  private readonly env: Env;
  private readonly nowSecondsFn: () => number;
  private cached: CachedApnsJwt | null = null;
  private importedKey: CryptoKey | null = null;
  private inFlightMint: Promise<CachedApnsJwt> | null = null;

  constructor(
    state: DurableObjectState,
    env: Env,
    deps?: { nowSecondsFn?: () => number },
  ) {
    this.state = state;
    this.env = env;
    this.nowSecondsFn = deps?.nowSecondsFn ?? (() => Math.floor(Date.now() / 1000));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/token") {
      try {
        const tokenRecord = await this.getOrMintToken(this.nowSecondsFn());
        return new Response(JSON.stringify(tokenRecord), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      } catch (err) {
        return new Response(
          JSON.stringify({ error: (err as Error).message }),
          { status: 500, headers: { "content-type": "application/json" } },
        );
      }
    }

    if (request.method === "POST" && url.pathname === "/invalidate") {
      const body = (await request.json().catch(() => ({}))) as {
        staleToken?: string;
        force?: boolean;
      };
      const result = await this.invalidateIfAllowed(
        this.nowSecondsFn(),
        body.staleToken,
        Boolean(body.force),
      );
      return new Response(JSON.stringify(result), {
        status: 200,
        headers: { "content-type": "application/json" },
      });
    }

    return new Response(JSON.stringify({ error: "Not found" }), {
      status: 404,
      headers: { "content-type": "application/json" },
    });
  }

  /**
   * Invalidates a stale/rejected JWT on APNs `403 ExpiredProviderToken` / `InvalidProviderToken`.
   * Respects Apple's 20-minute floor unless `force` is true (e.g. `InvalidProviderToken` after key rotation).
   */
  async invalidateIfAllowed(
    nowSeconds = this.nowSecondsFn(),
    staleToken?: string,
    force = false,
  ): Promise<{ invalidated: boolean; token?: CachedApnsJwt }> {
    const current =
      this.cached ?? (await this.state.storage.get<CachedApnsJwt>(STORAGE_KEY));

    // If another caller already rotated to a newer token, just return it without re-minting
    if (current && staleToken && current.token !== staleToken) {
      this.cached = current;
      return { invalidated: false, token: current };
    }

    if (
      current &&
      !force &&
      nowSeconds - current.issuedAt < APNS_JWT_MIN_REFRESH_SECONDS
    ) {
      return { invalidated: false, token: current };
    }

    this.cached = null;
    this.importedKey = null;
    await this.state.storage.delete(STORAGE_KEY);
    const fresh = await this.getOrMintToken(nowSeconds);
    return { invalidated: true, token: fresh };
  }

  async getOrMintToken(nowSeconds = this.nowSecondsFn()): Promise<CachedApnsJwt> {
    if (this.cached && nowSeconds < this.cached.expiresAt) {
      return this.cached;
    }

    // Check durable storage in case the DO just woke up after hibernation/eviction
    if (!this.cached) {
      const stored = await this.state.storage.get<CachedApnsJwt>(STORAGE_KEY);
      if (stored && nowSeconds < stored.expiresAt) {
        this.cached = stored;
        return stored;
      }
    }

    // Deduplicate concurrent mint requests within the singleton DO
    if (!this.inFlightMint) {
      this.inFlightMint = (async () => {
        if (!this.importedKey) {
          this.importedKey = await importApnsPrivateKey(
            this.env.FASTERMAIL_APNS_PRIVATE_KEY_P8,
          );
        }
        const minted = await mintApnsJwt({
          privateKeyPem: this.env.FASTERMAIL_APNS_PRIVATE_KEY_P8,
          keyId: this.env.APNS_KEY_ID,
          teamId: this.env.APNS_TEAM_ID,
          nowSeconds,
          importedKey: this.importedKey,
        });
        this.cached = minted;
        await this.state.storage.put(STORAGE_KEY, minted);
        return minted;
      })().finally(() => {
        this.inFlightMint = null;
      });
    }

    return this.inFlightMint;
  }
}
