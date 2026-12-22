# Storage, Sync Engine, Outbox & Offline Search

Fastermail's core performance invariant is that **the UI reads exclusively from SQLite via GRDB `ValueObservation` and never awaits network calls**. All network activity happens asynchronously inside `SyncEngine` actors and writes into the shared App Group SQLite WAL database.

---

## Shared SQLite WAL Database (`Packages/Storage`)

- **Location:** App Group container `group.com.davidsansome.fastermail` → `fastermail.sqlite` (configured in `AppGroupDatabase.swift` + `StorageConstants.swift`).
- **Concurrency Mode:** GRDB `DatabasePool` with SQLite **WAL mode** (`journal_mode = WAL`) so the main app and Notification Service Extension (NSE) can read concurrently and write safely without blocking UI reads.
- **Multi-Account Scoping:** Every table is strictly partitioned by `accountId` in its primary/unique keys so multiple accounts never collide and sign-out cleanup is exact.
- **Schema Versioning (`Migrations.currentSchemaVersion = 6`):**
  - Every migration explicitly sets `PRAGMA user_version`.
  - **Why:** The NSE opens the shared database **without** running migrations (preventing migration lock contention and `0xdead10cc` watchdog crashes). Before writing, the NSE checks `PRAGMA user_version == Migrations.currentSchemaVersion`; on mismatch it skips DB writes and falls back to its DB-free notification fetch path.

### Schema Tables (v6 — 16 Tables)

| # | Table | Purpose & Key Invariants |
| --- | --- | --- |
| 1 | `accounts` | Account metadata, JMAP endpoints, capabilities/limits JSON, `mailboxMode` (`labels` \| `folders`), `lastFullSyncAt`, `lastSuccessfulNSEWriteAt`, `lastNotifiedReceivedAt` (v2) |
| 2 | `sync_states` | Per-`(accountId, dataType)` JMAP state tokens (`Mailbox`, `Thread`, `Email`, `EmailSubmission`, `Identity`) + `oldestEagerSyncDate`; also the `OlderEmail` and `ThreadSweep` markers |
| 3 | `mailboxes` | JMAP mailboxes/labels, `parentId`, `role`, `sortOrder`, counts, `localColor`, `isSubscribed` |
| 4 | `emails` | Full email metadata + bodies (`textBody`, `htmlBody`, `plainTextExtracted`), attachments/inline parts JSON, `inReplyToJson` & `referencesJson` (v2), `listUnsubscribeJson`, `listUnsubscribePost`, `dkimPass`, `bodyFetched`, `needsFtsIndex`. Uses **`rowid INTEGER PRIMARY KEY AUTOINCREMENT` + `UNIQUE(accountId, id)`** so `ON CONFLICT DO UPDATE` preserves `rowid` stability for FTS5! |
| 5 | `email_mailboxes` | Many-to-many join `(accountId, emailId, mailboxId, receivedAt)` for fast mailbox membership queries |
| 6 | `thread_mailbox_summaries` | **Pre-projected UI read model** keyed by `(accountId, mailboxId, threadId)` (including virtual `smart:unread`, `smart:pinned`, `smart:attachments` mailboxes!). Indexed on `(accountId, mailboxId, isPinned DESC, latestReceivedAt DESC, threadId DESC)` for O(1) keyset pagination and 120 Hz list rendering |
| 7 | `emails_fts` | Contentless FTS5 virtual table (`content=''`, `contentless_delete=1`, `unicode61 remove_diacritics 2`) keyed by `emails.rowid`, with an `AFTER DELETE ON emails` trigger so deleted emails are always purged from the index |
| 8 | `identities` | JMAP `Identity` records (including wildcard `*@domain` identities, `replyTo`, `bcc`, text/HTML signatures) |
| 9 | `contacts_cache` | Locally harvested + JMAP Contacts (`ContactCard`) recipient cache ranked by `(frequency DESC, lastUsedAt DESC)` for instant offline compose autocomplete |
| 10 | `email_submissions` | Tracks `EmailSubmission` records (`sendAt`, `undoStatus`: `pending` / `final` / `canceled`, `deliveryStatusJson`) powering the Scheduled view and Undo Send |
| 11 | `local_drafts` | Offline-first drafts keyed by `clientId` with optional `serverEmailId`, `fromEmail` (v2), `bodyMarkdown`, `bodyHtml`, attachments, and `scheduledSendAt` |
| 12 | `id_mappings` | Maps offline `clientId`s to server-assigned IDs (`Email`, `Mailbox`, `EmailSubmission`) so chained offline mutations resolve cleanly |
| 13 | `saved_searches` | Local saved search queries with `name`, `query`, `sortOrder`, and `symbolName` (v2) |
| 14 | `pending_mutations` | Durable offline mutation queue (`state IN ('queued', 'inFlight', 'needsReconcile', 'acked', 'failed')`) with `messageIdHeader`, `preRequestState`, `ackedNewState`, `dependsOnClientId`, retry backoff, and `attemptId` |
| 15 | `thread_completeness` | (v5) `(accountId, threadId, pending)`: which threads have all their emails stored (`pending = 0`) and which are queued (1 changed on the server, 2 sweep), with a partial index on the queued ones |
| 16 | `mailbox_history` | (v6) `(accountId, mailboxId, fetchedBackTo, lastEmailId)`: how far back each mailbox is stored without gaps (`MailboxHistory`). No row means the start of the window (`oldestEagerSyncDate` of the `Email` state); a `NULL` `fetchedBackTo` means all of it |

### Keychain, Cache & Cross-Process Signals
- **`SharedKeychain.swift`**: Stores API tokens, RFC 8291 private/auth keys, App Attest key IDs, and per-device proxy `deviceKey` in the App Group Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so the NSE and background tasks can access credentials while the device is locked after first unlock).
- **`AttachmentDiskCache.swift`**: LRU disk cache inside the App Group container (default 500 MB cap, configurable in Settings) storing downloaded attachment blobs by `blobId`.
- **`DarwinNotifier.swift`**: Posts `com.davidsansome.fastermail.dbDidChange` Darwin notifications so writes made by the NSE immediately trigger UI refresh when the main app is active/resumed.

---

## Pre-Projected Thread Summaries (`ThreadSummaryProjector.swift`)

Why maintain `thread_mailbox_summaries` instead of running `GROUP BY threadId` queries from the thread list?
- In Labels mode, a thread can span multiple mailboxes, contain pinned + unpinned messages, and change unread counts on every optimistic action.
- Running aggregate SQL joins across thousands of emails on every `ValueObservation` update causes main-thread frame drops during 120 Hz scrolling.
- `ThreadSummaryProjector` incrementally recomputes affected `(accountId, mailboxId, threadId)` rows (including `smart:unread`, `smart:pinned`, and `smart:attachments`) inside the **same SQLite write transaction** as any sync write or optimistic mutation.
- Result: `ThreadListCollectionViewController` executes a single covering-index query with zero joins.

---

## Sync Engine (`Packages/SyncEngine`)

### Bootstrap & Delta Sync (`DeltaSyncCoordinator.swift`)
1. **Bootstrap:** Fetches `Mailbox/get`, `Identity/get`, optional `ContactCard/get`, then `Email/query` + `Email/get` for the rolling window (chunked strictly within server `maxObjectsInGet`).
   - **What is stored unasked (`EagerSyncPolicy`):** mail in the window, plus mail of any age in the Inbox, Drafts or Scheduled, or pinned (`$flagged` / `$pinned`) outside Trash and Spam.
   - **Older mail:** fetched in a separate background task after bootstrap (`fetchOlderEmailsIfNeeded`): all drafts and scheduled mail, and at most 1,000 (`maxOlderEagerEmails`) older emails each from the Inbox and from pinned (`$flagged`) mail. An `OlderEmail` row in `sync_states` marks it done, so accounts from before this existed get it once after their next sync, and an interrupted fetch starts again. The `cannotCalculateChanges` resync includes the same emails.
   - **Changes elsewhere:** delta sync applies the same rule to emails it doesn't have, so an old email moved to the Inbox or pinned on another device appears. For uncached `updated` IDs it first fetches only `mailboxIds`, `keywords` and `receivedAt`, then full metadata for those wanted. One sync takes at most 1,000 emails from before the window that it didn't have, so a bulk change to old mail stays bounded. Cached emails take every change, whether or not they still match.
2. **Steady-State Delta Sync:** Uses `Mailbox/changes`, `Thread/changes`, `Email/changes`, and `EmailSubmission/changes` with stored `sync_states`. If the server returns `cannotCalculateChanges`, automatically falls back to a safe state reset & windowed resync. Pending `email_submissions` whose send time has passed are re-checked with `EmailSubmission/get` and deleted if the server no longer has them, because `/changes` can omit a submission that was created and destroyed between syncs.
   - **Whole threads:** a reply to an old conversation arrives alone, so `completeThreads` asks `Thread/get` what a thread holds and stores the metadata of the missing emails (Trash and Spam too, as the thread view shows them), 25 threads at a time, under the `FetchGuard` rules below. `thread_completeness` marks a thread done, so no further request is made for it until `Thread/changes` names it; nothing is marked without a stored `Thread` token. The queue is worked through after each sync, in the same background task as the older-mail fetch: threads that changed first, then, newest first, those of a sweep of every stored thread. A sweep is owed after bootstrap, upgrade and whenever changes may have been missed (`cannotCalculateChanges`), recorded by the absence of the `ThreadSweep` row in `sync_states`; it survives restarts, gives way to body downloads for what is on screen, and waits out Low Power and Low Data Mode. Opening a thread completes it too. Messages that arrive this way in an open thread are treated as if they had been there at opening. Mail stored by delta sync or "load older" queues its thread too, as `Thread/changes` doesn't cover an old message moved or pinned elsewhere. `stopBackgroundFetches` (used by `stopListening`, and by silent pushes and `BGTask`s while the app is in the background) returns only once this task and body backfill have finished, so the database can be suspended; what was left stays queued. Thread actions cover what is stored when they are tapped; they are not extended later, which would act on emails the user had not seen and that Undo would not restore.
   - **Load older** (`loadOlderMail`): pages each mailbox back from `mailbox_history`, never from the oldest stored email, as search results, whole threads and the eager mail above leave gaps. It asks for mail received up to that second (`before` is strict, and many emails can share a second) and continues after `lastEmailId` with an `anchor`; if that email is gone, it starts the second again. A page and its new frontier are written only if no sync ran since before the query, and so is what the older-mail fetch records. The end is an answer with no more than was asked for, unless the server says it allows fewer (`limit`). The older-mail fetch records how far the Inbox (capped), Drafts and Scheduled reach. Delta sync stores mail moved into a loaded part, and where the older-mail budget makes it leave some out, moves that frontier back. A new bootstrap or a `cannotCalculateChanges` resync forgets all of it.
   - **The list stops at the frontier** (`ThreadListDataLoader.fetchPage(stoppingAtHistory:)`), so older stored mail doesn't follow on as if nothing were missing; reaching the bottom loads more. Pinned threads, Drafts, Scheduled, smart views and searches show everything stored, as does every list while offline or after a failed load. A failed load is tried again after a reconnect, a pull to refresh or a sync that succeeds (`OlderMailLoader`).
3. **Eager vs. On-Demand Body Hydration:** Bodies are downloaded ahead of time, most urgent first (`SyncEngine.swift`, `BodyCacheQueries.swift`):
   - **Visible rows** (`prefetchBodiesForThreads`): requested as soon as they appear, whether from scrolling or switching label. This cancels lower-priority downloads that don't include a visible email. Runs in every network and power mode.
   - **Backfill** (`backfillBodies`): after each sync and in background tasks, downloads every missing body in the rolling window in batches of 20. Inbox goes first, then everything else, newest first; Trash and Spam are skipped. It pauses while a more urgent download runs. Cellular is limited to the last 14 days of Inbox; Low Power and Low Data Mode stop it.
   - **Size limit:** body text is capped at 512 KB (128 KB on cellular). `emails.size` is not used, because it includes attachments. Emails over the cap are remembered in `bodyTruncatedAtBytes` and downloaded only when opened.
   - **Eviction** (`evictOldBodies`): background maintenance drops bodies of emails that have left the rolling window and were downloaded over 30 days ago, except pinned emails and drafts. Their text stays searchable.
   - **Pre-rendering** (`VisibleThreadPreloader`): visible threads with all bodies cached are rendered off the main thread into `ThreadDocumentRenderCache`.

   Opening any thread whose bodies aren't yet cached triggers `fetchEmailBody(emailId:)` prioritizing expanded messages first.
4. **Slow responses (`FetchGuard.swift`):** a response must not overwrite or resurrect newer mail. An email row that is already stored only gains a body (only the body is requested, so it can never be stale; every insert path, including the notification extension, stores full metadata). Anything else that writes a fetched or just-sent email, or restores a refused change (email or mailbox), does so only if the state token is unchanged since before the request or equals the response's `state`; loads ask again, while the notification extension and send leave the row to delta sync. Delta sync repeats a `/changes` page if an update it was ignoring as uncached got cached meanwhile. Outbox changes need no check, being rebased onto every write until a sync catches up.
5. **Realtime SSE:** `JMAPEventSource` listens for Fastmail `StateChange` events while foregrounded and triggers debounced delta syncs.

### Offline Mutation Outbox & Crash-Safe Send (`MutationOutbox.swift`, `ComposeSubmissionManager.swift`, `DraftSyncManager.swift`)
Every user action (archive, delete, mark read/unread, pin, add/remove label, move, report spam, label CRUD, draft save, send, undo send, reschedule) writes **optimistically to SQLite first** and enqueues a row in `pending_mutations`.

Key reliability guarantees hardened during Claude code review (`23fe001`, `3674d1c`):
- **Mailbox-Scoped Actions:** Archive, Move, and Delete properly scope mailbox membership changes (preserving other labels in Labels mode, moving all thread messages to Trash on Delete, and permanently destroying only from Trash/Spam).
- **Commit-Then-Drop Crash Safety:** Before sending a mutating JMAP request (`Email/set`, `EmailSubmission/set`), the outbox marks the mutation `inFlight` with `preRequestState` and a unique `messageIdHeader` (for sends). If the network drops *after* the server committed the mutation (before the client receives the HTTP response), the mutation transitions to `needsReconcile`:
  - For sends, reconciliation queries `Email/query` by `header:Message-ID` so we **never duplicate-send an email**!
  - For state mutations, reconciliation checks current server state before replaying.
- **Retries and failures:** `MutationOutbox.verdict(on:)` decides. No verdict on the change (offline, cancelled, 401, rate limit) never counts towards `outboxMaxRetryCount`: the row retries after `outboxBaseRetryDelay` (or `Retry-After`), so it goes out on reconnect. Server trouble (5xx, `serverFail`, unreadable response) backs off exponentially up to the cap. A refused row is restored from the server, retried on later flushes until that succeeds (`nextAttemptAt` set = restore pending), and reported by a banner (`attemptId = 'unreported'`). A `submitEmail` is never failed while its outcome is uncertain: at the cap it stays in `needsReconcile` until a lookup shows it was not submitted.
- **Undoing a send that may be out:** for an `inFlight` or `needsReconcile` row, undo only records `cancelRequested` in the payload (`cancelPending`, never "canceled"). Whatever finishes the row re-reads it inside its transaction: a submission the server can still cancel is canceled there (the row stays `needsReconcile` until it answers; the server's confirmation is recorded on the row in the same write that queues the move back to Drafts, and a submission that disappears without one was not canceled), a final one is reported as already sent, and a send that never arrived is dropped with its draft kept. The outcome is kept as a `failed` row (`attemptId = 'undo-canceled'`, `'undo-too-late'` or `'undo-refused'`) until the user has seen the banner.
- **Drafts of queued sends:** the `local_drafts` row stays until the send is acked (the Drafts badge skips it meanwhile). If the send is refused, it is also uploaded to Drafts. A failed send or upload whose draft has no server copy (empty `serverEmailId`) gets an "Edit Draft" banner once per foreground session until the draft is saved, sent or discarded.
- **Ordering:** a row never runs while an earlier unresolved row (`queued`, `inFlight` or `needsReconcile`, backed off or not) touches the same email, mailbox or draft (`MutationOrdering.swift`, ordered by `rowid`). Mailbox changes are also ordered among themselves, and a mailbox destroy waits for earlier email changes. Reconciliation obeys the same rule. Unrelated rows overtake a waiting one, and the row put off longest ago goes first; a row whose dependency nothing will create fails. A flush stops draining when the server is unreachable or after three server errors in a row.
- **Dependency Chaining (`dependsOnClientId`):** Offline-created drafts or labels receive a `clientId` recorded in `id_mappings`; subsequent mutations (e.g., attaching a file or sending that draft, or applying a newly created label) block on `dependsOnClientId` and substitute the server ID once resolved.
- **Undo & Scheduled Send (`FUTURERELEASE`):** Sends create an `EmailSubmission` with `holdFor` (Undo Send window, e.g. 5–10s) or `holdUntil` (Scheduled Send). Tapping Undo cancels the submission via `EmailSubmission/set` (`undoStatus: "canceled"`) and restores the draft cleanly without losing Bcc recipients or custom alias/wildcard `fromEmail`.

### Hybrid Search (`HybridSearchCoordinator.swift`)
- Parses user queries into structured `SearchOperator` tokens (`from:`, `to:`, `subject:`, `in:`, `has:attachment`, `is:unread`, `is:pinned`, free text).
- Immediately returns local FTS5 results in milliseconds while firing a parallel JMAP `Email/query` + `SearchSnippet/get` request against Fastmail so older emails outside the local rolling window merge seamlessly into the result list and are cached locally.

### Background Pre-Fetching (`BackgroundSyncScheduler.swift`, `PushAndBackgroundCoordinator.swift`)
- Schedules `BGAppRefreshTask` (short delta sync) and `BGProcessingTask` (longer body hydration + FTS5 indexing while charging) via `BGTaskScheduler`.
- Combined with Worker-coalesced silent background pushes (`POST /push/sync/:channelId`), new mail is typically already in SQLite before the user opens the app.
