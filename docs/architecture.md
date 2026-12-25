# Architecture & Project Structure

## Module Dependency Graph

Fastermail splits core domain logic into six independently testable local Swift 6 packages under `Packages/`, consumed by two Xcode targets (`Fastermail` and `NotificationService`) plus `FastermailTests`.

```text
                    ┌───────────────────┐
                    │   Fastermail App  │ (SwiftUI + UIKit ThreadList)
                    └─────────┬─────────┘
         ┌──────────┬─────────┼─────────┬──────────┬──────────┐
         ▼          ▼         ▼         ▼          ▼          ▼
   DesignSystem SyncEngine HTMLRendering MIMEParser JMAPClient Storage
                    │                                   ▲         ▲
                    └───────────────────┬───────────────┴─────────┘
                                        │
                    ┌───────────────────┴───────────────────┐
                    │     NotificationService (NSE)         │
                    │  (depends ONLY on JMAPClient,         │
                    │   Storage, SyncEngine — stays tiny!)  │
                    └───────────────────────────────────────┘
```

### Why This Package Split?

- **Fast incremental compilation & `swift test` without Xcode:** Every package builds and runs its full Swift Testing suite via `swift test` on macOS in under 1 second (`HTMLRendering`, `MIMEParser`, `JMAPClient`, `Storage`, `SyncEngine`, `DesignSystem`), enabling rapid iteration without launching an iOS Simulator.
- **Minimal NSE footprint:** iOS imposes a strict ~24 MB memory ceiling on `NotificationService` extensions. By keeping `DesignSystem`, `HTMLRendering`, and `MIMEParser` out of the NSE target dependencies, the extension stays lean and fast.
- **Clear security & concurrency boundaries:** `JMAPClient` owns all network/protocol serialization; `Storage` owns SQLite WAL, Keychain, and disk cache; `SyncEngine` owns sync state machines and outbox reconciliation; `HTMLRendering` owns untrusted HTML parsing/sanitization; `MIMEParser` owns raw RFC 5322 parsing.

---

## Xcode Project & Build Configuration (`project.yml`)

The Xcode project is defined declaratively in [`project.yml`](../project.yml) (generated with XcodeGen `2.46.0+`):

- **Bundle ID:** `com.davidsansome.fastermail` (NSE: `com.davidsansome.fastermail.NotificationService`, Tests: `com.davidsansome.fastermail.tests`)
- **App Group:** `group.com.davidsansome.fastermail` (shared SQLite WAL + attachment disk cache + Keychain access group)
- **Team ID:** `7B2GP77Y4A` (`CODE_SIGN_STYLE: Automatic`)
- **Deployment Target:** `iOS 26.0`, Universal (`TARGETED_DEVICE_FAMILY: "1,2"` for iPhone + iPad; Mac Catalyst and VisionOS explicitly disabled)
- **Swift:** `SWIFT_VERSION: "6.0"`, `SWIFT_STRICT_CONCURRENCY: complete`
- **Source Discovery:** Uses `type: syncedFolder` for `App/`, `App/Extensions/NotificationService/`, and `AppTests/` so adding new Swift files in `App/` or `AppTests/` does not require regenerating `Fastermail.xcodeproj`.
  - **Caveat:** `App/Extensions/**` is excluded from the `Fastermail` app target in `project.yml`. Keep NSE-specific entry code in `App/Extensions/NotificationService/NotificationService.swift` (what the app and the extension share lives in `SyncEngine` or `Storage`, which both link). If adding new files under `App/Extensions/NotificationService/`, re-run `xcodegen generate`.
- **Debug vs. Release Info.plist:**
  - `App/Resources/Info-Debug.plist` enables `NSAllowsLocalNetworking` so debug simulator builds can talk to `http://127.0.0.1:<port>` (`FakeJMAPServer`).
  - `App/Resources/Info.plist` (Release) keeps strict ATS enforced.
- **Entitlements:**
  - `App/Resources/Fastermail.entitlements` (currently `aps-environment: development` for direct Xcode/devicectl installs on physical iPhone).
  - `App/Resources/Fastermail.entitlements.production-template` and `App/Extensions/NotificationService/NotificationService.entitlements.production-template` hold production APNs templates for TestFlight/App Store distribution.

---

## App Shell & Navigation (`App/`)

### Core Infrastructure (`App/Core/`)
- **`AppEnvironment.swift`** (`@MainActor @Observable`): Dependency container owning `AppGroupDatabase`, `SharedKeychain`, `AttachmentDiskCache`, `WebViewPool`, `SyncEngine`, `PushAndBackgroundCoordinator`, `AppSettings`, and `LaunchConfiguration`. Restores credentials from Keychain on cold start and immediately hydrates local data before network sync finishes. It only starts and stops `SyncEngine.startListening`, which owns syncing, live updates and their retries. In extensions: `OutboxFailureReporting.swift` (the banners for what was not sent) and `SeededSession.swift` (the session built from the stored account).
- **`AppRouter.swift`** (`@MainActor @Observable`): Central navigation and sheet coordinator (selected mailbox/smart view/saved search, selected `threadId`, active compose sheet, attachment viewer sheet, settings sheet, `mailto:` URL handling with header-injection sanitization).
- **`AppSettings.swift`**: Persisted user preferences (`trackerBlockingEnabled`, `imageProxyEnabled`, `loadRemoteImagesAutomatically`, `workerBaseURLString` defaulting to `https://fastermail-worker.davidsansome.workers.dev`, `rollingWindowDays`, push toggle, etc.).
- **`CurrentDates.swift`** (`@MainActor @Observable`, `AppEnvironment.dates`): the one place that knows which day it is and how dates are written. Its `display` (`DateDisplay`) formats the dates on screen, in three compact styles that differ on purpose (list, conversation, search). It is read again when the day, clock, time zone or locale changes and on returning to the app, without a timer, and is replaced only if dates now read otherwise. Show a date with `environment.dates.display` and don't keep the text: a view that reads it while drawing is drawn again when it changes. No `DateFormatter` in a static, which keeps the old format.
- **`LaunchConfiguration.swift`**: Debug-only CLI argument parser (`-jmapSessionURL`, `-apiToken`, `-imageProxyBaseURL`, `-deviceProxyKey`, `-rollingWindowDays`, `-resetLocalCache`, `-disableAnimations`) used by simulator automation and integration tests.

### Adaptive Navigation (`App/Navigation/`)
- **`RootNavigationView.swift`**: Adaptive `NavigationSplitView` (3-column Sidebar → Thread List → Thread Detail on iPad; crisp pushed stack on iPhone).
  - Hardware keys: `c` compose, `/` search, and for the open conversation `e` archive, `r` / `a` / `f` reply, reply all, forward (to the newest message that isn't a draft), `s` pin. They do nothing while the sidebar drawer is open, or a sheet, alert or popover is up in the same window (`isCovered`, which asks UIKit, as key presses reach the shortcuts under those). Under an open menu the system doesn't deliver them.
- **`App/Core/ConversationActions.swift`**: the one implementation of archiving; the caller says what the mail leaves (`ArchiveSource`). From the list (swipe, bulk) that is the mailbox shown. For the open conversation (toolbar and `e`) it is always the Inbox, wherever the conversation was opened from, and other labels stay; it is offered only while a message is in the Inbox. The list closes the conversation if it is open, the toolbar and `e` only on iPhone. `performMove` records any action that moves messages (archive, move to Trash, spam, not spam) and offers its Undo, which reverses only the labels and keywords the action changed on each message, so later label changes stay, leaves out mail deleted since, and doesn't reopen the conversation.
- **`InitialSyncLoadingView.swift`**: One-off fullscreen loading screen shown *only* on initial sign-in until the first Inbox emails land in SQLite, avoiding the jarring "empty sidebar → empty Inbox → sudden flash of emails" first-load experience. Subsequent cold launches bypass this completely and open straight into cached mail.

### Feature Modules (`App/Features/`)
- **`Onboarding/`**: API token sign-in flow with helpful `LocalizedError` messages and optional custom JMAP session URL for testing.
- **`Sidebar/`**:
  - Account header uses a compact font with `minimumScaleFactor` auto-shrinking (never truncating the email address).
  - **Mailbox ordering matches Fastmail web:** Inbox → All Mail (mapped from JMAP `archive` role) → Drafts → Sent → Trash → Spam (JMAP `junk` role), plus Scheduled (virtual view backed by pending `email_submissions`) and Smart Views (Unread, Pinned, Has Attachments).
  - **Label tree & `isSubscribed` filtering:** Labels are rendered unindented at root level and respect Fastmail's `isSubscribed` property (which reflects hidden labels in Fastmail web). Critically, if a parent label has `isSubscribed == false` (or is collapsed) while a descendant sub-label has `isSubscribed == true`, the ancestor node is preserved in the tree so subscribed sub-labels never disappear (see commit `f89d43d`).
  - Full Label/Folder CRUD (`LabelEditorSheet.swift`) and Saved Searches.
- **`ThreadList/`**:
  - **`ThreadListCollectionViewController.swift`** + **`ThreadListCell.swift`**: UIKit `UICollectionView` with `UICollectionViewDiffableDataSource` wrapped in SwiftUI (`ThreadListView.swift`) for rock-solid 120 Hz scrolling, swiping either way to archive (`ArchiveSwipe.swift`), in-place multi-select checkmark/avatar swaps, 36pt circular sender avatars (using `ThemePalette.labelColor(for:)`), pinned section (`$flagged`), paging (the next local page is a reload of more rows, so a concurrent reload cannot lose it), and automatic scroll-to-top when switching mailboxes/labels.
  - **`ScheduledSubmissionsView.swift`**: Lists pending `FUTURERELEASE` scheduled sends with cancel and reschedule actions (preserving Bcc and alias identity).
- **`ThreadDetail/`**:
  - **`ThreadDetailView.swift`**: Chronological conversation view with stacked zero-gap 1-line collapsed cards, automatic scroll to the first expanded message (offset so collapsed cards remain peeking above), and precomputed `priorMessagesByEmailId` for thread-aware quote collapsing. The view's state and layout are here; the rest is in extensions: `ThreadDetailLoading.swift` (following the database), `ThreadDetailBodies.swift` (asking for missing bodies), `ThreadDetailRendering.swift` (building and updating the document), `ThreadDetailMessageActions.swift` (taps in the document, message menus) and `ThreadDetailToolbar.swift` (toolbar, actions on the thread).
  - **Split Action Hierarchy (matching official Fastmail app):**
    - *Message-level overflow menu* (on each expanded message card header): Reply, Reply All, Forward, Light/Dark mode toggle for that message, and Unsubscribe (when eligible).
    - *Thread-level bottom toolbar* (no top overflow menu): **Labels**, **Delete**, **Archive**, **More** (Move to, Mark unread, Pin/Unpin, Report Spam).
  - **`ThreadHTMLDocumentBuilder.swift`** (its CSS in `ThreadChromeCSS.swift`) & **`ThreadWebView.swift`**: The whole conversation is one HTML document in one `WKWebView`. Each email body is rendered off the main thread by `EmailBodyDocumentBuilder.renderForShadowDOM(_:)` and isolated in its own Shadow DOM; the document also draws the message cards, their details (with the `N trackers blocked` indicator), the attachments, and the `•••` / `••• Hide quoted` toggle.
- **`Compose/`**: Plain-text and Markdown editor with live HTML preview (`MarkdownToEmailHTML`), offline recipient autocomplete from `contacts_cache`, wildcard/alias identity picker (`IdentityPickerRow`), attachment picker, draft autosave, Undo Send toast (JMAP `FUTURERELEASE` `holdFor`), and Scheduled Send (`holdUntil`). New messages, replies and forwards are given the identity's automatic Bcc, and switching From swaps it; a reopened draft keeps its recipients, and a Bcc the user removed is not added again. That Bcc alone neither makes a message worth saving nor counts as a recipient. Compose never changes the From address by itself (`setSender`, `identitiesChanged`): it follows the stored identities while open, and if the chosen one is gone, also from a reopened draft, another takes over only if it sends as the same address, under the name already shown. Otherwise the row keeps the old address, says that it can't be used once the server has confirmed it, and Send waits for another choice. A draft without a sender shows the default one. `ComposeViewModel.swift` has the state; the rest is in extensions: `ComposeLoading.swift`, `ComposeOriginals.swift` (filling in a reply, forward or draft), `ComposeQuoting.swift`, `ComposeIdentities.swift`, `ComposeRecipients.swift`, `ComposeAttachments.swift`, `ComposeDraftSaving.swift` and `ComposeSending.swift`.
- **`Search/`**: Hybrid local FTS5 + remote JMAP search with operator chips (`from:`, `to:`, `subject:`, `in:`, `has:attachment`, `is:unread`, `is:pinned`), highlighted snippets, search history, and Save Search.
- **`Attachments/`**: Read-only `PDFAttachmentView` (PDFKit with live text search), `QuickLookAttachmentView` (`.doc`/`.docx`/`.xls`/`.xlsx`), `ImageAttachmentView` (zoomable + animated GIF support), `HTMLAttachmentView`, and recursive `EMLPopupView` (parses `.eml` offline with `MIMEParser`, unified `ScrollView` so header scrolls cleanly with body, supports nested `.eml` attachments).
- **`Settings/`**: Sync window, tracker blocking, image proxy, dark mode, push diagnostics (`GET /push/status/:channelId`), cache size stats & purge, and clean sign-out (unregisters push subscriptions and Worker channel *before* wiping Keychain).

---

## Design System (`Packages/DesignSystem`)

- **`ThemePalette.swift`** is the **single source of truth** for every color in the app (light + dark adaptive semantic tokens, 8-color deterministic label/avatar palette via `ThemePalette.labelColor(for:)`, and raw `ColorToken` hex values shared with `DarkModeStyler`).
- **`Typography.swift`** and **`DesignMetrics.swift`** define Dynamic Type-aware text styles, spacing, corner radii, and hairline metrics.
- Reusable UI components (`AttachmentChipView`, `LabelPillView`, `TrackerBlockedPillView`, `UndoToastView`, `StatusIndicators`, `MailboxStateViews`, `ThemePreviewView`) live in `Packages/DesignSystem/Sources/DesignSystem/Components/`.

---

## JMAP Protocol Details (`Packages/JMAPClient`)

Implements RFC 8620 (JMAP Core), RFC 8621 (JMAP Mail & Submission), and RFC 9610 (JMAP Contacts, optional capability check):

- **Direct Fastmail Session URL:** `JMAPClientConfiguration.defaultFastmailSessionURL` points directly to `https://api.fastmail.com/jmap/session`. Fastmail's `/.well-known/jmap` returns a `302` redirect to `/jmap/session`, and `URLSession` strips `Authorization` headers across HTTP redirects by default. As defense-in-depth, `JMAPClient` also installs `SameOriginAuthRedirectDelegate`, which re-attaches `Authorization` strictly on same-origin (`scheme` + `host` + `port`) HTTPS redirects (never cross-origin).
- **Batched RPC & Result References:** Supports `#resultReference` back-references and `#creationId` placeholders inside a single HTTP POST `/jmap` round-trip, plus server limit chunking (`maxObjectsInGet`, `maxCallsInRequest`).
- **Auto-Detected Labels vs. Folders Mode:** Inspects `Email/get` / `Mailbox` capabilities and structures (`mailboxIds` multi-membership) to support both Fastmail's Labels mode and Folders mode cleanly.
- **JMAP Limitations (Explicitly Not Hacked Around):**
  - *Snoozing* is not part of JMAP (Fastmail web implements it outside standard JMAP) → intentionally omitted.
  - *Saved Searches in Fastmail web* (like web's "All email" saved search) are not exposed over JMAP → Fastermail manages its own local `saved_searches` table.
  - *Hidden Spam mailbox* — Fastmail exposes `isSubscribed` on mailboxes (which hides unsubscribed user labels in our sidebar); standard system roles remain accessible.
- **Realtime & Transfers:** `JMAPEventSource` consumes JMAP SSE `StateChange` streams with jittered exponential backoff and reports connection changes; `JMAPBlobTransfer` handles streaming uploads (`/upload`) and downloads to a file (`/download`).
