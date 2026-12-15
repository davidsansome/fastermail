# Fastermail Engineering Documentation (Agent Onboarding)

Welcome to Fastermail. This `docs/` directory is the canonical engineering reference for contributors and AI coding agents working on this repository. Read this page first to orient yourself, then dive into the relevant subsystem doc before modifying code.

## Project Goals

Fastermail is an alternative native iOS 26 (iPhone + iPad) email client for Fastmail (`com.davidsansome.fastermail`) with five non-negotiable goals:

1. **Instant startup & zero network blocking:** Every screen renders immediately from local SQLite WAL storage; all user mutations are optimistic and persisted via an offline outbox.
2. **Email-only Fastmail parity:** Threading, labels & folders modes, pinning (`$flagged`), archive/delete/spam/move, reply/reply-all/forward, Markdown compose, undo & scheduled send (`FUTURERELEASE`), hybrid offline+remote search, and trailing-only quoted reply collapsing. Non-email features (calendar, full contacts UI) and non-JMAP features (e.g. Fastmail web snoozing) are explicitly out of scope.
3. **Native read-only attachments & recursive `.eml` viewing:** PDF (with search), `.doc`/`.docx`/`.xls`/`.xlsx` (QuickLook read-only), zoomable images, and offline recursive `.eml` popups via a pure-Swift RFC 5322 parser.
4. **Proactive background fetch & zero-knowledge push:** Background pre-fetching (`BGAppRefreshTask`, `BGProcessingTask`) plus a Cloudflare Worker + Durable Objects relay that forwards encrypted RFC 8291 payloads to APNs without ever holding Fastmail tokens or email plaintext.
5. **Defense-in-depth email security:** Pure-Swift HTML tokenization/sanitization (mXSS-hardened, CSP-first, JS-disabled pooled `WKWebView`), tracker stripping, stateless HMAC-signed SSRF-hardened image/unsubscribe proxy, and DKIM-verified RFC 8058 unsubscribe.

## Document Map

| Document | Covers |
| --- | --- |
| [`architecture.md`](architecture.md) | Repo layout, Swift 6 packages & dependency graph, `project.yml` / XcodeGen (`syncedFolder` caveats), `NavigationSplitView` shell, `DesignSystem`, and JMAP protocol specifics |
| [`storage-and-sync.md`](storage-and-sync.md) | App Group GRDB SQLite WAL schema v2 (14 tables), contentless FTS5, `thread_mailbox_summaries`, offline `MutationOutbox`, delta sync, SSE, hybrid search, and background fetch |
| [`rendering-and-security.md`](rendering-and-security.md) | `HTMLRendering` pipeline, `HTMLTokenizer`/`HTMLSanitizer`, `WebViewPool`, `TrackerStripper`, `DarkModeStyler`, DKIM unsubscribe, native attachments, `MIMEParser`, and `QuotedTextCollapser` |
| [`push-and-worker.md`](push-and-worker.md) | Zero-knowledge Cloudflare Worker (`PushChannelDO`, `ApnsTokenDO`), Apple App Attest, stateless proxy HMACs, iOS Notification Service Extension (RFC 8291, `0xdead10cc` safety), and deployment |
| [`decisions.md`](decisions.md) | Architecture & UX Decision Log — every major design choice, real-device polish round, and *why* it was made |
| [`testing-and-workflow.md`](testing-and-workflow.md) | Running all 9 test suites, `FakeJMAPServer` usage & `/__test/*` hooks, ephemeral iOS Simulator lifecycle, physical iPhone builds, and toolchain gotchas |

## Top-Level Repository Map

```text
/Users/david/fastermail/
├── project.yml                         # XcodeGen spec (Swift 6, iOS 26.0, syncedFolder)
├── Fastermail.xcodeproj/               # Generated Xcode project
├── App/                                # Main iOS 26 app + NotificationService extension
│   ├── Core/                           # AppEnvironment, AppRouter, AppSettings, LaunchConfiguration
│   ├── Navigation/                     # RootNavigationView, InitialSyncLoadingView
│   ├── Features/                       # Onboarding, Sidebar, ThreadList, ThreadDetail, Compose, Search, Settings, Attachments
│   ├── Services/PushAndBackground/     # AppAttest, PushSubscriptionManager, RFC8291Crypto, NSEPushPayloadVerifier, BGTasks
│   ├── Extensions/NotificationService/ # NotificationService.swift (NSE target — see syncedFolder note!)
│   └── Resources/                      # Info.plist, Info-Debug.plist, Entitlements, Assets.xcassets
├── AppTests/                           # FastermailTests target (AppShellCoreTests, PushAndNSETests)
├── Packages/                           # 6 local Swift 6 packages (each independently testable via `swift test`)
│   ├── DesignSystem/                   # ThemePalette.swift (ALL colors live here), Typography, DesignMetrics, Components
│   ├── JMAPClient/                     # RFC 8620/8621/9610 JMAP client, blob transfer, SSE EventSource
│   ├── Storage/                        # AppGroupDatabase (GRDB WAL), Migrations (v2), FTS5, SharedKeychain, AttachmentDiskCache
│   ├── SyncEngine/                     # DeltaSyncCoordinator, MutationOutbox, DraftSyncManager, ComposeSubmissionManager, HybridSearch, NSESyncHelper
│   ├── HTMLRendering/                  # HTMLTokenizer, HTMLSanitizer, TrackerStripper, ImageProxyRewriter, DarkModeStyler, QuotedTextCollapser, WebViewPool
│   └── MIMEParser/                     # Pure-Swift RFC 5322/2047/MIME parser for offline .eml & DKIM/Auth-Results parsing
├── Tools/FakeJMAPServer/               # Zero-dependency Node 22+ TypeScript fake JMAP + SSE + proxy server
├── cloud/fastermail-worker/            # Cloudflare Worker + Durable Objects (push relay, /img, /unsub)
└── docs/                               # This documentation
```

## Non-Negotiable Invariants & Gotchas (Read Before Coding)

1. **All colors live in one file:** Never hardcode color literals (`Color(...)`, `UIColor(...)`, hex strings) in feature views or packages. All color tokens live exclusively in `Packages/DesignSystem/Sources/DesignSystem/ThemePalette.swift` (even `DarkModeStyler` receives hex strings derived from `ThemePalette.Tokens`).
2. **Swift 6 strict concurrency:** `SWIFT_STRICT_CONCURRENCY: complete` is enabled project-wide. All cross-actor models must be `Sendable`; HTML rendering and quote collapsing must run off the main actor (`Task.detached`).
3. **Never touch SQLite with `INSERT OR REPLACE` on `emails`:** `emails` uses a stable `rowid INTEGER PRIMARY KEY AUTOINCREMENT` keyed with `UNIQUE(accountId, id)` because `emails_fts` is a contentless FTS5 table indexed by `emails.rowid`. `INSERT OR REPLACE` deletes and re-inserts a new `rowid`, corrupting FTS5. `EmailRecord` enforces `persistenceConflictPolicy = .abort`; always use `ON CONFLICT(accountId, id) DO UPDATE`.
4. **NSE schema version safety:** Whenever you add a SQLite migration in `Packages/Storage/Sources/Storage/Migrations.swift`, you **must** bump `Migrations.currentSchemaVersion` and set `PRAGMA user_version = <N>` in the migration. The Notification Service Extension never runs migrations (to avoid lock contention and `0xdead10cc` crashes) and safely skips DB writes if `user_version` does not match.
5. **`NotificationService` syncedFolder caveat:** `project.yml` uses `type: syncedFolder` for `App/`, `App/Extensions/NotificationService/`, and `AppTests/`. Adding new Swift files to `App/` or `AppTests/` works automatically, **except** if you add a second Swift file inside `App/Extensions/NotificationService/`, verify `project.pbxproj` / re-run `xcodegen generate` so `Fastermail` does not accidentally compile extension files.
6. **Direct Fastmail JMAP session URL:** Always default to `https://api.fastmail.com/jmap/session` (NOT `/.well-known/jmap`, which returns a `302` redirect that causes `URLSession` to strip the `Authorization` header unless handled by `SameOriginAuthRedirectDelegate`). Both are now in place as belt-and-suspenders.
7. **Always clean up ephemeral iOS Simulators:** Whenever you spin up an iOS Simulator for testing or UI verification, create an isolated ephemeral simulator (`xcrun simctl create "Fastermail-<task>" ...`) and **always shut down and delete it** (`xcrun simctl shutdown` + `xcrun simctl delete`) before finishing.
8. **Never commit real user emails or API tokens:** Any real-account evaluation scripts or corpora must live strictly outside the repo (e.g., conversation scratch directory) and be deleted afterward; unit tests must use 100% synthetic/anonymized fixtures.
