import Foundation
import JMAPClient
import Storage
import Synchronization

/// Result of a Notification Service Extension (NSE) bounded background fetch.
public struct NSESyncResult: Sendable, Equatable {
    public let fetchedEmails: [EmailRecord]
    public let wroteToDatabase: Bool
    public let postedDarwinNotification: Bool

    public init(
        fetchedEmails: [EmailRecord],
        wroteToDatabase: Bool,
        postedDarwinNotification: Bool
    ) {
        self.fetchedEmails = fetchedEmails
        self.wroteToDatabase = wroteToDatabase
        self.postedDarwinNotification = postedDarwinNotification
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
/// - Executes a single bounded JMAP round-trip: `Email/query { inMailbox: inboxId, after: maxLocalReceivedAt, limit: 5 }`
///   back-referenced into `Email/get` with `maxBodyValueBytes`.
/// - Writes fetched rows with `needsFtsIndex = true` **WITHOUT advancing `sync_states`**.
/// - Records `accounts.lastSuccessfulNSEWriteAt` and posts `DarwinNotifier.postDatabaseDidChange()`.
public final class NSESyncHelper: Sendable {
    public let accountId: String
    public let client: JMAPClient
    public let configuration: SyncEngineConfiguration
    public let darwinNotifier: DarwinNotifier

    private struct RuntimeState {
        var activeDatabase: AppGroupDatabase?
        var activeTask: Task<NSESyncResult, Error>?
        var expired: Bool = false
    }

    private let runtime = Mutex(RuntimeState())
    private let projector = ThreadSummaryProjector()

    public init(
        accountId: String,
        client: JMAPClient,
        configuration: SyncEngineConfiguration = .default,
        darwinNotifier: DarwinNotifier = .shared
    ) {
        self.accountId = accountId
        self.client = client
        self.configuration = configuration
        self.darwinNotifier = darwinNotifier
    }

    /// Opens the App Group database in extension mode (at `databaseURL` or default App Group container),
    /// fetches up to `configuration.nseFetchLimit` (default 5) new Inbox emails, writes them to SQLite
    /// without advancing `sync_states`, updates `lastSuccessfulNSEWriteAt`, and posts the Darwin notification.
    public func syncNewInboxMessages(
        databaseURL: URL? = nil,
        appGroupIdentifier: String = StorageConstants.appGroupIdentifier,
        expectedSchemaVersion: Int = Migrations.currentSchemaVersion
    ) async throws -> NSESyncResult {
        let db: AppGroupDatabase
        if let databaseURL {
            db = try AppGroupDatabase.openForExtension(
                at: databaseURL,
                expectedSchemaVersion: expectedSchemaVersion,
                darwinNotifier: darwinNotifier
            )
        } else {
            db = try AppGroupDatabase.openForExtension(
                appGroupIdentifier: appGroupIdentifier,
                expectedSchemaVersion: expectedSchemaVersion
            )
        }

        defer {
            try? db.close()
        }

        return try await syncNewInboxMessages(using: db)
    }

    /// Runs the bounded NSE sync against an already-opened extension `AppGroupDatabase`.
    public func syncNewInboxMessages(using database: AppGroupDatabase) async throws -> NSESyncResult {
        // Never reset `expired` if `handleExpiration()` already fired before we started!
        let alreadyExpired = runtime.withLock { state -> Bool in
            if state.expired || database.isTerminallyExpired {
                return true
            }
            state.activeDatabase = database
            return false
        }
        if alreadyExpired || Task.isCancelled {
            database.markTerminallyExpired()
            throw CancellationError()
        }

        let task = Task<NSESyncResult, Error> {
            try await self.performBoundedSync(using: database)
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

    /// Call from `UNNotificationServiceExtension.serviceExtensionTimeWillExpire()`.
    /// Cancels any in-flight network/DB work and marks the extension database terminally expired
    /// so SQLite releases all WAL/SHM locks immediately and can never reopen them.
    public func handleExpiration() {
        let (task, db) = runtime.withLock { state -> (Task<NSESyncResult, Error>?, AppGroupDatabase?) in
            state.expired = true
            return (state.activeTask, state.activeDatabase)
        }
        task?.cancel()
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

    private func performBoundedSync(using database: AppGroupDatabase) async throws -> NSESyncResult {
        // 1. Read inboxId, maxLocalReceivedAt, and lastNotifiedReceivedAt inside a guarded extension access scope
        //    (posts Database.resumeNotification on entry, Database.suspendNotification on exit
        //    so SQLite is suspended while waiting on the network!).
        let (inboxId, maxLocalReceivedAt, lastNotifiedReceivedAt) = try withGuardedExtensionAccess(
            database: database,
            postDarwinNotificationOnSuccess: false
        ) { writer -> (String, Double?, Double?) in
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
                let lastNotified = try Double.fetchOne(
                    db,
                    sql: "SELECT lastNotifiedReceivedAt FROM accounts WHERE accountId = ?",
                    arguments: [accountId]
                )
                return (inbox, maxReceived, lastNotified)
            }
        }

        try checkNotExpiredOrCancelled(database: database)

        // 2. Single JMAP HTTP round-trip: bounded Email/query back-referenced into Email/get
        //    with `maxBodyValueBytes` to stay strictly inside the 24 MB NSE budget.
        //    Use `lastNotifiedReceivedAt` (when present) as the `after` boundary so even if a concurrent
        //    silent push or foreground SSE already wrote the new email to SQLite, the NSE still fetches it!
        let queryBoundary: Double?
        if let lastNotifiedReceivedAt, let maxLocalReceivedAt {
            queryBoundary = min(lastNotifiedReceivedAt, maxLocalReceivedAt)
        } else {
            queryBoundary = lastNotifiedReceivedAt ?? maxLocalReceivedAt
        }
        let afterDate = queryBoundary.map { Date(timeIntervalSince1970: $0) }
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])

        let queryReq = EmailQueryRequest(
            accountId: accountId,
            filter: .condition(EmailFilterCondition(inMailbox: inboxId, after: afterDate)),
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
            "maxBodyValueBytes": .int(Int64(configuration.nseMaxBodyValueBytes)),
        ]
        let getCallId = builder.addRaw(
            method: "Email/get",
            arguments: getArgs,
            references: ["ids": idsRef]
        )

        let response = try await client.execute(builder.build())
        try checkNotExpiredOrCancelled(database: database)

        let getResp: GetResponse<Email> = try response.decodeResponse(
            GetResponse<Email>.self,
            forCallId: getCallId,
            expectedMethod: "Email/get"
        )

        try checkNotExpiredOrCancelled(database: database)

        let mappedRecords: [EmailRecord] = getResp.list.map { email in
            // Keep `bodyFetched = false` so the main app fetches full HTML/attachments on open,
            // while still preserving preview and truncated text snippet (`needsFtsIndex = true`).
            var record = SyncRecordMapper.emailRecord(from: email, accountId: accountId, bodyFetched: false)
            record.bodyFetched = false
            record.needsFtsIndex = true
            return record
        }

        guard !mappedRecords.isEmpty else {
            return NSESyncResult(fetchedEmails: [], wroteToDatabase: false, postedDarwinNotification: false)
        }

        // 3. Write newly arrived rows in a single guarded extension-safe transaction WITHOUT advancing `sync_states`.
        //    Determine newness for alert display via `lastNotifiedReceivedAt` (not merely "absent from DB")
        //    so a concurrent silent push or live SSE write never suppresses a real new-mail notification!
        let now = configuration.now().timeIntervalSince1970
        let (notifiableEmails, wroteNewRows): ([EmailRecord], Bool) = try withGuardedExtensionAccess(
            database: database,
            postDarwinNotificationOnSuccess: false
        ) { writer in
            try writer.write { db in
                try checkNotExpiredOrCancelled(database: database)

                let currentLastNotified = try Double.fetchOne(
                    db,
                    sql: "SELECT lastNotifiedReceivedAt FROM accounts WHERE accountId = ?",
                    arguments: [accountId]
                )

                var written: [EmailRecord] = []
                var notifiable: [EmailRecord] = []
                var affectedThreads = Set<String>()

                for record in mappedRecords {
                    let alreadyCached = try Int.fetchOne(
                        db,
                        sql: "SELECT 1 FROM emails WHERE accountId = ? AND id = ?",
                        arguments: [accountId, record.id]
                    ) != nil

                    if !alreadyCached {
                        try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                        affectedThreads.insert(record.threadId)
                        written.append(record)
                    }

                    // Qualifies as genuinely new for notification if:
                    // - It was not yet cached in DB (and arrived after or at the notification watermark), OR
                    // - It was already cached (e.g. by silent-push/SSE race) but is unread and newer than `lastNotifiedReceivedAt`.
                    let isNewerThanNotified: Bool
                    if let watermark = currentLastNotified {
                        isNewerThanNotified = record.receivedAt > watermark
                    } else {
                        isNewerThanNotified = !alreadyCached
                    }

                    if (!alreadyCached && (currentLastNotified == nil || record.receivedAt >= (currentLastNotified ?? 0)))
                        || (alreadyCached && isNewerThanNotified && record.isUnread)
                    {
                        notifiable.append(record)
                    }
                }

                if !written.isEmpty {
                    // Rebase any local pending mutations so NSE writes never overwrite optimistic main-app edits.
                    let rebasedThreads = try MutationOutbox.rebasePendingMutations(accountId: accountId, in: db)
                    affectedThreads.formUnion(rebasedThreads)

                    if !affectedThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }
                }

                if let maxNotifiedReceivedAt = notifiable.map(\.receivedAt).max() {
                    let newWatermark = max(currentLastNotified ?? 0, maxNotifiedReceivedAt)
                    if !written.isEmpty {
                        // Record lastSuccessfulNSEWriteAt & lastNotifiedReceivedAt WITHOUT touching `sync_states`!
                        try db.execute(
                            sql: """
                                UPDATE accounts
                                SET lastSuccessfulNSEWriteAt = ?,
                                    lastNotifiedReceivedAt = ?,
                                    updatedAt = ?
                                WHERE accountId = ?
                            """,
                            arguments: [now, newWatermark, now, accountId]
                        )
                    } else {
                        try db.execute(
                            sql: """
                                UPDATE accounts
                                SET lastNotifiedReceivedAt = ?,
                                    updatedAt = ?
                                WHERE accountId = ?
                            """,
                            arguments: [newWatermark, now, accountId]
                        )
                    }
                } else if !written.isEmpty {
                    try db.execute(
                        sql: "UPDATE accounts SET lastSuccessfulNSEWriteAt = ?, updatedAt = ? WHERE accountId = ?",
                        arguments: [now, now, accountId]
                    )
                }

                return (notifiable, !written.isEmpty)
            }
        }

        if wroteNewRows {
            darwinNotifier.postDatabaseDidChange()
        }

        return NSESyncResult(
            fetchedEmails: notifiableEmails,
            wroteToDatabase: wroteNewRows,
            postedDarwinNotification: wroteNewRows
        )
    }
}
