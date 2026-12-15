# Fastermail

**Fastermail** is an ultra-fast, offline-first native iOS 26 (iPhone + iPad) email client for [Fastmail](https://www.fastmail.com/), built on JMAP (RFC 8620 / 8621 / 9610), GRDB SQLite WAL + FTS5, and a zero-knowledge Cloudflare Worker.

It is designed around one rule: **never block the UI on the network.** The app opens directly from local storage, reflects every archive/delete/label/pin action optimistically in milliseconds, pre-fetches mail proactively in the background, and stays fully usable offline.

---

## Highlights

- **Instant Startup & Offline-First Sync** — All mailboxes, threads, bodies, drafts, and attachments live in a shared App Group SQLite WAL database (`group.com.davidsansome.fastermail`) with an offline mutation outbox, delta JMAP syncing (`Email/changes`, `Thread/changes`), real-time SSE `EventSource`, and `BGAppRefreshTask` / `BGProcessingTask` background pre-fetching.
- **Fastmail Email Parity** — Focused strictly on email (no contacts/calendar bloat):
  - Full thread conversations with stacked 1-line collapsed cards, automatic scroll-to-first-unread, and smart **trailing-only quoted reply collapsing** (`•••`) validated across real Gmail, Outlook, Apple Mail, Fastmail, Samsung Mail, and AOL threads.
  - Labels and Folders modes (auto-detected from Fastmail JMAP), nested label trees respecting Fastmail's `isSubscribed` visibility, Pinning (`$flagged`), Smart Views (Unread, Pinned, Has Attachments), and Scheduled Send / Undo Send via JMAP `FUTURERELEASE`.
  - Plain-text and Markdown compose with live preview, wildcard & alias identities, offline recipient autocomplete, and draft autosave.
  - Instant offline FTS5 search combined seamlessly with live server-side JMAP search (`from:`, `to:`, `in:`, `has:attachment`, `is:unread`, etc.) and Saved Searches.
- **120 Hz Thread List & Adaptive iPhone/iPad UI** — UIKit `UICollectionView` diffable data source backed by pre-projected `thread_mailbox_summaries`, 36pt sender avatars, swipe actions, multi-select batch toolbar, and a 3-column `NavigationSplitView` on iPad.
- **Native Read-Only Attachments & Recursive `.eml` Viewer** — In-app PDF viewer with live text search (`PDFKit`), read-only Office document viewer (`.doc`, `.docx`, `.xls`, `.xlsx` via `QLPreviewController`), zoomable images, and a pure-Swift RFC 5322 `MIMEParser` that opens `.eml` attachments recursively in-app—even offline.
- **Defense-in-Depth Privacy & Security** — Hardened pure-Swift HTML tokenizer/sanitizer (`<script>`/`mXSS`/CSS escape stripping), CSP-first sandboxed `WKWebView` pool with JS disabled, spy-pixel & tracker domain stripping (surfaced cleanly in message Details), per-email Dark/Light mode toggle, DKIM-verified RFC 8058 one-click unsubscribe, and anti-phishing link inspection.
- **Zero-Knowledge Push & Safe Image Proxy** — A lightweight Cloudflare Worker + Durable Objects relay forwards Fastmail JMAP WebPush payloads as opaque RFC 8291 ciphertexts decrypted *only* on-device in the Notification Service Extension (the Worker never sees your Fastmail token or email plaintext), plus a stateless HMAC-signed SSRF-hardened image & unsubscribe proxy.

---

## Architecture at a Glance

```
┌────────────────────────────────────────────────────────────────────┐
│  Fastermail iOS 26 App (iPhone + iPad)  +  NotificationService NSE │
│  Swift 6 Strict Concurrency · SwiftUI + UIKit 120Hz Thread List    │
│                                                                    │
│  Local Swift Packages (Packages/):                                 │
│  • DesignSystem   — Single-file semantic color palette & tokens    │
│  • JMAPClient     — RFC 8620/8621/9610 client, blobs, SSE          │
│  • Storage        — App Group GRDB SQLite WAL, FTS5, Keychain      │
│  • SyncEngine     — Delta sync, mutation outbox, hybrid search     │
│  • HTMLRendering  — Sanitizer, tracker strip, dark mode, quotes    │
│  • MIMEParser     — Pure-Swift RFC 5322/2047 parser for .eml       │
└───────────────────────────────┬────────────────────────────────────┘
                                │
        ┌───────────────────────┴────────────────────────┐
        ▼                                                ▼
Fastmail JMAP API                          Cloudflare Worker (Zero-Knowledge)
https://api.fastmail.com/jmap/session      cloud/fastermail-worker/
• Direct API token auth (Keychain)         • App Attest + PushChannelDO / ApnsTokenDO
• JMAP RPC, blob upload/download, SSE      • Opaque RFC 8291 push relay to APNs
                                           • Stateless HMAC /img & /unsub proxy
```

---

## Requirements

- **macOS** with **Xcode 26+** (iOS 26.0 deployment target, Swift 6.0)
- **XcodeGen** (`brew install xcodegen`) — only needed if modifying `project.yml` (the project uses `type: syncedFolder` for `App/`, `App/Extensions/NotificationService/`, and `AppTests/`)
- **Node.js 22+** (for `Tools/FakeJMAPServer`) and **Node.js 26** (for `wrangler@4` in `cloud/fastermail-worker`)
- A **Fastmail API token** with Mail/JMAP scope (create one in Fastmail → *Settings → Privacy & Security → Integrations → API tokens*)

---

## Getting Started

### 1. Run Locally in the iOS Simulator (with Fake JMAP Server)

Start the zero-dependency local fake Fastmail server:

```bash
node --experimental-strip-types Tools/FakeJMAPServer/src/cli.ts --port 8080
```

Open `Fastermail.xcodeproj` in Xcode (or build with `xcodebuild`) and launch the `Fastermail` scheme on an iOS 26 Simulator. Either sign in via the onboarding screen or pass debug launch arguments:

```
-jmapSessionURL http://127.0.0.1:8080/.well-known/jmap -apiToken fake-dev-token
```

### 2. Build & Install on a Physical iPhone

1. Connect your iPhone (with Developer Mode enabled) and ensure your signing team is configured in `project.yml` / Xcode.
2. Build and install:

```bash
xcodebuild build \
  -project Fastermail.xcodeproj \
  -scheme Fastermail \
  -destination "platform=iOS,id=<DEVICE_UDID>" \
  -allowProvisioningUpdates
```

3. Paste your Fastmail API token on the sign-in screen. Fastermail connects directly to `https://api.fastmail.com/jmap/session`.

### 3. Deploy the Push & Image Proxy Worker (Optional)

Push notifications and remote image proxying use the Cloudflare Worker in [`cloud/fastermail-worker/`](cloud/fastermail-worker/README.md):

```bash
cd cloud/fastermail-worker
npm install
npx wrangler secret put FASTERMAIL_MASTER_SECRET
npx wrangler secret put FASTERMAIL_APNS_PRIVATE_KEY_P8
npx wrangler deploy
```

---

## Running Tests

```bash
# 1. All 6 local Swift packages
for pkg in DesignSystem MIMEParser HTMLRendering JMAPClient Storage SyncEngine; do
  (cd "Packages/$pkg" && swift test)
done

# 2. Fake JMAP Server tests
node --experimental-strip-types --test Tools/FakeJMAPServer/test/*.test.ts

# 3. Cloudflare Worker tests (Vitest)
(cd cloud/fastermail-worker && npm test)

# 4. iOS App & NotificationService tests
xcodebuild test \
  -project Fastermail.xcodeproj \
  -scheme Fastermail \
  -destination "platform=iOS Simulator,name=iPhone Air,OS=26.5"
```

---

## Engineering Documentation

Detailed architecture, design decisions, protocols, and workflow guides for contributors and AI coding agents live in [`docs/`](docs/README.md):

- [**`docs/README.md`**](docs/README.md) — Agent onboarding guide, repository map, and non-negotiable invariants
- [**`docs/architecture.md`**](docs/architecture.md) — Module graph, XcodeGen setup, UI shell, DesignSystem, and JMAP protocol choices
- [**`docs/storage-and-sync.md`**](docs/storage-and-sync.md) — SQLite WAL schema v2, FTS5, `thread_mailbox_summaries`, `MutationOutbox`, delta sync, and background fetch
- [**`docs/rendering-and-security.md`**](docs/rendering-and-security.md) — HTML sanitization, `WKWebViewPool`, tracker blocking, attachments, and `QuotedTextCollapser`
- [**`docs/push-and-worker.md`**](docs/push-and-worker.md) — Zero-knowledge Cloudflare Worker, App Attest, RFC 8291 NSE, and APNs deployment
- [**`docs/decisions.md`**](docs/decisions.md) — Architecture & UX Decision Log (every key decision and its *"why"*)
- [**`docs/testing-and-workflow.md`**](docs/testing-and-workflow.md) — Test suites, `FakeJMAPServer` control hooks, isolated iOS Simulator lifecycle, and known pitfalls
