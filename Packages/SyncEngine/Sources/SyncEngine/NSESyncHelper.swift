import Foundation
import JMAPClient
import Storage
import Synchronization

/// Result of a Notification Service Extension (NSE) bounded background fetch.
public struct NSESyncResult: Sendable, Equatable {
    /// The new mail this run claimed to announce, newest first.
    public let plan: NotificationPlan
    public var fetchedEmails: [EmailRecord] { plan.individual + plan.summarised }
    public let wroteToDatabase: Bool
    public let postedDarwinNotification: Bool
    /// Unread Inbox threads after the write, for the badge.
    public let inboxUnreadCount: Int?

    public init(
        plan: NotificationPlan,
        wroteToDatabase: Bool,
        postedDarwinNotification: Bool,
        inboxUnreadCount: Int? = nil
    ) {
        self.plan = plan
        self.wroteToDatabase = wroteToDatabase
        self.postedDarwinNotification = postedDarwinNotification
        self.inboxUnreadCount = inboxUnreadCount
    }
}

/// Lightweight, 24 MB-safe sync helper for the iOS Notification Service Extension (NSE).
///
/// Design invariants:
/// - Opens the shared App Group SQLite database via `AppGroupDatabase.openForExtension(...)`
///   (single-connection `DatabaseQueue`, ZERO migrations, checks `PRAGMA user_version`).
/// - Posts `Database.resumeNotification` on entry and `Database.suspendNotification` on BOTH
///   normal completion AND `handleExpiration()` (`serviceExtensionTimeWillExpire`) so iOS
///   never terminates the extension with `0xdead10cc`.
/// - Executes a memory-bounded two-phase JMAP fetch:
///   1) `Email/query { inMailbox: inboxId, notKeyword: $seen, after:, limit: 30 }` back-referenced
///      into `Email/get` (`SyncEmailProperties.nse`, capped at `min(configuration.nseMaxBodyValueBytes, 256 KB)`).
///      `after` is `lastNotifiedReceivedAt` less `NotificationLedger.lateArrivalGrace`.
///   2) Optional second `Email/get` (`SyncEmailProperties.fullBody`, each body value capped at `256 KB`)
///      for the newest email whatever its size, since attachments count towards `size` but are not
///      downloaded, plus others of the newest five with `0 < size <= 256 KB` within a `512 KB` combined
///      per-wake budget. Bounded in time, so it can't hold up the notifications.
///      Marks `bodyFetched = true` only when untruncated and complete (never persisting truncated bodies).
///      Bodies are also stored on rows that the main app's sync wrote first without one.
/// - Claims what to announce in `NotificationLedger`; the caller then confirms what it posted.
/// - Writes fetched rows with `needsFtsIndex = true` **WITHOUT advancing `sync_states`**.
/// - Records `accounts.lastSuccessfulNSEWriteAt` and posts `DarwinNotifier.postDatabaseDidChange()`.
public final class NSESyncHelper: Sendable {
    /// Strict per-email size and `maxBodyValueBytes` ceiling (256 KB) for NSE small-body caching
    /// to stay safely within iOS's 24 MB Notification Service Extension memory budget.
    public static let maxSmallBodyBytes: Int = 256_000
    /// Strict combined total size budget (512 KB) across all full-body fetches in a single NSE wake.
    public static let maxTotalSmallBodyBudgetBytes: Int64 = 512_000

    public let accountId: String
    public let client: JMAPClient
    public let configuration: SyncEngineConfiguration
    public let darwinNotifier: DarwinNotifier
    /// Of the databases opened here. One helper serves one push.
    private let owner: ExtensionOwner

    private struct RuntimeState {
        var activeDatabase: AppGroupDatabase?
        var activeTask: Task<NSESyncResult, Error>?
        var expired: Bool = false
        var databaseURL: URL?
        /// Set instead of `databaseURL` for a database that has no file to reopen.
        var inMemoryDatabase: AppGroupDatabase?
    }

    /// Names this run's claims in `NotificationLedger`.
    private let claim = UUID().uuidString

    private let runtime = Mutex(RuntimeState())
    private let projector = ThreadSummaryProjector()

    /// A test passes a `notificationCenter` of its own: see `ExtensionOwner`.
    public init(
        accountId: String,
        client: JMAPClient,
        configuration: SyncEngineConfiguration = .default,
        darwinNotifier: DarwinNotifier = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.configuration = configuration
        self.darwinNotifier = darwinNotifier
        owner = ExtensionOwner(notificationCenter: notificationCenter)
    }

    /// Opens the App Group database in extension mode (at `databaseURL` or default App Group container),
    /// fetches up to `configuration.nseFetchLimit` (default 5) new Inbox emails, writes them to SQLite
    /// without advancing `sync_states`, updates `lastSuccessfulNSEWriteAt`, and posts the Darwin notification.
    public func syncNewInboxMessages(
        databaseURL: URL? = nil,
        appGroupIdentifier: String = StorageConstants.appGroupIdentifier,
        expectedSchemaVersion: Int = Migrations.currentSchemaVersion,
        shown: ShownNotifications = ShownNotifications()
    ) async throws -> NSESyncResult {
        guard !runtime.withLock({ $0.expired }) else { throw CancellationError() }
        let db: AppGroupDatabase
        do {
            if let databaseURL {
                db = try AppGroupDatabase.openForExtension(
                    at: databaseURL,
                    expectedSchemaVersion: expectedSchemaVersion,
                    darwinNotifier: darwinNotifier,
                    owner: owner
                )
            } else {
                db = try AppGroupDatabase.openForExtension(
                    appGroupIdentifier: appGroupIdentifier,
                    expectedSchemaVersion: expectedSchemaVersion,
                    owner: owner
                )
            }
        } catch StorageError.databaseTerminallyExpired {
            throw CancellationError()
        }

        defer {
            try? db.close()
        }

        return try await syncNewInboxMessages(using: db, shown: shown)
    }

    /// Runs the bounded NSE sync against an already-opened extension `AppGroupDatabase`.
    public func syncNewInboxMessages(
        using database: AppGroupDatabase, shown: ShownNotifications = ShownNotifications()
    ) async throws -> NSESyncResult {
        // Never reset `expired` if `handleExpiration()` already fired before we started!
        let alreadyExpired = runtime.withLock { state -> Bool in
            if state.expired || database.isTerminallyExpired {
                return true
            }
            state.activeDatabase = database
            state.databaseURL = database.databaseURL
            state.inMemoryDatabase = database.databaseURL == nil ? database : nil
            return false
        }
        if alreadyExpired || Task.isCancelled {
            database.markTerminallyExpired()
            throw CancellationError()
        }

        let task = Task<NSESyncResult, Error> {
            try await self.performBoundedSync(using: database, shown: shown)
        }
        let cancelledDuringSetup = runtime.withLock { state -> Bool in
            if state.expired || database.isTerminallyExpired {
                return true
            }
            state.activeTask = task
            return false
        }
        if cancelledDuringSetup {
            task.cancel()
            database.markTerminallyExpired()
            throw CancellationError()
        }

        defer {
            runtime.withLock { state in
                state.activeTask = nil
                state.activeDatabase = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Call once a notification is posted.
    public func confirm(_ announcement: NotificationPlan.Announcement) {
        var newestCovered: String?
        if case .more(nil, _, let newest) = announcement { newestCovered = newest.id }
        withLedger { db, now in
            try NotificationLedger.confirm(
                announcement.emailIds, coveringOlder: newestCovered, accountId: accountId, now: now, in: db
            )
        }
    }

    /// Call as the push's own notification is delivered: records it, and hands whatever else was claimed
    /// and not posted back to the next push.
    public func finish(announcing email: EmailRecord) {
        withLedger { db, now in
            try NotificationLedger.confirm(
                [email.id], coveringOlder: nil, accountId: accountId, now: now, in: db
            )
            try NotificationLedger.release(claim: claim, accountId: accountId, in: db)
        }
    }

    /// Does nothing once ``handleExpiration()`` has been called. Nothing is lost by that, or by a failure:
    /// the claim lapses, and the next push sees what is showing.
    private func withLedger(_ body: (Database, TimeInterval) throws -> Void) {
        let (expired, url, inMemory) = runtime.withLock { ($0.expired, $0.databaseURL, $0.inMemoryDatabase) }
        guard !expired else { return }
        // The notification is waiting on this, so it doesn't wait long for another writer.
        var shortWait = Configuration()
        shortWait.busyMode = .timeout(0.2)
        let reopened = url.flatMap {
            try? AppGroupDatabase.openForExtension(
                at: $0, configuration: shortWait, darwinNotifier: darwinNotifier, owner: owner
            )
        }
        defer { try? reopened?.close() }
        guard let database = reopened ?? inMemory else { return }
        // Where `handleExpiration()` can interrupt it.
        let admitted = runtime.withLock { state -> Bool in
            guard !state.expired else { return false }
            state.activeDatabase = database
            return true
        }
        guard admitted else { return }
        defer { runtime.withLock { $0.activeDatabase = nil } }
        _ = try? database.withExtensionAccess(postDarwinNotificationOnSuccess: false) { writer in
            try writer.write { db in try body(db, configuration.now().timeIntervalSince1970) }
        }
    }

    /// Call from `UNNotificationServiceExtension.serviceExtensionTimeWillExpire()`, and once the content
    /// handler has been called: the database is not touched again.
    /// Cancels any in-flight network/DB work and marks the extension database terminally expired
    /// so SQLite releases all WAL/SHM locks immediately and can never reopen them.
    public func handleExpiration() {
        let (task, db) = runtime.withLock { state -> (Task<NSESyncResult, Error>?, AppGroupDatabase?) in
            state.expired = true
            return (state.activeTask, state.activeDatabase)
        }
        task?.cancel()
        // Whatever stage the work is in: a database may still be being opened.
        owner.expire()
        // One opened by the caller has an owner of its own.
        db?.markTerminallyExpired()
    }

    // MARK: - Bounded Fetch & Extension-Safe DB Write

    private func checkNotExpiredOrCancelled(database: AppGroupDatabase) throws {
        let isExpired = runtime.withLock { $0.expired }
        if isExpired || database.isTerminallyExpired || Task.isCancelled {
            database.markTerminallyExpired()
            throw CancellationError()
        }
    }

    private func withGuardedExtensionAccess<T>(
        database: AppGroupDatabase,
        postDarwinNotificationOnSuccess: Bool,
        _ body: (any DatabaseWriter) throws -> T
    ) throws -> T {
        try checkNotExpiredOrCancelled(database: database)
        do {
            return try database.withExtensionAccess(postDarwinNotificationOnSuccess: postDarwinNotificationOnSuccess) { writer in
                try checkNotExpiredOrCancelled(database: database)
                return try body(writer)
            }
        } catch StorageError.databaseTerminallyExpired {
            throw CancellationError()
        }
    }

    /// Evaluates whether an email fetched during an NSE wake is complete enough to persist with
    /// `bodyFetched = true` (so tapping the notification opens immediately without a follow-up
    /// `Email/get`). Returns `false` for emails with `hasAttachment == true` lacking `attachments`,
    /// emails with any truncated HTML/text body value (`isTruncated == true`), or missing body values.
    public static func shouldMarkBodyFetched(for email: Email) -> Bool {
        if email.hasAttachment == true && email.attachments == nil {
            return false
        }

        let htmlPartIds = (email.htmlBody ?? []).compactMap(\.partId)
        let textPartIds = (email.textBody ?? []).compactMap(\.partId)
        let allPartIds = htmlPartIds + textPartIds
        guard !allPartIds.isEmpty, let bodyValues = email.bodyValues else {
            return false
        }

        var foundAnyValue = false
        for partId in allPartIds {
            guard let bodyValue = bodyValues[partId] else {
                // A declared HTML or text part was omitted from bodyValues; let main app fetch cleanly.
                return false
            }
            if bodyValue.isTruncated == true {
                return false
            }
            foundAnyValue = true
        }
        return foundAnyValue
    }

    private var metadataMaxBodyValueBytes: Int {
        min(configuration.nseMaxBodyValueBytes, Self.maxSmallBodyBytes)
    }

    /// Emails to download in full: the newest one, which is the one the notification shows, then
    /// small ones that fit the remaining budget.
    private static func selectBodyCandidateIds(
        from emails: [Email],
        maxEmailBytes: Int = NSESyncHelper.maxSmallBodyBytes,
        maxCombinedBudgetBytes: Int64 = NSESyncHelper.maxTotalSmallBodyBudgetBytes
    ) -> [String] {
        let newest = emails.max { ($0.receivedAt ?? .distantPast) < ($1.receivedAt ?? .distantPast) }
        var selected: [String] = []
        // Body values are capped, so a large email costs far less than its `size`.
        var usedBudget = min(newest?.size ?? 0, Int64(maxEmailBytes))
        for email in emails {
            if email.id == newest?.id {
                selected.append(email.id)
                continue
            }
            guard let size = email.size,
                  size > 0,
                  size <= Int64(maxEmailBytes)
            else {
                continue
            }
            guard usedBudget + size <= maxCombinedBudgetBytes else {
                continue
            }
            selected.append(email.id)
            usedBudget += size
        }
        return selected
    }

    /// Returns whether any figure differed. Only figures: names and the rest are the app's to sync.
    private static func storeCounts(of mailboxes: [Mailbox], accountId: String, in db: Database) throws -> Bool {
        var changed = false
        for mailbox in mailboxes {
            guard let unreadEmails = mailbox.unreadEmails, let totalEmails = mailbox.totalEmails,
                  let unreadThreads = mailbox.unreadThreads, let totalThreads = mailbox.totalThreads
            else { continue }
            try db.execute(
                sql: """
                    UPDATE mailboxes SET unreadEmails = ?1, totalEmails = ?2, unreadThreads = ?3, totalThreads = ?4
                    WHERE accountId = ?5 AND id = ?6
                      AND (unreadEmails, totalEmails, unreadThreads, totalThreads) <> (?1, ?2, ?3, ?4)
                """,
                arguments: [unreadEmails, totalEmails, unreadThreads, totalThreads, accountId, mailbox.id]
            )
            changed = changed || db.changesCount > 0
        }
        return changed
    }

    /// `nil` if the request fails or takes longer than `limit`.
    private func execute(_ request: JMAPRequest, within limit: Duration) async -> JMAPResponse? {
        await withTaskGroup(of: JMAPResponse?.self) { group in
            group.addTask { [client] in try? await client.execute(request) }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func performBoundedSync(using database: AppGroupDatabase, shown: ShownNotifications) async throws -> NSESyncResult {
        // 1. Read inboxId, maxLocalReceivedAt, and lastNotifiedReceivedAt inside a guarded extension access scope
        //    (posts Database.resumeNotification on entry, Database.suspendNotification on exit
        //    so SQLite is suspended while waiting on the network!).
        let requestedAt = configuration.now().timeIntervalSince1970
        let (inboxId, maxLocalReceivedAt, searchStart, stateBeforeFetch, mailboxStateBeforeFetch, bodyNotNeeded, owedIds) = try withGuardedExtensionAccess(
            database: database,
            postDarwinNotificationOnSuccess: false
        ) { writer -> (String, Double?, Double?, String?, String?, Set<String>, [String]) in
            try writer.read { db in
                guard let inbox = try MutationOutbox.mailboxId(
                    accountId: accountId,
                    role: StorageConstants.MailboxRole.inbox,
                    in: db
                ) else {
                    throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.inbox)
                }
                let maxReceived = try Double.fetchOne(
                    db,
                    sql: """
                        SELECT MAX(receivedAt)
                        FROM email_mailboxes
                        WHERE accountId = ? AND mailboxId = ?
                    """,
                    arguments: [accountId, inbox]
                )
                let searchStart = try NotificationLedger.searchStart(accountId: accountId, in: db)
                // Announced already, or stored: not worth downloading again.
                let bodyNotNeeded = try String.fetchSet(
                    db,
                    sql: """
                        SELECT emailId FROM notification_ledger WHERE accountId = ? AND isAnnounced = 1
                        UNION
                        SELECT id FROM emails WHERE accountId = ? AND bodyFetched = 1 AND receivedAt >= ?
                    """,
                    arguments: [accountId, accountId, searchStart ?? maxReceived ?? 0]
                )
                let state = try FetchGuard.stateToken(accountId: accountId, in: db)
                let mailboxState = try FetchGuard.stateToken(.mailbox, accountId: accountId, in: db)
                let owedIds = try String.fetchAll(
                    db,
                    sql: "SELECT emailId FROM notification_ledger WHERE accountId = ? AND isAnnounced = 0",
                    arguments: [accountId]
                )
                return (inbox, maxReceived, searchStart, state, mailboxState, bodyNotNeeded, owedIds)
            }
        }

        try checkNotExpiredOrCancelled(database: database)

        // 2. Single JMAP HTTP round-trip: bounded Email/query back-referenced into Email/get
        //    with `maxBodyValueBytes` to stay strictly inside the 24 MB NSE budget.
        //    Start from `NotificationLedger.searchStart` (when there is one), so even if a concurrent
        //    silent push or foreground SSE already wrote the new email to SQLite, the NSE still fetches it!
        //    Only unread mail: read mail is never announced, and the count of the rest stays honest.
        let afterDate = (searchStart ?? maxLocalReceivedAt).map { Date(timeIntervalSince1970: $0) }
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])

        let queryReq = EmailQueryRequest(
            accountId: accountId,
            filter: .condition(EmailFilterCondition(inMailbox: inboxId, after: afterDate, notKeyword: "$seen")),
            sort: [Comparator(property: "receivedAt", isAscending: false)],
            position: 0,
            limit: configuration.nseFetchLimit
        )
        let queryCallId = try builder.add(method: "Email/query", arguments: queryReq)

        let idsRef = ResultReference(resultOf: queryCallId, name: "Email/query", path: "/ids")
        let getArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "properties": .array(SyncEmailProperties.nse.map { .string($0) }),
            "fetchTextBodyValues": .bool(true),
            "maxBodyValueBytes": .int(Int64(metadataMaxBodyValueBytes)),
        ]
        let getCallId = builder.addRaw(
            method: "Email/get",
            arguments: getArgs,
            references: ["ids": idsRef]
        )

        // Mail still owed a notification is asked for by id: newer mail may have pushed it out of the query.
        var owedArgs = getArgs
        owedArgs["ids"] = .array(owedIds.map { .string($0) })
        let owedCallId = owedIds.isEmpty ? nil : builder.addRaw(method: "Email/get", arguments: owedArgs)

        // The mailbox figures that go with that mail, for the badge and the app's sidebar.
        let countsCallId = builder.addRaw(
            method: "Mailbox/get",
            arguments: [
                "accountId": .string(accountId),
                "properties": .array(["id", "unreadEmails", "totalEmails", "unreadThreads", "totalThreads"].map { .string($0) }),
            ]
        )

        let response = try await client.execute(builder.build())
        try checkNotExpiredOrCancelled(database: database)

        let getResp: GetResponse<Email> = try response.decodeResponse(
            GetResponse<Email>.self,
            forCallId: getCallId,
            expectedMethod: "Email/get"
        )

        try checkNotExpiredOrCancelled(database: database)

        // 2b. Optional second Email/get (`fullBody`, body values capped at 256 KB) for the newest email
        //     and any small ones within a 512 KB combined per-wake budget, so NSE stays well inside
        //     iOS's 24 MB memory limit. Falls back cleanly to phase-1 metadata on failure.
        //     Only the emails about to be shown on their own are candidates.
        let individual = Set(getResp.list
            .filter { !bodyNotNeeded.contains($0.id) && !shown.emailIds.contains($0.id) }
            .sorted { ($0.receivedAt ?? .distantPast, $0.id) > ($1.receivedAt ?? .distantPast, $1.id) }
            .prefix(NotificationPlan.individualLimit)
            .map(\.id))
        let smallCandidateIds = Self.selectBodyCandidateIds(from: getResp.list.filter { individual.contains($0.id) })
        var fullSmallEmailsById: [String: Email] = [:]
        if !smallCandidateIds.isEmpty {
            var bodyBuilder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
            let fullGetCallId = bodyBuilder.addRaw(
                method: "Email/get",
                arguments: [
                    "accountId": .string(accountId),
                    "ids": .array(smallCandidateIds.map { .string($0) }),
                    "properties": .array(SyncEmailProperties.fullBody.map { .string($0) }),
                    "fetchTextBodyValues": .bool(true),
                    "fetchHTMLBodyValues": .bool(true),
                    "maxBodyValueBytes": .int(Int64(Self.maxSmallBodyBytes)),
                ]
            )
            if let bodyResponse = await execute(bodyBuilder.build(), within: configuration.nseBodyFetchTimeout),
               let fullGetResp: GetResponse<Email> = try? bodyResponse.decodeResponse(
                   GetResponse<Email>.self,
                   forCallId: fullGetCallId,
                   expectedMethod: "Email/get"
               )
            {
                for fullEmail in fullGetResp.list {
                    fullSmallEmailsById[fullEmail.id] = fullEmail
                }
            }
            try checkNotExpiredOrCancelled(database: database)
        }

        var fetched = getResp.list
        if let owedCallId {
            let owedResp: GetResponse<Email> = try response.decodeResponse(
                GetResponse<Email>.self, forCallId: owedCallId, expectedMethod: "Email/get"
            )
            let queried = Set(fetched.map(\.id))
            fetched += owedResp.list.filter { !queried.contains($0.id) && $0.mailboxIds?[inboxId] == true }
        }
        let onlyById = Set(fetched.dropFirst(getResp.list.count).map(\.id))

        let mappedRecords: [EmailRecord] = fetched.map { metadataEmail in
            if let fullEmail = fullSmallEmailsById[metadataEmail.id],
               Self.shouldMarkBodyFetched(for: fullEmail)
            {
                var record = SyncRecordMapper.emailRecord(
                    from: fullEmail,
                    accountId: accountId,
                    bodyFetched: true
                )
                record.bodyFetched = true
                record.needsFtsIndex = true
                return record
            }

            // Never persist truncated/partial body values onto records left at `bodyFetched = false`;
            // keep `preview` intact for notification display and let the main app fetch full body on open.
            var record = SyncRecordMapper.emailRecord(
                from: metadataEmail,
                accountId: accountId,
                bodyFetched: false
            )
            record.bodyFetched = false
            record.htmlBody = nil
            record.textBody = nil
            record.plainTextExtracted = nil
            record.needsFtsIndex = true
            return record
        }

        // 3. Write newly arrived rows in a single guarded extension-safe transaction WITHOUT advancing `sync_states`.
        //    What to announce is decided by `NotificationLedger`, not by "absent from DB", so a concurrent
        //    silent push or live SSE write never suppresses a real new-mail notification.
        let now = configuration.now().timeIntervalSince1970
        let isTruncated = getResp.list.count >= configuration.nseFetchLimit
        let (plan, didWrite, unreadCount): (NotificationPlan, Bool, Int?) = try withGuardedExtensionAccess(
            database: database,
            postDarwinNotificationOnSuccess: false
        ) { writer in
            try writer.write { db in
                try checkNotExpiredOrCancelled(database: database)

                // Signed out during the fetch: store nothing, and announce nothing.
                guard try MutationOutbox.mailboxId(
                    accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db
                ) != nil else { return (NotificationPlan(candidates: []), false, nil) }

                var written: [EmailRecord] = []
                var cachedIds = Set<String>()
                var affectedThreads = Set<String>()
                var storedMissingBody = false

                // If a sync ran during the fetch, a missing row may have been deleted by it. Leave those to sync.
                let canInsert = try FetchGuard.isCurrent(
                    since: stateBeforeFetch, responseState: getResp.state, accountId: accountId, in: db
                )

                for record in mappedRecords {
                    let cachedBodyFetched = try Bool.fetchOne(
                        db,
                        sql: "SELECT bodyFetched FROM emails WHERE accountId = ? AND id = ?",
                        arguments: [accountId, record.id]
                    )
                    let alreadyCached = cachedBodyFetched != nil
                    if alreadyCached { cachedIds.insert(record.id) }

                    if cachedBodyFetched == false, record.bodyFetched {
                        // The main app's sync, woken by the simultaneous silent push, saved the metadata first.
                        try BodyCacheQueries.storeBody(of: record, in: db)
                        storedMissingBody = true
                    }

                    if !alreadyCached, canInsert {
                        try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                        affectedThreads.insert(record.threadId)
                        written.append(record)
                    }
                }

                var storedCounts = false
                if let counts = try? response.decodeResponse(
                    GetResponse<Mailbox>.self, forCallId: countsCallId, expectedMethod: "Mailbox/get"
                ), try FetchGuard.isCurrent(
                    .mailbox, since: mailboxStateBeforeFetch, responseState: counts.state, accountId: accountId, in: db
                ) {
                    storedCounts = try Self.storeCounts(of: counts.list, accountId: accountId, in: db)
                    try MailboxCounts.serverCounted(accountId: accountId, requestedAt: requestedAt, in: db)
                    try MailboxCounts.serverHas(written, in: db)
                }

                if !written.isEmpty {
                    // Rebase any local pending mutations so NSE writes never overwrite optimistic main-app edits.
                    let rebasedThreads = try MutationOutbox.rebasePendingMutations(
                        onto: .emails(written.map(\.id)), accountId: accountId, in: db
                    )
                    affectedThreads.formUnion(rebasedThreads)

                    if !affectedThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }
                    try db.execute(
                        sql: "UPDATE accounts SET lastSuccessfulNSEWriteAt = ?, updatedAt = ? WHERE accountId = ?",
                        arguments: [now, now, accountId]
                    )
                }

                let plan = try NotificationLedger.claim(
                    mappedRecords.filter(\.isUnread),
                    isTruncated: isTruncated,
                    askedById: Set(owedIds),
                    onlyById: onlyById,
                    cachedIds: cachedIds,
                    shown: shown,
                    accountId: accountId,
                    claim: claim,
                    now: now,
                    in: db
                )
                let inbox = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, inboxId]
                )
                let unreadCount = try inbox.flatMap {
                    try MailboxCounts.load(accountId: accountId, of: [$0], in: db)[$0.id]?.unreadCount
                }
                return (plan, !written.isEmpty || storedMissingBody || storedCounts, unreadCount)
            }
        }

        if didWrite {
            darwinNotifier.postDatabaseDidChange()
        }

        return NSESyncResult(
            plan: plan,
            wroteToDatabase: didWrite,
            postedDarwinNotification: didWrite,
            inboxUnreadCount: unreadCount
        )
    }
}
