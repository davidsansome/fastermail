# Push Notifications & Cloudflare Worker

Fastermail delivers rich, real-time push notifications and safe remote image/unsubscribe proxying via a lightweight Cloudflare Worker (`cloud/fastermail-worker/`, deployed at `https://fastermail-worker.davidsansome.workers.dev`) paired with an iOS Notification Service Extension (`App/Extensions/NotificationService/`).

---

## Security Model

The Worker is trusted with the user's **Fastmail token**, which it needs for the Inbox check below. It never reads or stores mail:

- **The token** is sent by the app in `POST /push/register` (`fastmail: { accountId, token }`). `PushChannelDO` stores it AES-GCM encrypted, with a key derived from `FASTERMAIL_MASTER_SECRET` and bound to the channel. It is never logged or returned, and is only ever sent to `https://api.fastmail.com/jmap/api/`.
- **Deletion:** the token is deleted with its channel, when the user signs out, turns notifications off, or APNs reports the app as uninstalled. If the phone is offline at sign-out the Worker cannot be told, so its encrypted copy stays; revoking the token in Fastmail makes it useless.
- **Never stores** email content, sender/subject metadata, or RFC 8291 private/auth decryption keys, and never requests the first two.
- Fastmail pushes JMAP WebPush notifications (RFC 8291 `aes128gcm` encrypted `StateChange` / `PushVerification` payloads) to the Worker's unguessable per-device webhook URLs.
- The Worker forwards the **opaque ciphertext** directly inside the APNs payload (`userInfo`). Only Fastermail's on-device Notification Service Extension (NSE) holds the RFC 8291 P-256 private key + auth secret in the App Group Keychain to decrypt it.
- Per-device proxy HMAC keys are derived statelessly via `deviceKey = HMAC-SHA256(FASTERMAIL_MASTER_SECRET, deviceId)` — zero database lookup on `/img` or `/unsub` requests.

---

## Cloudflare Worker Architecture (`cloud/fastermail-worker/`)

### Durable Objects (SQLite-backed v1 migrations)
1. **`PushChannelDO` (`src/pushChannelDO.ts`)** — keyed by a 192-bit high-entropy `channelId`:
   - Stores APNs device token, runtime-derived `apnsEnvironment` (`production` | `sandbox`), channel verification state (`pendingVerification` → `active`), alert rate-limit counters, trailing-edge sync coalescing state, and APNs health/backoff metadata.
   - **Two-step verification:** While `pendingVerification`, incoming Fastmail `PushVerification` ciphertexts are buffered in the DO without alerting APNs. The iOS app polls `GET /push/verification/:channelId`, decrypts the `verificationCode` on-device, completes `PushSubscription/set` with Fastmail, and calls `POST /push/activate` to activate live APNs delivery and purge buffered payloads.
   - **Alert webhook (`POST /push/alert/:channelId`):** Sends `apns-push-type: alert`, `apns-priority: 10`, `mutable-content: 1` (waking the NSE) with a 10/min rate cap and payload size cap (returns `413` on oversized bodies). Skipped when the Inbox check says the mail is not in the Inbox.
   - **Sync webhook (`POST /push/sync/:channelId`):** Sends silent background pushes (`apns-push-type: background`, `apns-priority: 5`, `content-available: 1`) coalesced via Durable Object `alarm()` to **at most 1 push per 2 minutes** per channel without ever dropping the final trailing update.
   - **APNs feedback handling:** Automatically deletes channel state on APNs `410 Unregistered` / `BadDeviceToken` and backs off exponentially on `429`.
2. **`ApnsTokenDO` (`src/apnsTokenDO.ts`)** — global singleton (`"singleton"`):
   - Imports Apple's PKCS#8 `.p8` key (`FASTERMAIL_APNS_PRIVATE_KEY_P8`) via WebCrypto, signs `ES256` APNs provider JWTs (`kid: APNS_KEY_ID`, `iss: APNS_TEAM_ID`), and caches the token for **30 minutes** across all Worker isolates so APNs `429 TooManyProviderTokenUpdates` is never triggered.

### Inbox Check (`src/inboxCheck.ts`)
Fastmail pushes `EmailDelivery` for every delivery, including mail that rules archive and spam. Without Apple's notification-filtering entitlement the NSE cannot drop a notification, so it would show "Mailbox updated" for those. The Worker therefore checks before it alerts:

1. `POST /push/activate` records the account's current JMAP Email state.
2. Each alert webhook asks Fastmail for the emails created since that state (`Email/changes` + `Email/get` with only `mailboxIds` and `keywords`) and advances the state.
3. `shouldAlert` forwards the alert if any of them is in the Inbox. Per-label notification rules would go there.

- **When in doubt, it forwards:** Fastmail errors, a 5-second timeout, a missing token or mail it cannot find all lead to an alert.
- **One alert per batch:** when several pushes arrive together, the first check finds all their mail, and the NSE announces every new message from that one alert (see [Announcing New Mail](#announcing-new-mail)).
- **Failed alerts are owed:** if APNs or the rate cap stops an alert for Inbox mail, the next alert goes out whatever it is about.
- **Handover:** the app keeps a hash of the credentials it registered with and re-registers when they change, on launch or background renewal.

### Apple App Attest Authentication (`src/appAttest.ts`, `AppAttestProvider.swift`)
Control endpoints (`/push/register`, `/push/proxy-key`, `/push/verification/:channelId`, `/push/activate`, `/push/status/:channelId`, `DELETE /push/channel/:channelId`) require **Apple App Attest** (`DCAppAttestService`):
1. App fetches a single-use 5-minute server challenge from `POST /push/attest/challenge`.
2. App generates/attests a hardware-backed key and submits the CBOR attestation object to `POST /push/attest`.
3. Worker verifies the x5c certificate chain against the official **Apple App Attestation Root CA SPKI** (`APP_ATTEST_ROOT_CA_SPKI_BASE64` in `wrangler.toml`), Apple nonce OID, AAGUID, `APP_ATTEST_APP_ID` (`7B2GP77Y4A.com.davidsansome.fastermail`), and `keyId == SHA256(pubKey)`, binding a server-derived `deviceId`.
4. Subsequent control requests sign assertions with that attested key. On app reinstall (Keychain persisted vs. fresh App Attest state), `PushSubscriptionManager` handles clean re-attestation automatically (`dd88f17`).
5. **Dev bypass:** Only active when `DEV_MODE = "true"` **and** `FASTERMAIL_DEV_ATTEST_BYPASS_SECRET` is set. The deployed Worker has no such secret, so the bypass is off.

### Image Proxy Key Without Push (`POST /push/proxy-key`)
The proxy must not depend on notifications, so an attested device can ask for its key alone: body `{ deviceId? }`, response `{ deviceId, deviceKey }`, with no channel, APNs token or storage. It has the same App Attest authentication, per-IP and per-device rate limits (shared with registration) and revocation list as `/push/register`, and in App Attest mode only ever answers for the server-derived `deviceId` (`403` for any other).

The app (`PushAndBackgroundCoordinator.fetchProxyKeyIfNeeded`) asks when the proxy is on and it has no usable key: on activating an account, turning the setting on, coming back online or returning to the foreground; never per message.
- Transient failures back off from 30 s, doubling to 1 hour.
- `404` (a Worker deployed before this route) or no App Attest (Simulator) waits 6 hours, remembered across launches.
- It takes turns with push registration, because the Worker rejects assertions that arrive out of order.
- Sign-out cancels it and any registration, and awaits both before wiping the Keychain. None starts while the channel is being deleted.

The key and the `deviceId` it was issued for are one Keychain item (`WorkerProxyKey`), and proxy URLs are signed with that pair. Registration stores the same item. A key stored by an earlier build is paired with `workerDeviceId` on first read, including just before a re-attestation forgets that id.

### Diagnosing Push Failures
- **On the phone:** Settings → Notifications shows the registration status and the last error.
- **On the Worker:** `npx wrangler tail` prints one line per `/push/*` request with its status and error (channel IDs are redacted). For alerts, `inboxCheck` gives the result: `inbox`, `owed`, `notInbox` or `alreadyChecked`; anything else means it forwarded without an answer.
- **JMAP `alreadyExists`:** Fastmail allows one live `PushSubscription` per `deviceClientId`, so the alert and sync subscriptions each use their own ID, unique to each registration attempt.
- **App Attest chain:** Apple signs the P-256 leaf with SHA-256 using a **P-384** intermediate key, so a certificate's signature hash never implies the issuer's curve. `test/appAttest.test.ts` covers this chain shape.

### Safe Image Proxy & Unsubscribe Proxy (`src/imageProxy.ts`, `src/unsubProxy.ts`, `src/ssrf.ts`)
- The app never contacts a sender directly while "Safe Image Proxy" is on and no key is available; see [`rendering-and-security.md`](rendering-and-security.md#when-the-proxy-is-unavailable).
- **`GET /img?did=&u=&exp=&sig=`**:
  - Verifies `HMAC-SHA256(deviceKey, "v1|" + u + "|" + exp)` (canonical 43-char unpadded base64url; 64-char hex fallback) and `now <= exp <= now + 14 days`.
  - **SSRF protection (`ssrf.ts`):** Blocks private/loopback/link-local/CGNAT/IPv6-mapped IP ranges, non-HTTP(S) schemes, credentials in URLs, redirect loops, and self-requests to `WORKER_HOSTNAMES`.
  - Serves **raster images only** (rejecting SVG/HTML/JS), going by the data itself because senders often mislabel images. Passes on a 404 as a 404 and reports other upstream failures as 502.
  - Allows each device 1,000 uncached images a minute. Cached images don't count.
  - Streams with a **10 MB cap**, strips upstream cookies/tracking headers, and caches in Cloudflare `caches.default`.
- **`GET /icon?did=&u=&exp=&sig=`** (`src/siteIcon.ts`):
  - Finds the website icon for an email sender's domain. `u` is the domain, and the signature covers `"v1|icon|" + u + "|" + exp`.
  - Uses the registered domain (`example.com` for `email.example.com`), and refuses personal mail providers such as Gmail.
  - Tries the icons the home page declares, then `/apple-touch-icon.png` and `/favicon.ico`, with the same SSRF checks on every URL and redirect.
  - Caches an icon for a week and a 404 for a day.
- **`POST /unsub`**:
  - Verifies `HMAC-SHA256(deviceKey, "v1|unsub|" + u + "|" + exp)` and SSRF guards, then sends an RFC 8058 `POST` (`List-Unsubscribe=One-Click`) on the user's behalf so the user's IP address is never leaked to senders.

---

## iOS Notification Service Extension & Push Lifecycle

### Files
- `App/Extensions/NotificationService/NotificationService.swift` — NSE entry point, with push verification (guards against truncated/forged notifications) and notification formatting. Also compiled into `FastermailTests`, which cannot import the extension
- `Packages/SyncEngine/Sources/SyncEngine/RFC8291Crypto.swift` — Pure-Swift CryptoKit RFC 8291 (`aes128gcm`) decryption, and the Keychain names of its keys, for the app and the NSE alike
- `App/Services/PushAndBackground/PushSubscriptionManager.swift` — Manages two-step Worker registration, JMAP `PushSubscription/set` (separate alert + sync subscriptions), cold-launch APNs token rotation, 401 auth retry, rollback on partial failure, and **sign-out cleanup BEFORE wiping Keychain**
- `App/Services/PushAndBackground/NotificationActionHandler.swift` — Enqueues notification quick actions (Archive, Mark Read, Delete) directly into `MutationOutbox`
- `Packages/SyncEngine/Sources/SyncEngine/NSESyncHelper.swift` — Short-deadline JMAP delta fetch inside the NSE

### Critical NSE Safety Mechanisms
1. **RFC 8291 Decryption:** Decrypts the opaque ciphertext from APNs `userInfo` using keys from `SharedKeychain`. Undecryptable/malformed payloads are safely ignored.
2. **Short Delta Sync + Rich Content:** Uses `NSESyncHelper` to fetch the new emails' sender, subject, and preview directly from Fastmail JMAP, stores the mailbox figures asked for in the same request (the badge is the Inbox's, as in the app: see *Mailbox Counts* in [storage-and-sync.md](storage-and-sync.md)), writes to SQLite WAL (only if `PRAGMA user_version == Migrations.currentSchemaVersion`), claims what to announce, posts `com.davidsansome.fastermail.dbDidChange`, and populates the rich `UNMutableNotificationContent`.
3. **DB-Free Fallback:** If SQLite schema version mismatches (e.g. during an app upgrade before main app launches) or DB open fails, `NSESyncHelper` still fetches the email over JMAP and delivers the rich notification without touching SQLite!
4. **`0xdead10cc` Watchdog Protection:** When iOS calls `serviceExtensionTimeWillExpire()`, `NSESyncHelper.handleExpiration()` immediately cancels in-flight work and posts GRDB's `Database.suspendNotification` so SQLite releases all file locks before the OS suspends the extension (preventing `0xdead10cc` termination). Pushes handled at once in one process share this: its databases are suspended exactly when no push with time left is opening or using one. Each push has an `ExtensionOwner`, which exists before its database is opened, so it can expire at any stage. An expiry then only ends its own work, and the last to finish suspends.
5. **Body Preload:** The NSE also downloads the newest email's full body (each body value capped at 256 KB, attachments never downloaded), plus others of the newest five up to 256 KB within a 512 KB budget, skipping mail already announced or stored, and waiting at most 6 seconds before announcing without them, so opening the notification needs no network. Truncated bodies are discarded. A body is stored even when the silent sync push made the main app write the metadata row first.

### Announcing New Mail
The extension asks for up to 30 unread Inbox emails from `lastNotifiedReceivedAt` less 10 minutes, and announces each that `notification_ledger` doesn't record (`NotificationLedger`, `NotificationPlan`).
- The newest becomes the push's own notification. The extension adds up to 4 more itself, oldest first, with the same content, actions, thread grouping and `userInfo`. Any beyond those become one summary ("7 more new messages", or "More new messages" when the fetch was full), which opens the Inbox.
- Added notifications have no sound, and only go to the list when the app is in the foreground (`fmQuiet`). Their identifiers are `mail|<accountId>|<emailId>`.
- A run claims an email before announcing it, so an overlapping run leaves it alone, and records it once posted. A claim lapses after 40 seconds. `lastNotifiedReceivedAt` follows the newest announced email but never passes one still claimed or owed, so whatever was not posted (out of time, or a failure) goes out with the next push. Owed emails are also fetched by id, as newer mail may have pushed them out of the query.
- Mail covered by "More new messages" counts as announced for good: nothing as old as the newest email it stands for is looked at again.
- The extension does not touch the database once iOS has said time is up or the content handler has been called (`NotificationDelivery`, `NSESyncHelper.handleExpiration`). What could not be recorded is recognised at the next push from the notifications still showing (`ShownNotifications`: an email's `emailId`, a summary's `cutoff`).
- There is one summary at a time (`mail-more|<accountId>`); a newer one replaces it.
- The 10-minute reach covers deliveries that become visible out of `receivedAt` order. Mail older than that when it first appears (long delayed or imported) is not announced. Mail already on the phone at the first sync, or at the upgrade that added the ledger, counts as announced. Nothing is announced until the first sync has finished.
- Without the database (schema mismatch, between an update and the app's first launch), only the notifications still showing guard against repeats, so one the user has cleared can come back within the 5-minute window.

### Clearing Notifications for Read Mail
- Reading an email elsewhere changes its `Email` state, so Fastmail calls the sync webhook and the silent push makes the app sync. `DeliveredNotificationCleaner` then removes delivered notifications whose email is `$seen` in SQLite. It also runs whenever the local metrics change, which covers mail read in the app and syncs without a push.
- **Timing is best effort:** the Worker sends at most one silent push per 2 minutes, and iOS may delay or drop them. iOS sends none to an app the user has force-quit, so its notifications stay until it is next opened.

### Opening a Notification
- `NotificationCenterDelegateProxy` must use the completion-handler delegate methods. Swift finishes the `async` versions on a background thread, and UIKit aborts the app when `didReceive` finishes off the main thread.
- The delegate is set in `application(_:didFinishLaunchingWithOptions:)`; any later and iOS drops the tap that launched the app.
- `AppEnvironment.openThreadFromNotification` holds the thread until the stored session is restored, then opens it.

---

## Cloudflare Worker Deployment & Configuration

### Non-Secret Vars (`cloud/fastermail-worker/wrangler.toml`)
- `workers_dev = true` — Required because the Worker is accessed directly at `https://fastermail-worker.davidsansome.workers.dev` (no custom domain).
- `preview_urls = false` — Disables public per-version preview URLs to keep the attack surface minimal.
- `APNS_TOPIC = "com.davidsansome.fastermail"`
- `APNS_KEY_ID = "JW9GB6Y82Q"`
- `APNS_TEAM_ID = "7B2GP77Y4A"`
- `APP_ATTEST_APP_ID = "7B2GP77Y4A.com.davidsansome.fastermail"`
- `APP_ATTEST_ROOT_CA_SPKI_BASE64` — Official Apple App Attestation Root CA SPKI
- `WORKER_HOSTNAMES = "fastermail-worker.davidsansome.workers.dev"`
- `DEV_MODE = "true"` — accepts App Attest keys from development-signed builds (AAGUID `appattestdevelop`). Set to `"false"` only once builds are distributed through TestFlight or the App Store.

### Secrets (Prefixed with `FASTERMAIL_*`!)
All Wrangler secrets are prefixed with `FASTERMAIL_` (`FASTERMAIL_MASTER_SECRET`, `FASTERMAIL_APNS_PRIVATE_KEY_P8`, plus optional `FASTERMAIL_DEV_ATTEST_BYPASS_SECRET`, `FASTERMAIL_APNS_FORWARDER_URL`, `FASTERMAIL_APNS_FORWARDER_AUTH`, `FASTERMAIL_DENIED_DEVICE_IDS`) for clarity in the Cloudflare dashboard.

### Deploying with Wrangler v4 (Node v26 Requirement!)
> **Important Toolchain Gotcha:** `wrangler@4` requires Node.js `v26+` (running on Node `v23.7.0` fails with `createZstdDecompress is not a function`). On macOS with nvm:

```bash
export PATH="$HOME/.nvm/versions/node/v26.15.0/bin:$PATH"
cd cloud/fastermail-worker
npm run typecheck
npm test
npx wrangler deploy
```
