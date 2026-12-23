# Fastermail Cloudflare Worker (`fastermail-worker`)

Lightweight Cloudflare Worker + Durable Objects service powering push relay, stateless per-device signed image proxying, and RFC 8058 one-click unsubscribe proxying for Fastermail (`com.davidsansome.fastermail`).

## Security Model

- Holds the Fastmail token AES-GCM encrypted and deletes it with the channel. It is used only to check that new mail is in the Inbox before alerting (`src/inboxCheck.ts`).
- **Never stores** email content or RFC 8291 private/auth keys.
- Fastmail JMAP push payloads are relayed strictly as opaque RFC 8291 ciphertexts decrypted only on-device inside Fastermail's Notification Service Extension (NSE).
- Per-device proxy HMAC keys are derived statelessly via `deviceKey = HMAC-SHA256(FASTERMAIL_MASTER_SECRET, deviceId)` — zero database lookup required on `/img` or `/unsub`.

## Durable Objects

- **`PushChannelDO`** (keyed by >=128-bit high-entropy `channelId`):
  - Stores APNs device token, runtime-derived `apnsEnvironment` (`production` | `sandbox`), channel verification state (`pendingVerification` -> `active`), alert rate-limit window, trailing-edge sync coalescing state, and APNs health/backoff metadata.
  - Buffers Fastmail `PushVerification` ciphertexts while `pendingVerification` without alerting APNs.
  - Coalesces silent background pushes via Durable Object `alarm()` to at most 1 push per 2 minutes per channel without ever dropping the final change.
  - Automatically deletes the channel on APNs `410 Unregistered` / `BadDeviceToken` and backs off exponentially on `429`.
- **`ApnsTokenDO`** (global singleton `"singleton"`):
  - Imports Apple's PKCS#8 `.p8` key via WebCrypto, mints `ES256` provider JWTs, and caches them for 30 minutes across all Worker isolates so APNs `429 TooManyProviderTokenUpdates` is never triggered.

## Endpoints

| Method & Path | Auth | Purpose |
| --- | --- | --- |
| `GET /health` | None | Liveness probe |
| `POST /push/attest/challenge` | Per-IP rate limit | Issues single-use 5-min server challenge for one-time App Attest key attestation |
| `POST /push/attest` | Apple App Attest x5c | Verifies `DCAppAttestService` attestation (cert chain, Apple nonce OID, AAGUID, `keyId == SHA256(pubKey)`) and binds a server-derived `deviceId` |
| `POST /push/register` | App Attest (or dev bypass) | Registers APNs token + `apnsEnvironment` + optional `fastmail` credentials using server-stored attested key, returns 192-bit `channelId`, `deviceId`, `alertUrl`, `syncUrl`, and stateless `deviceKey` |
| `GET /push/verification/:channelId` | App Attest | Polls buffered Fastmail `PushVerification` ciphertext while `pendingVerification` |
| `POST /push/activate` | App Attest | Transitions channel to `active` and clears buffered verification payloads |
| `GET /push/status/:channelId` | App Attest | Returns channel health/counters for Settings diagnostics |
| `DELETE /push/channel/:channelId` | App Attest | Deletes channel state and pending alarms |
| `POST /push/alert/:channelId` | Unguessable channel ID | Fastmail alert webhook (`apns-push-type: alert`, `apns-priority: 10`, `mutable-content: 1`, 10/min rate cap), only for Inbox mail |
| `POST /push/sync/:channelId` | Unguessable channel ID | Fastmail sync webhook (`apns-push-type: background`, `apns-priority: 5`, `content-available: 1`, 2-min trailing-edge `alarm()` coalescing) |
| `GET /img?did=&u=&exp=&sig=` | Per-device HMAC (`v1\|u\|exp`) | SSRF-hardened raster-only image proxy with 10 MB streaming cap & `caches.default` |
| `GET /icon?did=&u=&exp=&sig=` | Per-device HMAC (`v1\|icon\|u\|exp`) | Icon of the website at an email sender's domain, for a sender picture. Cached for a week, or a day if there is none (404) |
| `POST /unsub` | Per-device HMAC (`v1\|unsub\|u\|exp`) | SSRF-hardened RFC 8058 one-click unsubscribe proxy (`List-Unsubscribe=One-Click`) |

### Proxy HMAC Signature Format

- `deviceKey` = 32-byte raw output of `HMAC-SHA256(UTF8(FASTERMAIL_MASTER_SECRET), UTF8(deviceId))`, returned as unpadded base64url from `POST /push/register`.
- `u` = unpadded base64url-encoded UTF-8 target URL, or for `/icon` the bare domain.
- `exp` = integer Unix timestamp in seconds (must satisfy `now <= exp <= now + 14 days`).
- `sig` = unpadded base64url (canonical 43 chars; 64-char hex also accepted) of:
  - `/img`: `HMAC-SHA256(deviceKey, "v1|" + u + "|" + exp)`
  - `/icon`: `HMAC-SHA256(deviceKey, "v1|icon|" + u + "|" + exp)`
  - `/unsub`: `HMAC-SHA256(deviceKey, "v1|unsub|" + u + "|" + exp)`

## Configuration & Secrets

Configure non-secret variables in `wrangler.toml` (`[vars]`):

- `APNS_TOPIC` — defaults to `com.davidsansome.fastermail`
- `APNS_KEY_ID` — 10-character Apple APNs Key ID
- `APNS_TEAM_ID` — 10-character Apple Developer Team ID
- `APP_ATTEST_APP_ID` — `<TEAM_ID>.com.davidsansome.fastermail` (required fail-closed whenever `DEV_MODE !== "true"`)
- `APP_ATTEST_ROOT_CA_SPKI_BASE64` — base64 SPKI of the trusted Apple App Attestation Root CA certificate
- `WORKER_HOSTNAMES` — comma-separated list of Worker hostnames for SSRF loop prevention
- `DEV_MODE` — `"false"` in production; set `"true"` only for local `wrangler dev` testing

Configure secrets via `wrangler secret put <NAME>` (or `.dev.vars` locally, never committed):

- `FASTERMAIL_MASTER_SECRET` — >=32-byte random secret for stateless per-device key derivation
- `FASTERMAIL_APNS_PRIVATE_KEY_P8` — PKCS#8 `.p8` PEM private key from Apple Developer portal
- `FASTERMAIL_DEV_ATTEST_BYPASS_SECRET` — optional dev-only bypass secret (honored **only** when `DEV_MODE="true"`, via `X-Dev-Attest-Bypass` header)
- `FASTERMAIL_APNS_FORWARDER_URL` — optional thin HTTP/2 forwarder endpoint fallback for APNs (verify outbound HTTP/2 negotiation to `api.push.apple.com` in staging; set this if your deployment requires an HTTP/2 relay)
- `FASTERMAIL_APNS_FORWARDER_AUTH` — optional auth header value (`X-Forwarder-Auth`) for the forwarder
- `FASTERMAIL_DENIED_DEVICE_IDS` — optional comma-separated list of revoked device IDs

## Development & Testing

```bash
npm install
npm run typecheck
npm test
npm run dev
```
