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
        runtime.withLock { state in
            state.activeDatabase = database
            state.expired = false
        }

        let task = Task<NSESyncResult, Error> {
            try await self.performBoundedSync(using: database)
        }
        runtime.withLock { $0.activeTask = task }

        defer {
            runtime.withLock { state in
                state.activeTask = nil
                state.activeDatabase = nil
            }
        }

        return try await task.value
    }

    /// Call from `UNNotificationServiceExtension.serviceExtensionTimeWillExpire()`.
    /// Cancels any in-flight network/DB work and immediately posts `Database.suspendNotification`
    /// so SQLite releases all WAL/SHM locks before iOS suspends the extension.
    public func handleExpiration() {
        let (task, db) = runtime.withLock { state -> (Task<NSESyncResult, Error>?, AppGroupDatabase?) in
            state.expired = true
            return (state.activeTask, state.activeDatabase)
        }
        task?.cancel()
        db?.suspend()
    }

    // MARK: - Bounded Fetch & Extension-Safe DB Write

    private func performBoundedSync(using database: AppGroupDatabase) async throws -> NSESyncResult {
        // 1. Read inboxId and maxLocalReceivedAt inside a short extension access scope
        //    (posts Database.resumeNotification on entry, Database.suspendNotification on exit
        //    so SQLite is suspended while waiting on the network!).
        let (inboxId, maxLocalReceivedAt) = try database.withExtensionAccess(
            postDarwinNotificationOnSuccess: false
        ) { writer -> (String, Double?) in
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
                return (inbox, maxReceived)
            }
        }

        try Task.checkCancellation()

        // 2. Single JMAP HTTP round-trip: bounded Email/query back-referenced into Email/get
        //    with `maxBodyValueBytes` to stay strictly inside the 24 MB NSE budget.
        let afterDate = maxLocalReceivedAt.map { Date(timeIntervalSince1970: $0) }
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
        try Task.checkCancellation()

        let getResp: GetResponse<Email> = try response.decodeResponse(
            GetResponse<Email>.self,
            forCallId: getCallId,
            expectedMethod: "Email/get"
        )

        // Check if extension expired while awaiting network.
        if runtime.withLock({ $0.expired }) || Task.isCancelled {
            database.suspend()
            throw CancellationError()
        }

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

        // 3. Write newly arrived rows in a single extension-safe transaction WITHOUT advancing `sync_states`.
        //    Because JMAP `EmailFilterCondition.after` is inclusive (`receivedAt >= after`), skip IDs that
        //    are already cached locally so we never rewrite existing rows or needlessly re-flag FTS indexing.
        //    `withExtensionAccess(postDarwinNotificationOnSuccess: false)` lets us post the Darwin notification
        //    only when at least one new row was actually written.
        let now = configuration.now().timeIntervalSince1970
        let newlyWritten: [EmailRecord] = try database.withExtensionAccess(
            postDarwinNotificationOnSuccess: false
        ) { writer in
            try writer.write { db in
                var written: [EmailRecord] = []
                var affectedThreads = Set<String>()

                for record in mappedRecords {
                    let alreadyCached = try Int.fetchOne(
                        db,
                        sql: "SELECT 1 FROM emails WHERE accountId = ? AND id = ?",
                        arguments: [accountId, record.id]
                    ) != nil
                    if alreadyCached {
                        continue
                    }

                    try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                    affectedThreads.insert(record.threadId)
                    written.append(record)
                }

                guard !written.isEmpty else {
                    return []
                }

                // Rebase any local pending mutations so NSE writes never overwrite optimistic main-app edits.
                let rebasedThreads = try MutationOutbox.rebasePendingMutations(accountId: accountId, in: db)
                affectedThreads.formUnion(rebasedThreads)

                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }

                // Record lastSuccessfulNSEWriteAt WITHOUT touching `sync_states`!
                try db.execute(
                    sql: "UPDATE accounts SET lastSuccessfulNSEWriteAt = ?, updatedAt = ? WHERE accountId = ?",
                    arguments: [now, now, accountId]
                )
                return written
            }
        }

        guard !newlyWritten.isEmpty else {
            return NSESyncResult(fetchedEmails: [], wroteToDatabase: false, postedDarwinNotification: false)
        }

        darwinNotifier.postDatabaseDidChange()

        return NSESyncResult(
            fetchedEmails: newlyWritten,
            wroteToDatabase: true,
            postedDarwinNotification: true
        )
    }
}
