# Architecture & Product Decision Log

This document records **every major product, UX, protocol, and engineering decision** made during Fastermail's design and real-device iteration—along with the concrete **"why"** behind each one—so future agents do not accidentally regress settled choices or re-litigate solved problems.

---

## 1. Product Scope & Fastmail Parity

### Email-Only Scope (No Contacts UI, Calendar, or Non-JMAP Features)
- **Decision:** Implement full email parity with Fastmail web (threading, labels & folders modes, pinning, archive/delete/spam/move, reply/reply-all/forward, Markdown compose, undo/scheduled send, hybrid search, native read-only attachments, recursive `.eml`). Explicitly exclude calendar, full contacts management UI, and Fastmail-proprietary non-JMAP features like Snoozing.
- **Why:** Keeps the app focused, tiny, and 100% standards-compliant on JMAP (RFC 8620/8621/9610). We still optionally read JMAP `ContactCard` (when enabled) + harvest email headers solely to power instant offline compose autocomplete.
- **Real-device JMAP discoveries (never hack around these):**
  - *Snoozing* is not exposed over JMAP → intentionally omitted from Sidebar and Thread Detail toolbar.
  - *Fastmail web's saved "All email" search* is not exposed over JMAP → Fastermail provides its own local `saved_searches` table plus an `All Mail` system mailbox mapped to JMAP's `archive` role.
  - *Hidden user labels in Fastmail web* **are** exposed via JMAP's `Mailbox.isSubscribed` property → Sidebar hides unsubscribed leaf labels while preserving any unsubscribed parent label that has subscribed descendant sub-labels (`f89d43d`).

---

## 2. Offline-First Storage & UI Architecture

### Pre-Projected `thread_mailbox_summaries` + UIKit `UICollectionView` for Thread List
- **Decision:** Back the Thread List with a pre-projected `thread_mailbox_summaries` SQLite table (updated transactionally by `ThreadSummaryProjector`) rendered via UIKit `UICollectionView` + `UICollectionViewDiffableDataSource` (`ThreadListCollectionViewController.swift`), rather than a SwiftUI `List` over live `GROUP BY` queries.
- **Why:** Fastmail inboxes have thousands of threads with multi-label membership and pinned sections. SwiftUI `List` drops frames on large diffable updates and swipe+multiselect transitions; UIKit `UICollectionView` over a single covering-index table delivers smooth 120 Hz scrolling, zero-join cursor pagination, crisp swipe actions, and smooth in-place avatar↔checkmark multi-select transitions (`e9a76e8`).

### Swiping a Thread Always Archives
- **Decision:** Swiping a thread row left or right archives it, with no settings. The row uncovers the icon first; once past it the background turns green with a light haptic, and letting go archives. Further on it uncovers the word "Archive". Views that can't archive (such as Trash) have no swipe. The row collapses as soon as it is off screen, before the archive is saved, and comes back if archiving fails.
- **Why:** This replaces configurable swipe actions, which the user disliked. It uses its own gesture (`ArchiveSwipe.swift`) because `UISwipeActionsConfiguration` can't change color partway, control when the icon and title appear, or archive without a full swipe or a second tap.

### Stable `rowid` Contentless FTS5 (`contentless_delete=1`) + `persistenceConflictPolicy = .abort`
- **Decision:** `emails` uses `rowid INTEGER PRIMARY KEY AUTOINCREMENT` with `UNIQUE(accountId, id)` and forbids `INSERT OR REPLACE` (`persistenceConflictPolicy = .abort`). All upserts use `ON CONFLICT(accountId, id) DO UPDATE`.
- **Why:** Contentless FTS5 (`emails_fts`) avoids duplicating megabytes of email bodies on disk, but relies on `emails.rowid` stability. `INSERT OR REPLACE` deletes and re-inserts a new `rowid`, leaving orphaned FTS entries. Combining `ON CONFLICT DO UPDATE` with an `AFTER DELETE` trigger guarantees FTS5 stays 100% consistent.

### Crash-Safe `MutationOutbox` with `needsReconcile` & `Message-ID` Deduplication
- **Decision:** Persist all mutations in `pending_mutations` with states `queued → inFlight → needsReconcile → acked | failed` and a deterministic `messageIdHeader` on outgoing emails.
- **Why:** Mobile networks routinely drop TCP connections *after* Fastmail commits an `EmailSubmission/set` or `Email/set` but *before* the HTTP response reaches the phone (explicitly tested via `FakeJMAPServer`'s `commitThenDrop` fault hook). Reconciling by `header:Message-ID` guarantees zero duplicate sends.

### Prioritised Body Cache Instead of Fetching on Open
- **Decision:** Download every body in the rolling window ahead of time, visible rows first, and pre-render the threads on screen.
- **Why:** Opening an uncached email always waits for a network round trip, which dominated the delay; rendering is a small part of it. Filtering by `emails.size` left short emails with large attachments permanently uncached, so the cap applies to body text instead.
- **Not done:** Showing the plain-text preview while a body loads, because the text jumps when the formatted body replaces it.

### Inbox, Drafts, Scheduled and Pinned Are Stored Whatever Their Age
- **Decision:** The 90-day window limits only other mail. Old mail that is in these places, or is moved or pinned there from another device, is stored too; the older Inbox and pinned mail fetched unasked is capped, per account at first and per sync afterwards. It is fetched after the window, in the background.
- **Why:** The user expects these lists to be complete. A user who never archives can have thousands of Inbox emails, hence the cap.

### Direct `/jmap/session` URL + `SameOriginAuthRedirectDelegate`
- **Decision:** Default `JMAPClientConfiguration.defaultFastmailSessionURL` to `https://api.fastmail.com/jmap/session` (instead of `/.well-known/jmap`) and attach `SameOriginAuthRedirectDelegate`.
- **Why:** During first real-iPhone login (`e805586`), `https://api.fastmail.com/.well-known/jmap` returned `302 → /jmap/session`, and `URLSession` strips the `Authorization` header on redirects, causing `JMAPError error 0`. Going direct avoids the extra round-trip on every session fetch, and `SameOriginAuthRedirectDelegate` protects custom/self-hosted JMAP servers that still redirect within the same HTTPS origin.

---

### Prepared Threads Instead of a Main-Thread Read
- **Decision:** Opening a thread no longer reads it synchronously on the main thread. It uses content prepared ahead of time, checked against the database without reading bodies, and otherwise loads off the main thread behind the list row's header (see `rendering-and-security.md`).
- **Why:** Reading, hashing and (for small threads) rendering several MB before the first frame stuttered the push animation.
- **Trade-off:** `bodyFetchedAt` has one-second resolution and doesn't change on every body write, so no cheap column says for certain that a body is unchanged. The check compares sizes, and the observation's full read, a moment later, is what guarantees it.

## 3. Design System & Real-Device UX Polish

### Single-File Color System (`ThemePalette.swift`)
- **Decision:** All colors (light/dark surfaces, ink, accents, borders, deterministic 8-color label/avatar tokens, and WebView dark-mode hex values) live strictly in `Packages/DesignSystem/Sources/DesignSystem/ThemePalette.swift`.
- **Why:** Guarantees visual consistency across SwiftUI views, UIKit cells, and injected WebView CSS, and makes global theming adjustments trivial and grep-verifiable.

### Real-Device UX Polish — Round 1 (`f2a3127`..`cd0d35b`)
Driven directly by hands-on iPhone testing against a real Fastmail account:
1. **One-off fullscreen `InitialSyncLoadingView` (`f2a3127`):** Replaced the jarring initial sign-in flash ("empty sidebar → empty Inbox → sudden pop-in") with a dedicated loading view that dismisses as soon as the first Inbox emails land in SQLite. Never shown on subsequent offline cold starts.
2. **Sidebar fidelity (`87b2b84`, `f89d43d`):**
   - Smaller auto-shrinking account header (never truncates email address).
   - Fastmail web mailbox order: Inbox, All Mail (from `archive`), Drafts, Sent, Trash, Spam.
   - Root labels unindented; `isSubscribed` hides unsubscribed leaf labels while keeping ancestor labels that have subscribed sub-labels (fixing the missing `"SC"` parent label!).
3. **Thread List polish (`e9a76e8`):** Added 36pt circular sender avatars (swapping in-place to checkmarks during multi-select) and reset scroll position to top whenever switching mailboxes/labels.
4. **Thread Detail layout & scrolling (`cd0d35b`):**
   - Disabled inner scrolling on `WKWebView` and measured intrinsic document height so even very long emails scroll as part of the unified thread `ScrollView`.
   - Exposed inline non-CID attachments in the attachment strip so real-world attachments aren't hidden.
   - Compact 1-line zero-gap stacked collapsed message cards (`CollapsedMessageStackView`) with 22pt avatar, sender, elided snippet, attachment icon, and date on one line (matching Fastmail web).
   - Opening a thread auto-scrolls to the first expanded message offset slightly so the user can see collapsed messages exist above.
   - Fixed tracker popover corner radius and vertical/horizontal margins.

### Real-Device UX Polish — Round 2 (`db14689`, `c602629`)
1. **`.eml` unified scrolling (`db14689`):** Moved `.eml` header (subject, from, to, date) inside the same `ScrollView` as the body in `EMLPopupView` so the header scrolls naturally with the email instead of staying pinned.
2. **Two-tier action hierarchy matching official Fastmail app (`c602629`):**
   - Removed the top navigation overflow menu completely.
   - **Message-level actions** live in an overflow dropdown on each message card header: Reply, Reply All, Forward, Light/Dark mode toggle, Unsubscribe.
   - **Thread-level actions** live in the bottom toolbar in official order: **Labels**, **Delete**, **Archive**, **More** (Move to, Mark unread, Pin, Report Spam).
   - Moved `N trackers blocked` into the expandable message **Details** drawer and removed the standalone Unsubscribe chip (since Unsubscribe is now in the message header menu).

---

## 4. Quoted Reply Collapsing (`a7b16c0`)

### Trailing-Only (Option A) + Balanced DOM + Thread-Aware Matching
- **Decision:** Build `QuotedTextCollapser` in `Packages/HTMLRendering` on top of `HTMLTokenizer` with a 4-stage trailing-only pipeline, replacing the brittle regex `QuotedTextProcessor`.
- **Why:**
  - Regexes break on nested `<blockquote>`s, `<a href="mailto:">` inside `On … wrote:`, and Outlook's `divRplyFwdMsg`/`border-top` structures.
  - **Option A (trailing-only)** preserves interleaved inline replies and bottom-posted replies, collapsing only trailing quote history into a clean `•••` / `••• Hide quoted` toggle.
  - **Why validated on 100 real Fastmail emails:** Real-world email HTML violates naive assumptions. Auditing all 100/100 real emails uncovered 5 crucial behaviors that synthetic tests alone would have missed: Fastmail's `id="qt"` wraps forwards as well as replies; Exchange places `#appendonsend` *above* signatures; Outlook Word HTML and Samsung Mail wrap quote headers inside `<div>`s whose following siblings hold the quoted body; same-sender multi-line corporate signatures/unsubscribe footers must never trigger early Stage 1 cuts; and Fastmail's `text/plain` omits `>` on wrapped markdown `**` and bare URLs.
  - **DoS Hardening:** Enforced a 256-level DOM nesting cap in `DOMBuilder.build` (tested against 50,000 nested `<div>`s) and strict O(N) text/flag computation so malformed emails can never stack-overflow or stall background threads.

---

## 5. Security, Push & Cloudflare Worker Decisions

### Worker Holds the Fastmail Token to Alert Only for Inbox Mail
- **Decision:** The app hands its Fastmail token to the Worker at push registration. The Worker stores it encrypted and asks Fastmail which mailbox new mail is in before alerting. This replaces the original zero-knowledge design.
- **Why:** Fastmail pushes for every delivery, and an app without Apple's notification-filtering entitlement must show something for each one ("Mailbox updated"). The payload holds only state strings, so decrypting it would not reveal the mailbox. Fastmail does not yet offer the JMAP `emailpush` extension, which could filter by mailbox itself. A separate token for the Worker was rejected because the user should only sign in once.
- **Trade-off:** A compromised Worker could now read mail with the token. The Worker is run by the user and considered trusted.

### Official Apple App Attest Root CA SPKI
- **Decision:** Worker relays opaque RFC 8291 ciphertexts and authenticates control endpoints using Apple `DCAppAttestService` verified against Apple's official App Attestation Root CA SPKI (`dc6e204`).
- **Why:** The payloads stay hidden from Apple, and App Attest blocks unauthenticated abuse of APNs push channels and `/img` / `/unsub` proxy bandwidth.

### `FASTERMAIL_*` Secret Naming, `workers_dev = true`, `preview_urls = false`
- **Decision:** Prefixed all Wrangler secrets with `FASTERMAIL_` (`dc6e204`), explicitly set `workers_dev = true` and `preview_urls = false` (`8352493`), set `WORKER_HOSTNAMES = "fastermail-worker.davidsansome.workers.dev"`, and upgraded to `wrangler@4` (`a0012c2`).
- **Why:** Clear secret scoping in the Cloudflare account, silences Wrangler deployment warnings while keeping the `workers.dev` endpoint live (no custom domain needed), and disables public preview URLs to reduce attack surface.

### XcodeGen `syncedFolder` + `FakeJMAPServer`
- **Decision:** Use XcodeGen `type: syncedFolder` and build a standalone zero-dependency Node TypeScript `FakeJMAPServer` with per-account isolation and fault injection.
- **Why:** Eliminates `.pbxproj` merge conflicts across parallel agents, lets every Swift package and simulator UI flow be tested deterministically offline (including commit-then-drop network faults, `FUTURERELEASE` fake clock, tracker hit assertions, and binary Office/PDF/`.eml` fixtures) without touching a live Fastmail account.
