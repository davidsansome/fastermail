# Fastermail

**Fastermail** is a fast, offline-first native iOS email client for [Fastmail](https://www.fastmail.com/) built on JMAP, designed for iPhone and iPad.

---

## Features

- **Instant Startup & Offline-First** — Opens straight into your inbox without waiting on the network. Actions like archiving, deleting, labeling, and pinning happen immediately—even offline—and sync automatically in the background while new mail is pre-fetched ahead of time.
- **Fastmail Email Parity** — Focused strictly on email, without calendar or contacts clutter:
  - Threaded conversations with compact stacked collapsed messages, auto-scroll to unread replies, and automatic collapsing of quoted reply text (`•••`).
  - Supports both Fastmail's Labels and Folders modes, nested labels (respecting hidden labels from Fastmail web), pinning, Smart Views (Unread, Pinned, Has Attachments), Undo Send, and Scheduled Send.
  - Plain-text and Markdown compose with live preview, alias & wildcard sending addresses, offline recipient autocomplete, and automatic draft saving.
  - Instant offline search combined with server-side Fastmail search (`from:`, `to:`, `in:`, `has:attachment`, `is:unread`, etc.) and Saved Searches.
- **Smooth Native Experience** — Built for iPhone and iPad with swipe to archive, multi-select batch actions, sender avatars, and a multi-column split view on iPad.
- **Built-In Attachment Viewers** — Read PDFs (with text search), view Word and Excel files (`.doc`, `.docx`, `.xls`, `.xlsx`) read-only in-app, zoom into images, and open `.eml` attachments as full email views—even offline.
- **Privacy & Security** — Strips tracking pixels and known email trackers (with a summary in message Details), proxies remote images privately, supports per-message Light/Dark mode, warns on suspicious lookalike links, and supports one-click unsubscribe.
- **Push Notifications** — Real-time encrypted push notifications powered by a lightweight relay that never sees your Fastmail credentials or email contents.

---

## Getting Started

### Requirements

- **Xcode 26+** (targeting iOS 26 on iPhone and iPad)
- A **Fastmail API token** with Mail access, and Contacts access for autocomplete and contact photos (create one in Fastmail under *Settings → Privacy & Security → Integrations → API tokens*)

### Install on Your iPhone or iPad

1. Open `Fastermail.xcodeproj` in Xcode, select your Apple Developer Team under Signing & Capabilities, and connect your device.
2. Build and run the **Fastermail** scheme onto your device. For full speed, first set **Product → Scheme → Edit Scheme → Run → Build Configuration** to **Release**.
3. Paste your Fastmail API token on the sign-in screen to connect directly to Fastmail.

### Try It in the iOS Simulator (Offline Demo Server)

You can test the app without a Fastmail account using the included local fake JMAP server (requires Node.js 22+):

```bash
node --experimental-strip-types Tools/FakeJMAPServer/src/cli.ts --port 8080
```

Then run Fastermail in Xcode with these launch arguments:

```text
-jmapSessionURL http://127.0.0.1:8080/.well-known/jmap -apiToken fake-dev-token
```

### Push Notifications & Image Proxy (Optional)

Push notifications and remote image proxying use the optional Cloudflare Worker in [`cloud/fastermail-worker/`](cloud/fastermail-worker/README.md).

---

## Documentation for Developers & Agents

Detailed technical documentation—including architecture, database & sync internals, HTML rendering security, quoted reply collapsing, push relay setup, testing, and the full design decision log—lives in [`docs/`](docs/README.md):

- [**`docs/README.md`**](docs/README.md) — Engineering overview, repo map, and key invariants
- [**`docs/architecture.md`**](docs/architecture.md) — Module structure, Xcode setup, and JMAP details
- [**`docs/storage-and-sync.md`**](docs/storage-and-sync.md) — Offline storage, delta sync, outbox, and search
- [**`docs/rendering-and-security.md`**](docs/rendering-and-security.md) — HTML sanitization, attachments, and quoted reply collapsing
- [**`docs/push-and-worker.md`**](docs/push-and-worker.md) — Push relay and Notification Service Extension
- [**`docs/decisions.md`**](docs/decisions.md) — Design and product decision log
- [**`docs/testing-and-workflow.md`**](docs/testing-and-workflow.md) — Running tests, simulator workflow, and deployment
