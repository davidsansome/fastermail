import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Which emails the phone stores without being asked for them: those in the rolling window, plus those in
/// places the user expects to be complete whatever their age (Inbox, Drafts, Scheduled and pinned),
/// or in the part of a mailbox's history that has been loaded.
struct EagerSyncPolicy: Sendable {
    let cutoff: Double
    let inboxIds: [String]
    let draftMailboxIds: [String]
    /// Pinned mail in Trash or Spam is in no list that should be complete.
    let trashAndJunkIds: [String]
    /// `MailboxHistory.recorded`.
    let histories: [String: MailboxHistory.Reach]

    init(accountId: String, cutoff: Double, in db: Database) throws {
        func ids(_ roles: [String]) throws -> [String] {
            try roles.compactMap { try MutationOutbox.mailboxId(accountId: accountId, role: $0, in: db) }
        }
        self.cutoff = cutoff
        inboxIds = try ids([StorageConstants.MailboxRole.inbox])
        draftMailboxIds = try ids([StorageConstants.MailboxRole.drafts, StorageConstants.MailboxRole.scheduled])
        trashAndJunkIds = try ids([StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk])
        histories = try MailboxHistory.recorded(accountId: accountId, in: db)
    }

    /// Needs only the email's `receivedAt`, `mailboxIds` and `keywords`.
    func includes(_ email: Email) -> Bool {
        includes(
            receivedAt: email.receivedAt?.timeIntervalSince1970 ?? 0,
            mailboxIds: Set((email.mailboxIds ?? [:]).filter(\.value).keys),
            isPinned: email.keywords?[EmailKeyword.flagged] == true || email.keywords?["$pinned"] == true
        )
    }

    func includes(_ record: EmailRecord) -> Bool {
        includes(receivedAt: record.receivedAt, mailboxIds: record.parsedMailboxIds, isPinned: record.isPinned)
    }

    func includes(receivedAt: Double, mailboxIds: Set<String>, isPinned: Bool) -> Bool {
        receivedAt >= cutoff
            || !mailboxIds.isDisjoint(with: inboxIds + draftMailboxIds)
            || (isPinned && mailboxIds.isDisjoint(with: trashAndJunkIds))
            || mailboxIds.contains { mailboxId in
                switch histories[mailboxId] {
                case .everything: true
                case .since(let date): receivedAt >= date
                case nil: false
                }
            }
    }
}

/// Coordinates initial 90-day rolling bootstrap, incremental JMAP `/changes` delta loops,
/// out-of-window policy enforcement, atomic optimistic mutation rebasing, `cannotCalculateChanges`
/// reconciliation, and scheduled submission finalization.
public actor DeltaSyncCoordinator {
    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let outbox: MutationOutbox
    public let configuration: SyncEngineConfiguration

    private let projector = ThreadSummaryProjector()
    private let dkimValidator = DKIMUnsubscribeValidator()

    /// Numbers the delta syncs, and the last of them to have finished.
    private(set) var syncsBegun = 0
    private(set) var lastSyncFinished = 0
    /// Submissions (server IDs) found to be gone when `syncsBegun` was this; see `removeLeftovers`.
    var goneSubmissions: (ids: Set<String>, syncsBegun: Int) = ([], 0)

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        outbox: MutationOutbox,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.outbox = outbox
        self.configuration = configuration
    }

    // MARK: - Initial 90-Day Rolling Bootstrap

    /// Bootstraps local SQLite with mailboxes, identities and the emails in the rolling window, newest
    /// first, and alongside them pending submissions and optional contacts. `fetchOlderEmailsIfNeeded`
    /// brings the rest.
    public func performInitialSync(
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> SyncBootstrapResult {
        let now = configuration.now()
        let cutoffDate = now.addingTimeInterval(-configuration.rollingWindowSeconds)
        let session = try await client.discoverSession()

        // 1. Persist/update AccountRecord from session.
        let sessionURL = await client.configuration.sessionURL
        try await database.writer.write { db in
            let existing = try AccountRecord.fetchOne(
                db,
                sql: "SELECT * FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            )
            let record = SyncRecordMapper.accountRecord(
                from: session,
                accountId: accountId,
                sessionUrl: sessionURL,
                existing: existing,
                now: now
            )
            try record.save(db)
        }

        // 2. One request for what the first screen needs: mailboxes, identities (compose needs them) and the
        //    newest mail. The Email & Thread state tokens are read BEFORE `Email/query`, in the same request
        //    (its calls run in order), so mail arriving or destroyed during a long bootstrap is NEVER missed
        //    by a later `/changes`.
        let chunkSize = max(1, min(session.maxObjectsInGet, 100))
        let windowFilter = EmailFilter.condition(EmailFilterCondition(after: cutoffDate))
        let newestFirst = [Comparator(property: "receivedAt", isAscending: false)]
        let account: [String: JSONValue] = ["accountId": .string(accountId)]
        let noIds = account.merging(["ids": .array([])]) { _, new in new }
        var builder = JMAPRequestBuilder()
        let mailboxesCall = builder.addRaw(method: "Mailbox/get", arguments: account)
        let identitiesCall = builder.addRaw(method: "Identity/get", arguments: account)
        let emailStateCall = builder.addRaw(
            method: "Email/get",
            arguments: noIds.merging(["properties": .array([.string(EmailProperty.id)])]) { _, new in new }
        )
        let threadStateCall = builder.addRaw(method: "Thread/get", arguments: noIds)
        // A call that refers to another has to travel with it.
        var newestCalls: (query: String, get: String)?
        if session.maxCallsInRequest >= 2 {
            let query = try builder.add(
                method: "Email/query",
                arguments: EmailQueryRequest(
                    accountId: accountId, filter: windowFilter, sort: newestFirst,
                    position: 0, limit: chunkSize, calculateTotal: true
                )
            )
            let get = builder.addRaw(
                method: "Email/get",
                arguments: account.merging(["properties": .array(SyncEmailProperties.metadata.map { .string($0) })]) { _, new in new },
                references: ["ids": ResultReference(resultOf: query, name: "Email/query", path: "/ids")]
            )
            newestCalls = (query, get)
        }
        let first = try await client.execute(builder.build())

        let mailboxes = try first.decodeResponse(GetResponse<Mailbox>.self, forCallId: mailboxesCall)
        try await storeAllMailboxes(mailboxes, syncStartedAt: now.timeIntervalSince1970)
        let identities = try first.decodeResponse(GetResponse<Identity>.self, forCallId: identitiesCall)
        try await saveAllIdentities(identities.list, state: identities.state)
        let preQueryEmailState = try first.decodeResponse(GetResponse<Email>.self, forCallId: emailStateCall).state
        let preQueryThreadState = try first.decodeResponse(GetResponse<JMAPThread>.self, forCallId: threadStateCall).state

        var earliestEmailState: String? = preQueryEmailState.isEmpty ? nil : preQueryEmailState
        var fetchedIds: [String] = []
        var totalEmails = 0

        // 3. Show the newest mail before asking for anything else.
        var newestPage: QueryResponse?
        if let newestCalls {
            let query = try first.decodeResponse(QueryResponse.self, forCallId: newestCalls.query)
            let newest = try first.decodeResponse(GetResponse<Email>.self, forCallId: newestCalls.get)
            if earliestEmailState == nil, !newest.state.isEmpty {
                earliestEmailState = newest.state
            }
            newestPage = query
            totalEmails = query.total ?? query.ids.count
            await onProgress?(0, totalEmails)
            if !newest.list.isEmpty {
                fetchedIds = try await storeWindowEmails(newest.list)
                await onProgress?(fetchedIds.count, totalEmails)
            }
        }

        // 4. Submissions and contacts come alongside the rest of the mail, so that they never delay it.
        //    A bootstrap cut off before they are stored leaves them without a state token, so the next
        //    delta sync fetches them.
        async let others = storeSubmissionsAndContacts(now: now)

        // 5. The rest of the window. Older mail waits until this is on screen.
        var remaining: [String] = []
        if newestPage?.reachesEnd != true {
            let newestIds = Set(newestPage?.ids ?? [])
            remaining = try await queryEmailIds(filter: windowFilter, startingWith: newestPage)
                .filter { !newestIds.contains($0) }
            totalEmails = newestIds.count + remaining.count
            if newestCalls == nil {
                await onProgress?(0, totalEmails)
            }
        }
        let idChunks = remaining.isEmpty ? [] : JMAPRequestChunker.chunkIDs(remaining, maxObjectsInGet: chunkSize)

        for chunk in idChunks {
            try Task.checkCancellation()
            let response = try await client.getEmails(
                accountId: accountId,
                ids: chunk,
                properties: SyncEmailProperties.metadata
            )
            if earliestEmailState == nil, !response.state.isEmpty {
                earliestEmailState = response.state
            }
            fetchedIds += try await storeWindowEmails(response.list)
            await onProgress?(fetchedIds.count, totalEmails)
        }

        // 8. Save pre-query Email & Thread sync states, mark lastFullSyncAt, and initialize
        //    `lastNotifiedReceivedAt` baseline from Inbox so NSE reliably detects post-bootstrap mail.
        let finalEmailState = earliestEmailState
        let windowIds = fetchedIds
        try await database.writer.write { db in
            // Nothing on a new install. An interrupted bootstrap leaves mail that may have changed since.
            try StaleEmails.queueAll(
                accountId: accountId, except: windowIds, recentSince: cutoffDate.timeIntervalSince1970, in: db
            )
            if let finalEmailState, !finalEmailState.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .email,
                    stateToken: finalEmailState,
                    oldestEagerSyncDate: cutoffDate.timeIntervalSince1970,
                    now: now,
                    in: db
                )
            }
            try Self.forgetCompleteThreads(accountId: accountId, in: db)
            // The window starts afresh, and so does what reaches back from it.
            try MailboxHistory.forgetAll(accountId: accountId, in: db)
            try db.execute(
                sql: "DELETE FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, SyncDataType.olderEmail.rawValue]
            )
            if !preQueryThreadState.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .thread,
                    stateToken: preQueryThreadState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }
            let inboxId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.inbox,
                in: db
            )
            let maxInboxReceivedAt: Double?
            if let inboxId {
                maxInboxReceivedAt = try Double.fetchOne(
                    db,
                    sql: "SELECT MAX(receivedAt) FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                    arguments: [accountId, inboxId]
                )
            } else {
                maxInboxReceivedAt = nil
            }
            let initialNotifiedAt = maxInboxReceivedAt ?? now.timeIntervalSince1970
            let hasWatermark = try Double.fetchOne(
                db,
                sql: "SELECT lastNotifiedReceivedAt FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            ) != nil
            if !hasWatermark {
                try NotificationLedger.recordExisting(accountId: accountId, upTo: initialNotifiedAt, in: db)
            }
            try db.execute(
                sql: """
                    UPDATE accounts
                    SET lastFullSyncAt = ?,
                        lastNotifiedReceivedAt = COALESCE(lastNotifiedReceivedAt, ?),
                        updatedAt = ?
                    WHERE accountId = ?
                """,
                arguments: [now.timeIntervalSince1970, initialNotifiedAt, now.timeIntervalSince1970, accountId]
            )
        }

        let (submissionCount, contactCount) = try await others
        return SyncBootstrapResult(
            mailboxCount: mailboxes.list.count,
            emailCount: fetchedIds.count,
            identityCount: identities.list.count,
            contactCount: contactCount,
            submissionCount: submissionCount,
            oldestEagerSyncDate: cutoffDate
        )
    }

    private func storeWindowEmails(_ emails: [Email]) async throws -> [String] {
        let records = emails.map {
            SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false, validator: dkimValidator)
        }
        try await database.writer.write { [accountId, projector] db in
            var affectedThreads = Set<String>()
            for record in records {
                try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                affectedThreads.insert(record.threadId)
            }
            try MailboxCounts.serverHas(records, in: db)
            let rebasedThreads = try MutationOutbox.rebasePendingMutations(
                onto: .emails(records.map(\.id)), accountId: accountId, in: db
            )
            affectedThreads.formUnion(rebasedThreads)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
        }
        return records.map(\.id)
    }

    /// Stores what a bootstrap needs besides mail: pending submissions, and contacts if supported.
    private func storeSubmissionsAndContacts(now: Date) async throws -> (submissions: Int, contacts: Int) {
        // An earlier, interrupted bootstrap may have stored some that are gone since. No `/changes` after
        // the state saved here would say so, so each one not listed is asked about.
        let stored = try await database.reader.read { [accountId] db in
            try String.fetchAll(db, sql: "SELECT id FROM email_submissions WHERE accountId = ?", arguments: [accountId])
        }
        let response = try await fetchAllSubmissions()
        var submissions = response.list
        var goneIds: [String] = []
        let unlisted = Array(Set(stored).subtracting(submissions.map(\.id)))
        if !unlisted.isEmpty {
            let maxObjectsInGet = try await client.discoverSession().maxObjectsInGet
            for chunk in JMAPRequestChunker.chunkIDs(unlisted, maxObjectsInGet: maxObjectsInGet) {
                let found = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
                submissions += found.list
                goneIds += found.notFound
            }
        }
        _ = try await applySubmissions(
            submissions,
            destroyedIds: goneIds,
            previousState: nil,
            newState: response.state,
            syncStartedAt: now.timeIntervalSince1970,
            isFullReconcile: false,
            isFinalPage: false
        )

        guard case .available(let contacts) = try await client.getContactCards(accountId: accountId) else {
            return (submissions.count, 0)
        }
        return (submissions.count, try await saveAllContacts(contacts.list, state: contacts.state))
    }

    // MARK: - Older Mail

    /// Stores the mail from before the window that `EagerSyncPolicy` wants, once per account: after the
    /// bootstrap, or after upgrading from a version that didn't. Does nothing once it has finished, and
    /// starts again if it was interrupted. Delta sync can run meanwhile.
    public func fetchOlderEmailsIfNeeded() async throws {
        guard try await readSyncStateRecord(for: .email) != nil,
              try await readSyncStateRecord(for: .olderEmail) == nil
        else { return }
        let session = try await client.discoverSession()
        let chunkSize = max(1, min(session.maxObjectsInGet, 100))

        // A sync meanwhile may have left mail out, or moved the window: what was found then says nothing
        // about how far the mailboxes reach, so it is asked for again.
        try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
            let cutoff = try await readSyncStateRecord(for: .email)?.oldestEagerSyncDate
                ?? configuration.now().addingTimeInterval(-configuration.rollingWindowSeconds).timeIntervalSince1970
            let older = try await queryOlderEmailIds(policy: try await eagerSyncPolicy(cutoff: cutoff))
            let ids = older.ids
            for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: chunkSize) where !chunk.isEmpty {
                try Task.checkCancellation()
                try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
                    // Stored rows are delta sync's to keep up to date.
                    let cached = try await database.reader.read { db in
                        Set(try Self.filterCachedEmailIds(accountId: accountId, ids: chunk, in: db))
                    }
                    let missing = chunk.filter { !cached.contains($0) }
                    guard !missing.isEmpty else { return true }
                    let response = try await client.getEmails(
                        accountId: accountId,
                        ids: missing,
                        properties: SyncEmailProperties.metadata
                    )
                    let records = response.list.map {
                        SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false, validator: dkimValidator)
                    }
                    return try await database.writer.write { [accountId, projector] db in
                        guard try isCurrent(db, response.state) else { return false }
                        var affectedThreads = Set<String>()
                        let cached = try Set(Self.filterCachedEmailIds(accountId: accountId, ids: records.map(\.id), in: db))
                        let new = records.filter { !cached.contains($0.id) }
                        for record in new {
                            try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                            affectedThreads.insert(record.threadId)
                        }
                        try Self.queueNewThreads(affectedThreads, as: .sweep, accountId: accountId, in: db)
                        affectedThreads.formUnion(try MutationOutbox.rebasePendingMutations(
                            onto: .emails(new.map(\.id)), accountId: accountId, in: db
                        ))
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                        return true
                    }
                }
            }

            let now = configuration.now()
            return try await database.writer.write { [accountId] db in
                guard try isCurrent(db, nil) else { return false }
                try Self.recordHistory(older, accountId: accountId, in: db)
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .olderEmail,
                    stateToken: "done",
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
                return true
            }
        }
    }

    // MARK: - Stale Mail

    /// Brings mail that a resync didn't fetch up to date, in batches until none is queued: each email takes
    /// the server's `mailboxIds` and `keywords`, or is deleted if the server no longer has it. Mail on show
    /// comes first; the rest only while `mayCheckRest` allows.
    public func refreshStaleEmails(mayCheckRest: @Sendable () async -> Bool = { true }) async throws {
        while true {
            try Task.checkCancellation()
            let batch = try await database.reader.read { [accountId] db in
                try StaleEmails.next(accountId: accountId, limit: 500, in: db)
            }
            guard !batch.ids.isEmpty else { return }
            if !batch.onShow {
                guard await mayCheckRest() else { return }
            }
            let session = try await client.discoverSession()
            let chunk = Array(batch.ids.prefix(max(1, session.maxObjectsInGet)))

            try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
                let response = try await client.getEmails(
                    accountId: accountId,
                    ids: chunk,
                    properties: SyncEmailProperties.mutable
                )
                return try await database.writer.write { [accountId, projector] db in
                    guard try isCurrent(db, response.state) else { return false }
                    var affectedThreads = try EmailRecord.deleteEmails(accountId: accountId, ids: response.notFound, in: db)
                    let stored = try EmailFlags.fetch(accountId: accountId, ids: response.list.map(\.id), in: db)
                    var storedById = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
                    var updated: [String] = []
                    for email in response.list {
                        // Unchanged rows are left alone, so that lists don't reload for nothing.
                        guard var flags = storedById.removeValue(forKey: email.id),
                              try flags.update(
                                keywords: (email.keywords ?? [:]).filter(\.value),
                                mailboxIds: Set((email.mailboxIds ?? [:]).filter(\.value).keys),
                                accountId: accountId,
                                in: db
                              )
                        else { continue }
                        affectedThreads.insert(flags.threadId)
                        updated.append(flags.id)
                    }
                    try StaleEmails.remove(accountId: accountId, ids: chunk, in: db)
                    if !affectedThreads.isEmpty {
                        affectedThreads.formUnion(try MutationOutbox.rebasePendingMutations(
                            onto: .emails(updated), accountId: accountId, in: db
                        ))
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }
                    return true
                }
            }
        }
    }

    // MARK: - Thread Completion

    // Only some of a thread's emails may be stored: a reply to an old conversation arrives alone.
    // `thread_completeness` records which threads have them all, and which are still to be completed.

    /// The values of `thread_completeness.pending`, most urgent first after `complete`.
    private enum ThreadPending: Int {
        case complete = 0, changed, sweep
    }

    private static let completionBatchSize = 25

    /// Completes queued threads, in batches until none is left: first those changed on the server, then,
    /// while `maySweep` allows, those of the sweep owed after a bootstrap, an upgrade or missed changes.
    public func completePendingThreads(maySweep: @Sendable () async -> Bool = { true }) async throws {
        try await queueSweepIfOwed()
        while true {
            try Task.checkCancellation()
            let batch = try await database.reader.read { [accountId] db in
                // CROSS JOIN keeps the few pending rows outermost, so nothing pending costs nothing.
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT t.threadId, t.pending FROM thread_completeness AS t
                        CROSS JOIN emails AS e ON e.accountId = t.accountId AND e.threadId = t.threadId
                        WHERE t.accountId = ? AND t.pending > 0
                        GROUP BY t.threadId
                        ORDER BY t.pending, MAX(e.receivedAt) DESC
                        LIMIT ?
                    """,
                    arguments: [accountId, Self.completionBatchSize]
                ).map { (id: $0["threadId"] as String, pending: $0["pending"] as Int) }
            }
            guard let first = batch.first else { return }
            if first.pending == ThreadPending.sweep.rawValue {
                guard await maySweep() else { return }
            }
            let ids = batch.filter { $0.pending == first.pending }.map(\.id)
            guard try await completeThreads(ids) else { return }
        }
    }

    /// Queues every stored thread, once. The queue is in the database, so it survives a restart.
    private func queueSweepIfOwed() async throws {
        guard try await readStateToken(for: .thread) != nil,
              try await readSyncStateRecord(for: .threadSweep) == nil
        else { return }
        let now = configuration.now()
        try await database.writer.write { [accountId] db in
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO thread_completeness (accountId, threadId, pending)
                    SELECT DISTINCT accountId, threadId, ? FROM emails
                    WHERE accountId = ? AND threadId NOT LIKE 'c-%'
                """,
                arguments: [ThreadPending.sweep.rawValue, accountId]
            )
            try Self.saveSyncState(
                accountId: accountId,
                dataType: .threadSweep,
                stateToken: "queued",
                oldestEagerSyncDate: nil,
                now: now,
                in: db
            )
        }
    }

    /// Stores the metadata of any email missing from `threadIds`; bodies are downloaded as usual.
    /// Makes no request for threads already known to be complete.
    ///
    /// - Returns: Whether all of them are now marked complete, which needs a stored `Thread` state.
    @discardableResult
    public func completeThreads(_ threadIds: [String]) async throws -> Bool {
        try Task.checkCancellation()
        let complete = try await database.reader.read { [accountId] db in
            var complete = Set<String>()
            for chunk in JMAPRequestChunker.chunkIDs(threadIds, maxObjectsInGet: 400) where !chunk.isEmpty {
                let placeholders = databaseQuestionMarks(count: chunk.count)
                complete.formUnion(try String.fetchAll(
                    db,
                    sql: """
                        SELECT threadId FROM thread_completeness
                        WHERE accountId = ? AND pending = 0 AND threadId IN (\(placeholders))
                    """,
                    arguments: StatementArguments([accountId] + chunk)
                ))
            }
            return complete
        }
        // A thread only this phone knows about has nothing to fetch.
        let unchecked = threadIds.filter { !complete.contains($0) && !MutationOutbox.isClientGeneratedId($0) }
        guard !unchecked.isEmpty else { return true }
        let session = try await client.discoverSession()
        let maxObjectsInGet = max(1, min(session.maxObjectsInGet, 100))
        var markedAll = true

        for chunk in JMAPRequestChunker.chunkIDs(unchecked, maxObjectsInGet: min(maxObjectsInGet, Self.completionBatchSize))
        where !chunk.isEmpty {
            try Task.checkCancellation()
            try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
                let threadStateBefore = try await database.reader.read { [accountId] db in
                    try FetchGuard.stateToken(.thread, accountId: accountId, in: db)
                }
                let threads = try await client.getThreads(accountId: accountId, ids: chunk)
                let listed = threads.list.flatMap(\.emailIds)
                let cached = try await database.reader.read { [accountId] db in
                    Set(try Self.filterCachedEmailIds(accountId: accountId, ids: listed, in: db))
                }
                var records: [EmailRecord] = []
                var emailState: String?
                let missing = listed.filter { !cached.contains($0) }
                for ids in JMAPRequestChunker.chunkIDs(missing, maxObjectsInGet: maxObjectsInGet) where !ids.isEmpty {
                    let response = try await client.getEmails(
                        accountId: accountId,
                        ids: ids,
                        properties: SyncEmailProperties.metadata
                    )
                    emailState = emailState ?? response.state
                    records += response.list.map {
                        SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false, validator: dkimValidator)
                    }
                }

                let outcome = try await database.writer.write { [accountId, projector, records, emailState] db -> (done: Bool, marked: Bool) in
                    // A sync may since have taken in a change to these threads. Checked before writing anything.
                    guard try FetchGuard.isCurrent(
                        .thread, since: threadStateBefore, responseState: threads.state, accountId: accountId, in: db
                    ) else { return (false, false) }
                    if !records.isEmpty {
                        guard try isCurrent(db, emailState) else { return (false, false) }
                        var affectedThreads = Set<String>()
                        let cached = try Set(Self.filterCachedEmailIds(accountId: accountId, ids: records.map(\.id), in: db))
                        let new = records.filter { !cached.contains($0.id) }
                        for record in new {
                            try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                            affectedThreads.insert(record.threadId)
                        }
                        // A batch that adds nothing must not make the list reload.
                        if !affectedThreads.isEmpty {
                            affectedThreads.formUnion(try MutationOutbox.rebasePendingMutations(
                                onto: .emails(new.map(\.id)), accountId: accountId, in: db
                            ))
                            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                        }
                    }
                    return (true, try Self.markComplete(chunk, accountId: accountId, in: db))
                }
                if outcome.done, !outcome.marked { markedAll = false }
                return outcome.done
            }
        }
        return markedAll
    }

    /// Records that `threadId` is complete, for a caller that has just stored the whole of it: all of
    /// `emailIds`, listed by a `Thread/get` at `responseState` and asked for at `since`.
    func markThreadComplete(_ threadId: String, emailIds: [String], since: String?, responseState: String) async throws {
        try await database.writer.write { [accountId] db in
            guard try FetchGuard.isCurrent(.thread, since: since, responseState: responseState, accountId: accountId, in: db),
                  try Self.filterCachedEmailIds(accountId: accountId, ids: emailIds, in: db).count == emailIds.count
            else { return }
            _ = try Self.markComplete([threadId], accountId: accountId, in: db)
        }
    }

    /// Without a `Thread` state, later changes would never be reported, so nothing is marked.
    private static func markComplete(_ threadIds: [String], accountId: String, in db: Database) throws -> Bool {
        guard try FetchGuard.stateToken(.thread, accountId: accountId, in: db)?.isEmpty == false else { return false }
        for threadId in threadIds {
            try setPending(.complete, threadId: threadId, accountId: accountId, in: db)
        }
        return true
    }

    private static func setPending(_ pending: ThreadPending, threadId: String, accountId: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO thread_completeness (accountId, threadId, pending) VALUES (?, ?, ?)
                ON CONFLICT(accountId, threadId) DO UPDATE SET pending = excluded.pending
            """,
            arguments: [accountId, threadId, pending.rawValue]
        )
    }

    /// Queues the threads of newly stored mail that aren't queued or complete already.
    private static func queueNewThreads(
        _ threadIds: Set<String>,
        as pending: ThreadPending,
        accountId: String,
        in db: Database
    ) throws {
        for threadId in threadIds {
            try db.execute(
                sql: "INSERT OR IGNORE INTO thread_completeness (accountId, threadId, pending) VALUES (?, ?, ?)",
                arguments: [accountId, threadId, pending.rawValue]
            )
        }
    }

    /// Changes to threads may have been missed, so every stored one is to be checked again.
    private static func forgetCompleteThreads(accountId: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM thread_completeness WHERE accountId = ?", arguments: [accountId])
        try db.execute(
            sql: "DELETE FROM sync_states WHERE accountId = ? AND dataType = ?",
            arguments: [accountId, SyncDataType.threadSweep.rawValue]
        )
    }

    /// Drops queued threads none of whose emails are stored, like old mail a bulk change touched.
    private func pruneThreadQueue() async throws {
        try await database.writer.write { [accountId] db in
            try db.execute(
                sql: """
                    DELETE FROM thread_completeness
                    WHERE accountId = ? AND pending > 0 AND NOT EXISTS (
                        SELECT 1 FROM emails
                        WHERE emails.accountId = thread_completeness.accountId
                          AND emails.threadId = thread_completeness.threadId
                    )
                """,
                arguments: [accountId]
            )
        }
    }

    // MARK: - Incremental Delta Sync

    /// Runs incremental `/changes` loops for Mailbox, Thread, Email, EmailSubmission, Identity,
    /// and ContactCard (if supported), respecting `hasMoreChanges`, out-of-window policy,
    /// atomic mutation rebasing, `cannotCalculateChanges` recovery, and scheduled submission finalization.
    /// Every type's first page arrives in one request (`fetchFirstPages`), and is applied mail first.
    public func performDeltaSync(
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> DeltaSyncResult {
        let syncStartedAt = configuration.now().timeIntervalSince1970
        syncsBegun += 1
        let syncNumber = syncsBegun
        let session = try await client.discoverSession()

        var mailboxesUpdated = 0
        var mailboxesDestroyed = 0
        var emailsCreatedOrUpdated = 0
        var emailsDestroyed = 0
        var outOfWindowUpdatesIgnored = 0
        var submissionsUpdated = 0
        var scheduledSubmissionsFinalized = 0
        var identitiesUpdated = 0
        var contactsUpdated = 0
        var contactsSupported = session.supportsContacts(accountId: accountId)
        var recalculatedTypes = Set<SyncDataType>()

        let maxObjectsInGet = max(1, session.maxObjectsInGet)
        let maxChangesPerPage = max(50, min(maxObjectsInGet, 500))

        // Usually the whole sync: what follows applies it, mail first, and asks only for what is left.
        // The page is small, as every type's objects are in memory at once, and no more than one
        // referring `/get` can return.
        var ahead = try await fetchFirstPages(session: session, maxChanges: min(maxObjectsInGet, 100))

        // 1. Mailbox/changes
        do {
            let mbRes = try await syncMailboxChanges(
                syncStartedAt: syncStartedAt,
                maxObjectsInGet: maxObjectsInGet,
                maxChanges: maxChangesPerPage,
                ahead: ahead.mailbox.take()
            )
            mailboxesUpdated = mbRes.updated
            mailboxesDestroyed = mbRes.destroyed
            if mbRes.recalculated { recalculatedTypes.insert(.mailbox) }
        }

        // 2. Thread/changes
        let threadRes = try await syncThreadChanges(maxChanges: maxChangesPerPage, ahead: ahead.thread.take())
        if threadRes.recalculated { recalculatedTypes.insert(.thread) }

        // 3. Email/changes (includes Thread/changes affected threads + rebase + ThreadSummaryProjector)
        let emailRes = try await syncEmailChanges(
            syncStartedAt: syncStartedAt,
            extraAffectedThreads: threadRes.affectedThreads,
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.email.take(),
            onProgress: onProgress
        )
        emailsCreatedOrUpdated = emailRes.createdOrUpdated
        emailsDestroyed = emailRes.destroyed
        outOfWindowUpdatesIgnored = emailRes.outOfWindowIgnored
        if emailRes.recalculated { recalculatedTypes.insert(.email) }
        // Only now are the emails of new threads stored.
        try await pruneThreadQueue()

        // 4. EmailSubmission/changes (detects scheduled submissions transitioning to `final`)
        let subRes = try await syncSubmissionChanges(
            syncStartedAt: syncStartedAt,
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.submission.take()
        )
        submissionsUpdated = subRes.updated
        scheduledSubmissionsFinalized = subRes.scheduledFinalized
        if subRes.recalculated { recalculatedTypes.insert(.emailSubmission) }

        // 5. Identity/changes
        let idRes = try await syncIdentityChanges(
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.identity.take()
        )
        identitiesUpdated = idRes.updated
        if idRes.recalculated { recalculatedTypes.insert(.identity) }

        // 6. ContactCard/changes (gracefully skipped when unsupported)
        let contactRes = try await syncContactCardChanges(
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.contact.take()
        )
        contactsUpdated = contactRes.updated
        contactsSupported = contactRes.supported
        if contactRes.recalculated { recalculatedTypes.insert(.contactCard) }
        lastSyncFinished = max(lastSyncFinished, syncNumber)

        return DeltaSyncResult(
            mailboxesUpdated: mailboxesUpdated,
            mailboxesDestroyed: mailboxesDestroyed,
            emailsCreatedOrUpdated: emailsCreatedOrUpdated,
            emailsDestroyed: emailsDestroyed,
            outOfWindowUpdatesIgnored: outOfWindowUpdatesIgnored,
            submissionsUpdated: submissionsUpdated,
            scheduledSubmissionsFinalized: scheduledSubmissionsFinalized,
            identitiesUpdated: identitiesUpdated,
            contactsUpdated: contactsUpdated,
            contactsSupported: contactsSupported,
            recalculatedTypes: recalculatedTypes
        )
    }

    // MARK: - Fetching Ahead

    /// A type's first page of `/changes`, with the objects it names, fetched along with the other types'.
    private struct FirstPage<Item: Sendable>: Sendable {
        let sinceState: String
        let changes: ChangesResponse
        /// `nil` if they weren't asked for, or not all returned: then they are fetched as for any page.
        var fetched: (list: [Item], notFound: [String])?
    }

    private struct FirstPages: Sendable {
        var mailbox: FirstPage<Mailbox>?
        var thread: FirstPage<JMAPThread>?
        var email: FirstPage<Email>?
        var submission: FirstPage<EmailSubmission>?
        var identity: FirstPage<Identity>?
        var contact: FirstPage<ContactCard>?
    }

    private struct PageCalls {
        let sinceState: String
        let changes: String
        var gets: [String] = []
    }

    /// Asks for every type's changes, and the objects they say were created or updated, in one request.
    /// Only what succeeded is returned: each type's own loop asks for the rest, and deals with its errors.
    private func fetchFirstPages(session: JMAPSession, maxChanges: Int) async throws -> FirstPages {
        let tokens = try await database.reader.read { [accountId] db in
            try Row.fetchAll(db, sql: "SELECT dataType, stateToken FROM sync_states WHERE accountId = ?", arguments: [accountId])
                .reduce(into: [String: String]()) { $0[$1["dataType"]] = $1["stateToken"] }
        }
        var builder = JMAPRequestBuilder()

        func add(_ type: SyncDataType, getting: Bool = true, properties: [String]? = nil) throws -> PageCalls? {
            guard let sinceState = tokens[type.rawValue], !sinceState.isEmpty else { return nil }
            let method = "\(type.rawValue)/changes"
            var calls = PageCalls(sinceState: sinceState, changes: try builder.add(
                method: method,
                arguments: ChangesRequest(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
            ))
            // The calls that refer to it have to travel with it.
            guard getting, session.maxCallsInRequest >= 3 else { return calls }
            var arguments: [String: JSONValue] = ["accountId": .string(accountId)]
            if let properties {
                arguments["properties"] = .array(properties.map { .string($0) })
            }
            calls.gets = ["/created", "/updated"].map { path in
                builder.addRaw(
                    method: "\(type.rawValue)/get",
                    arguments: arguments,
                    references: ["ids": ResultReference(resultOf: calls.changes, name: method, path: path)]
                )
            }
            return calls
        }

        let mailbox = try add(.mailbox)
        let thread = try add(.thread, getting: false)
        let email = try add(.email, properties: SyncEmailProperties.metadata)
        let submission = try add(.emailSubmission)
        let identity = try add(.identity)
        let contact = session.supportsContacts(accountId: accountId) ? try add(.contactCard) : nil
        guard !builder.isEmpty else { return FirstPages() }

        let response: JMAPResponse
        do {
            response = try await client.execute(builder.build())
        } catch JMAPError.requestProblem, JMAPError.methodError {
            // The server won't take the request as a whole (a limit, or a capability it rejects).
            return FirstPages()
        }

        func page<Item: Decodable & Sendable & Identifiable>(_ calls: PageCalls?) -> FirstPage<Item>? where Item.ID == String {
            guard let calls,
                  let changes = try? response.decodeResponse(ChangesResponse.self, forCallId: calls.changes)
            else { return nil }
            var page = FirstPage<Item>(sinceState: calls.sinceState, changes: changes)
            let parts = calls.gets.compactMap {
                try? response.decodeResponse(GetResponse<Item>.self, forCallId: $0)
            }
            if !calls.gets.isEmpty, parts.count == calls.gets.count {
                let list = parts.flatMap(\.list)
                let notFound = parts.flatMap(\.notFound)
                // An answer cut short would lose those changes for good once the state is saved.
                if Set(list.map(\.id)).union(notFound).isSuperset(of: changes.created + changes.updated) {
                    page.fetched = (list, notFound)
                }
            }
            return page
        }

        return FirstPages(
            mailbox: page(mailbox),
            thread: page(thread),
            email: page(email),
            submission: page(submission),
            identity: page(identity),
            contact: page(contact)
        )
    }

    // MARK: - Per-Type Delta Sync Implementations

    /// Rolls back the write of a page that would drop changes to mailboxes not fetched with it.
    private struct MissingMailboxes: Error {
        let ids: Set<String>
    }

    private func syncMailboxChanges(
        syncStartedAt: Double,
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<Mailbox>?
    ) async throws -> (updated: Int, destroyed: Int, recalculated: Bool) {
        guard var sinceState = try await readStateToken(for: .mailbox), !sinceState.isEmpty else {
            let count = try await reconcileAllMailboxes(syncStartedAt: syncStartedAt)
            return (count, 0, true)
        }

        var totalUpdated = 0
        var totalDestroyed = 0
        // Good only for the state it was asked at.
        var next = ahead?.sinceState == sinceState ? ahead : nil
        // To fetch with the page, though it may not list them.
        var alsoNeeded = Set<String>()

        while true {
            let page = next
            next = nil
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getMailboxChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let count = try await reconcileAllMailboxes(syncStartedAt: syncStartedAt)
                return (count, totalDestroyed, true)
            }

            let isFinalPage = !changes.hasMoreChanges || changes.newState == sinceState
            var fetchIds = page?.fetched == nil ? Set(changes.created + changes.updated) : []
            fetchIds.formUnion(alsoNeeded)
            var fetchedMailboxes: [Mailbox] = page?.fetched?.list ?? []
            // `/changes` may leave out a mailbox made and deleted since the state, though it is stored here.
            var goneIds = changes.destroyed + (page?.fetched?.notFound ?? [])
            for chunk in JMAPRequestChunker.chunkIDs(Array(fetchIds), maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let getResp = try await client.getMailboxes(accountId: accountId, ids: chunk)
                fetchedMailboxes.append(contentsOf: getResp.list)
                goneIds += getResp.notFound
            }

            let now = configuration.now()
            let previousState = sinceState
            let immutableGoneIds = goneIds
            let immutableFetchedMailboxes = fetchedMailboxes
            let broughtIds = alsoNeeded.union(changes.created + changes.updated + changes.destroyed)

            do {
                try await database.writer.write { db in
                    let binsBefore = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
                    for mb in immutableFetchedMailboxes {
                        let existing = try MailboxRecord.fetchOne(
                            db,
                            sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                            arguments: [accountId, mb.id]
                        )
                        let record = SyncRecordMapper.mailboxRecord(from: mb, accountId: accountId, existing: existing)
                        try record.save(db)
                    }

                    for destroyedId in immutableGoneIds {
                        try db.execute(
                            sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                            arguments: [accountId, destroyedId]
                        )
                    }

                    try Self.saveSyncState(
                        accountId: accountId,
                        dataType: .mailbox,
                        stateToken: changes.newState,
                        oldestEagerSyncDate: nil,
                        now: now,
                        in: db
                    )

                    if isFinalPage {
                        try MailboxCounts.serverCounted(accountId: accountId, requestedAt: syncStartedAt, in: db)
                    }
                    let unsure = try MutationOutbox.pruneCaughtUpAckedMutations(
                        accountId: accountId,
                        dataType: .mailbox,
                        previousSyncState: previousState,
                        currentSyncState: changes.newState,
                        deltaRequestStartedAt: syncStartedAt,
                        isFinalPage: isFinalPage,
                        in: db
                    )
                    guard unsure.isSubset(of: broughtIds) else {
                        throw MissingMailboxes(ids: unsure.subtracting(broughtIds))
                    }
                    // Which mailboxes are Trash and Spam decides what a change does and where mail is listed.
                    let binsAfter = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
                    var affectedThreads = try MutationOutbox.rebasePendingMutations(
                        onto: binsAfter == binsBefore ? .mailboxes(immutableFetchedMailboxes.map(\.id)) : .everything,
                        accountId: accountId,
                        in: db
                    )
                    affectedThreads.formUnion(try ThreadSummaryProjector.threadIds(
                        inBinsChangedSince: binsBefore, accountId: accountId, in: db
                    ))
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
            } catch let error as MissingMailboxes {
                // Nothing is written yet. The same page again, with at least one mailbox more than before.
                alsoNeeded.formUnion(error.ids)
                continue
            }
            alsoNeeded = []

            totalUpdated += fetchedMailboxes.count
            totalDestroyed += changes.destroyed.count

            if isFinalPage {
                break
            }
            sinceState = changes.newState
        }

        return (totalUpdated, totalDestroyed, false)
    }

    private func reconcileAllMailboxes(syncStartedAt: Double) async throws -> Int {
        let response = try await client.getMailboxes(accountId: accountId)
        try await storeAllMailboxes(response, syncStartedAt: syncStartedAt)
        return response.list.count
    }

    /// Makes the stored mailboxes those of `response`, which lists them all.
    private func storeAllMailboxes(_ response: GetResponse<Mailbox>, syncStartedAt: Double) async throws {
        let now = configuration.now()
        let serverIds = Set(response.list.map(\.id))

        try await database.writer.write { db in
            let binsBefore = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
            let existingRows = try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ?",
                arguments: [accountId]
            )
            let existingById = Dictionary(uniqueKeysWithValues: existingRows.map { ($0.id, $0) })

            for mb in response.list {
                let rec = SyncRecordMapper.mailboxRecord(from: mb, accountId: accountId, existing: existingById[mb.id])
                try rec.save(db)
            }

            for local in existingRows where !serverIds.contains(local.id) && !MutationOutbox.isClientGeneratedId(local.id) {
                try db.execute(
                    sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, local.id]
                )
            }

            try Self.saveSyncState(
                accountId: accountId,
                dataType: .mailbox,
                stateToken: response.state,
                oldestEagerSyncDate: nil,
                now: now,
                in: db
            )
            try MailboxCounts.serverCounted(accountId: accountId, requestedAt: syncStartedAt, in: db)
            try MutationOutbox.pruneCaughtUpAckedMutations(
                accountId: accountId,
                dataType: .mailbox,
                previousSyncState: nil,
                currentSyncState: response.state,
                deltaRequestStartedAt: syncStartedAt,
                isFullReconcile: true,
                in: db
            )
            var affectedThreads = try MutationOutbox.rebasePendingMutations(onto: .everything, accountId: accountId, in: db)
            affectedThreads.formUnion(try ThreadSummaryProjector.threadIds(
                inBinsChangedSince: binsBefore, accountId: accountId, in: db
            ))
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
    }

    private func syncThreadChanges(
        maxChanges: Int,
        ahead: FirstPage<JMAPThread>?
    ) async throws -> (affectedThreads: Set<String>, recalculated: Bool) {
        guard var sinceState = try await readStateToken(for: .thread), !sinceState.isEmpty else {
            let emptyResp = try await client.getThreads(accountId: accountId, ids: [])
            if !emptyResp.state.isEmpty {
                let now = configuration.now()
                try await database.writer.write { db in
                    // Changes from before this token are never reported.
                    try Self.forgetCompleteThreads(accountId: accountId, in: db)
                    try Self.saveSyncState(
                        accountId: accountId,
                        dataType: .thread,
                        stateToken: emptyResp.state,
                        oldestEagerSyncDate: nil,
                        now: now,
                        in: db
                    )
                }
            }
            return ([], false)
        }

        var affected = Set<String>()
        var next = ahead?.sinceState == sinceState ? ahead : nil
        while true {
            let page = next
            next = nil
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getThreadChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let emptyResp = try await client.getThreads(accountId: accountId, ids: [])
                let now = configuration.now()
                try await database.writer.write { db in
                    if !emptyResp.state.isEmpty {
                        try Self.saveSyncState(
                            accountId: accountId,
                            dataType: .thread,
                            stateToken: emptyResp.state,
                            oldestEagerSyncDate: nil,
                            now: now,
                            in: db
                        )
                    }
                    try Self.forgetCompleteThreads(accountId: accountId, in: db)
                    try projector.recomputeAll(accountId: accountId, in: db)
                }
                return (affected, true)
            }

            affected.formUnion(changes.created)
            affected.formUnion(changes.updated)
            affected.formUnion(changes.destroyed)

            let now = configuration.now()
            try await database.writer.write { db in
                for threadId in changes.created + changes.updated {
                    try Self.setPending(.changed, threadId: threadId, accountId: accountId, in: db)
                }
                for threadId in changes.destroyed {
                    try db.execute(
                        sql: "DELETE FROM thread_completeness WHERE accountId = ? AND threadId = ?",
                        arguments: [accountId, threadId]
                    )
                }
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .thread,
                    stateToken: changes.newState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }

            if !changes.hasMoreChanges || changes.newState == sinceState {
                break
            }
            sinceState = changes.newState
        }

        return (affected, false)
    }

    private func syncEmailChanges(
        syncStartedAt: Double,
        extraAffectedThreads: Set<String>,
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<Email>?,
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> (createdOrUpdated: Int, destroyed: Int, outOfWindowIgnored: Int, recalculated: Bool) {
        let syncStateRecord = try await readSyncStateRecord(for: .email)
        let now = configuration.now()
        let windowCutoff = syncStateRecord?.oldestEagerSyncDate
            ?? now.addingTimeInterval(-configuration.rollingWindowSeconds).timeIntervalSince1970

        guard var sinceState = syncStateRecord?.stateToken, !sinceState.isEmpty else {
            let count = try await reconcileEmailWindow(
                syncStartedAt: syncStartedAt,
                maxObjectsInGet: maxObjectsInGet
            )
            return (count, 0, 0, true)
        }

        var totalCreatedOrUpdated = 0
        var totalDestroyed = 0
        var totalOutOfWindowIgnored = 0
        var pendingExtraThreads = extraAffectedThreads
        var emittedDeterminateProgress = false
        // A bulk change can touch any amount of old mail we don't have, so each sync takes only so much of it.
        var olderBudget = configuration.maxOlderEagerEmails
        var checkedCount = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil

        while true {
            try Task.checkCancellation()
            // Used once: a page that has to be asked for again comes from the server.
            let page = next
            next = nil
            let fetchedAhead = page?.fetched.map { fetched in
                Dictionary(fetched.list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getEmailChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let count = try await reconcileEmailWindow(
                    syncStartedAt: syncStartedAt,
                    maxObjectsInGet: maxObjectsInGet
                )
                return (count, totalDestroyed, totalOutOfWindowIgnored, true)
            }

            // Cached emails always take their changes. Others are stored only if `EagerSyncPolicy` wants them,
            // which an old email can start to do by being moved to the Inbox or pinned elsewhere.
            let cachedUpdatedSet = try await database.reader.read { db in
                Set(try Self.filterCachedEmailIds(accountId: accountId, ids: changes.updated, in: db))
            }
            let createdSet = Set(changes.created)
            let uncachedUpdatedIds = changes.updated.filter { !cachedUpdatedSet.contains($0) && !createdSet.contains($0) }
            let policy = try await eagerSyncPolicy(cutoff: windowCutoff)

            // A bulk change (say, marking old mail read) touches many emails we don't keep, so decide on
            // those from a few small properties before asking for the rest.
            var wantedIds = createdSet.union(cachedUpdatedSet)
            var olderLeft = olderBudget
            // Wanted, but over the budget.
            var skipped: [(mailboxIds: Set<String>, isPinned: Bool, receivedAt: Double)] = []
            if !uncachedUpdatedIds.isEmpty {
                // Many pages of these can take a while, with nothing to fetch in full.
                if changes.hasMoreChanges {
                    checkedCount += uncachedUpdatedIds.count
                    emittedDeterminateProgress = true
                    await onProgress?(SyncProgress(completed: checkedCount, total: checkedCount, hasMore: true))
                }
                let checked: [Email] = if let fetchedAhead {
                    uncachedUpdatedIds.compactMap { fetchedAhead[$0] }
                } else {
                    try await client.getEmails(
                        accountId: accountId,
                        ids: uncachedUpdatedIds,
                        properties: SyncEmailProperties.eagerSyncCheck
                    ).list
                }
                let newestFirst = checked.filter(policy.includes)
                    .sorted { ($0.receivedAt ?? .distantPast) > ($1.receivedAt ?? .distantPast) }
                for email in newestFirst {
                    let receivedAt = email.receivedAt?.timeIntervalSince1970 ?? 0
                    if receivedAt < windowCutoff {
                        guard olderLeft > 0 else {
                            skipped.append((
                                Set((email.mailboxIds ?? [:]).filter(\.value).keys),
                                email.keywords?[EmailKeyword.flagged] == true,
                                receivedAt
                            ))
                            continue
                        }
                        olderLeft -= 1
                    }
                    wantedIds.insert(email.id)
                }
            }
            let fetchIds = Array(wantedIds)
            let shouldReportProgress = fetchIds.count >= 10
            let effectiveChunkSize = shouldReportProgress ? min(maxObjectsInGet, 50) : maxObjectsInGet
            if shouldReportProgress {
                emittedDeterminateProgress = true
                await onProgress?(
                    SyncProgress(
                        completed: 0,
                        total: fetchIds.count,
                        hasMore: changes.hasMoreChanges
                    )
                )
            }

            var recordsToUpsert: [EmailRecord] = []
            var createdOld: [EmailRecord] = []
            var outOfWindow: [EmailRecord] = []
            var fetchedInPage = 0
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: effectiveChunkSize) where !chunk.isEmpty {
                let emails: [Email] = if let fetchedAhead {
                    chunk.compactMap { fetchedAhead[$0] }
                } else {
                    try await client.getEmails(
                        accountId: accountId,
                        ids: chunk,
                        properties: SyncEmailProperties.metadata
                    ).list
                }
                for email in emails {
                    let record = SyncRecordMapper.emailRecord(
                        from: email,
                        accountId: accountId,
                        bodyFetched: false,
                        validator: dkimValidator
                    )
                    if cachedUpdatedSet.contains(record.id) {
                        // Already cached in local SQLite (even if older than 90 days) -> always apply update!
                        recordsToUpsert.append(record)
                    } else if !createdSet.contains(record.id) {
                        // Chosen above, unless it changed again in between.
                        if policy.includes(record) { recordsToUpsert.append(record) }
                    } else if !policy.includes(record) {
                        outOfWindow.append(record)
                    } else if record.receivedAt < windowCutoff {
                        createdOld.append(record)
                    } else {
                        recordsToUpsert.append(record)
                    }
                }
                fetchedInPage = min(fetchIds.count, fetchedInPage + chunk.count)
                if shouldReportProgress {
                    await onProgress?(
                        SyncProgress(
                            completed: fetchedInPage,
                            total: fetchIds.count,
                            hasMore: changes.hasMoreChanges
                        )
                    )
                }
            }

            createdOld.sort { $0.receivedAt > $1.receivedAt }
            recordsToUpsert += createdOld.prefix(olderLeft)
            outOfWindow += createdOld.dropFirst(olderLeft)
            skipped += createdOld.dropFirst(olderLeft).map {
                ($0.parsedMailboxIds, $0.parsedKeywords[EmailKeyword.flagged] == true, $0.receivedAt)
            }
            olderLeft = max(0, olderLeft - createdOld.count)

            let previousState = sinceState
            let applyNow = configuration.now()
            let extraThreads = pendingExtraThreads
            pendingExtraThreads = []
            let immutableRecordsToUpsert = recordsToUpsert
            let immutableOutOfWindow = outOfWindow
            let immutableSkipped = skipped
            let upsertIds = Set(recordsToUpsert.map(\.id))
            let ignoredUpdatedIds = uncachedUpdatedIds.filter { !upsertIds.contains($0) }
            let isFinalPage = !changes.hasMoreChanges || changes.newState == sinceState

            // Apply server changes, advance sync_states, prune caught-up acks, rebase pending mutations,
            // and recompute thread summaries ALL inside the SAME SQLite write transaction!
            // `nil` if the page has to be asked for again, else how many out-of-window emails turned out cached.
            let appliedCached = try await database.writer.write { db -> Int? in
                // A fetch may have cached an ignored email meanwhile, with data from before this change.
                guard try Self.filterCachedEmailIds(accountId: accountId, ids: ignoredUpdatedIds, in: db).isEmpty else {
                    return nil
                }
                // Likewise a mailbox's history may have been loaded further, taking in an email left out here.
                if !ignoredUpdatedIds.isEmpty || !immutableOutOfWindow.isEmpty {
                    guard try MailboxHistory.recorded(accountId: accountId, in: db) == policy.histories else { return nil }
                }
                for email in immutableSkipped {
                    try MailboxHistory.rewind(accountId: accountId, mailboxIds: email.mailboxIds, to: email.receivedAt, in: db)
                    if email.isPinned {
                        try MailboxHistory.rewind(
                            accountId: accountId, mailboxIds: [StorageConstants.SmartView.pinned], to: email.receivedAt, in: db
                        )
                    }
                }
                var affectedThreads = extraThreads
                var newToThread = Set<String>()

                // A `created` email outside the window can already be cached (opened from search, say).
                let cachedOld = try Set(Self.filterCachedEmailIds(accountId: accountId, ids: immutableOutOfWindow.map(\.id), in: db))
                let cachedOldRecords = immutableOutOfWindow.filter { cachedOld.contains($0.id) }

                for record in immutableRecordsToUpsert + cachedOldRecords {
                    // Capture previous threadId if email moved threads (rare) + new threadId.
                    if let threadId = try String.fetchOne(
                        db,
                        sql: "SELECT threadId FROM emails WHERE accountId = ? AND id = ?",
                        arguments: [accountId, record.id]
                    ) {
                        affectedThreads.insert(threadId)
                    } else {
                        newToThread.insert(record.threadId)
                    }
                    try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                    affectedThreads.insert(record.threadId)
                }

                // An old email moved or pinned elsewhere arrives alone, and `Thread/changes` doesn't say so.
                try Self.queueNewThreads(newToThread, as: .changed, accountId: accountId, in: db)

                if !changes.destroyed.isEmpty {
                    let destroyedThreads = try EmailRecord.deleteEmails(
                        accountId: accountId,
                        ids: changes.destroyed,
                        in: db
                    )
                    affectedThreads.formUnion(destroyedThreads)
                }

                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .email,
                    stateToken: changes.newState,
                    oldestEagerSyncDate: windowCutoff,
                    now: applyNow,
                    in: db
                )

                try MailboxCounts.serverHas(immutableRecordsToUpsert + cachedOldRecords, in: db)
                try MailboxCounts.serverDestroyed(accountId: accountId, emailIds: changes.destroyed, in: db)

                let unsure = try MutationOutbox.pruneCaughtUpAckedMutations(
                    accountId: accountId,
                    dataType: .email,
                    previousSyncState: previousState,
                    currentSyncState: changes.newState,
                    deltaRequestStartedAt: syncStartedAt,
                    isFinalPage: isFinalPage,
                    in: db
                )
                try StaleEmails.queue(
                    accountId: accountId, ids: unsure.subtracting(changes.created + changes.updated), in: db
                )

                let rebasedThreads = try MutationOutbox.rebasePendingMutations(
                    onto: .emails((immutableRecordsToUpsert + cachedOldRecords).map(\.id)), accountId: accountId, in: db
                )
                affectedThreads.formUnion(rebasedThreads)

                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
                return cachedOldRecords.count
            }
            guard let appliedCached else {
                // Ask for the same page again, now applying the update to that row.
                pendingExtraThreads = extraThreads
                continue
            }

            olderBudget = olderLeft
            totalCreatedOrUpdated += recordsToUpsert.count + appliedCached
            totalOutOfWindowIgnored += ignoredUpdatedIds.count + outOfWindow.count - appliedCached
            totalDestroyed += changes.destroyed.count

            if isFinalPage {
                break
            }
            sinceState = changes.newState
        }

        if emittedDeterminateProgress {
            await onProgress?(nil)
        }

        return (totalCreatedOrUpdated, totalDestroyed, totalOutOfWindowIgnored, false)
    }

    /// Reconciles the rolling 90-day local window on `cannotCalculateChanges` WITHOUT discarding
    /// `local_drafts` or `pending_mutations`. Dynamically recomputes the rolling cutoff and
    /// captures pre-query Email & Thread state tokens BEFORE querying so concurrent arrivals are never missed.
    private func reconcileEmailWindow(
        syncStartedAt: Double,
        maxObjectsInGet: Int
    ) async throws -> Int {
        let now = configuration.now()
        let cutoffDate = now.addingTimeInterval(-configuration.rollingWindowSeconds)
        let dynamicWindowCutoff = cutoffDate.timeIntervalSince1970

        // Capture Email & Thread states BEFORE paginated Email/query!
        let preQueryEmailState = try await client.getEmails(
            accountId: accountId,
            ids: [],
            properties: [EmailProperty.id]
        ).state
        let preQueryThreadState = try await client.getThreads(
            accountId: accountId,
            ids: []
        ).state

        var serverIds = try await queryEmailIds(filter: .condition(EmailFilterCondition(after: cutoffDate)))
        let windowIds = Set(serverIds)
        let older = try await queryOlderEmailIds(policy: try await eagerSyncPolicy(cutoff: dynamicWindowCutoff))
        serverIds += older.ids.filter { !windowIds.contains($0) }

        let chunkSize = max(1, min(maxObjectsInGet, 100))

        var fetchedRecords: [EmailRecord] = []
        var latestState: String? = preQueryEmailState.isEmpty ? nil : preQueryEmailState

        for chunk in JMAPRequestChunker.chunkIDs(serverIds, maxObjectsInGet: chunkSize) where !chunk.isEmpty {
            let getResp = try await client.getEmails(
                accountId: accountId,
                ids: chunk,
                properties: SyncEmailProperties.metadata
            )
            if latestState == nil, !getResp.state.isEmpty {
                latestState = getResp.state
            }
            fetchedRecords.append(contentsOf: getResp.list.map {
                SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false, validator: dkimValidator)
            })
        }

        let applyNow = configuration.now()
        let immutableFetchedRecords = fetchedRecords
        let finalLatestState = latestState

        try await database.writer.write { db in
            var affectedThreads = Set<String>()

            // Upsert the current server emails.
            for record in immutableFetchedRecords {
                try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                affectedThreads.insert(record.threadId)
            }

            try MailboxCounts.serverHas(immutableFetchedRecords, in: db)

            // Other stored mail may have changed or gone, and `/changes` will never say. Not being listed
            // above doesn't show which (it may have arrived since), so `refreshStaleEmails` asks about each.
            // Queued in the same write as the new state, so it is still owed after a restart.
            try StaleEmails.queueAll(
                accountId: accountId,
                except: immutableFetchedRecords.map(\.id),
                recentSince: dynamicWindowCutoff,
                in: db
            )

            if let finalLatestState, !finalLatestState.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .email,
                    stateToken: finalLatestState,
                    oldestEagerSyncDate: dynamicWindowCutoff,
                    now: applyNow,
                    in: db
                )
            }
            try Self.forgetCompleteThreads(accountId: accountId, in: db)
            // Changes to loaded history may have been missed too, so it is paged through again.
            try MailboxHistory.forgetAll(accountId: accountId, in: db)
            try Self.recordHistory(older, accountId: accountId, in: db)
            if !preQueryThreadState.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .thread,
                    stateToken: preQueryThreadState,
                    oldestEagerSyncDate: nil,
                    now: applyNow,
                    in: db
                )
            }

            // Note: `local_drafts` and `pending_mutations` are strictly preserved!
            try MutationOutbox.pruneCaughtUpAckedMutations(
                accountId: accountId,
                dataType: .email,
                previousSyncState: nil,
                currentSyncState: finalLatestState,
                deltaRequestStartedAt: syncStartedAt,
                isFullReconcile: true,
                isFinalPage: true,
                in: db
            )
            let rebasedThreads = try MutationOutbox.rebasePendingMutations(
                onto: .everything, accountId: accountId, in: db
            )
            affectedThreads.formUnion(rebasedThreads)

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
        }

        return fetchedRecords.count
    }

    private func syncSubmissionChanges(
        syncStartedAt: Double,
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<EmailSubmission>?
    ) async throws -> (updated: Int, scheduledFinalized: Int, recalculated: Bool) {
        guard var sinceState = try await readStateToken(for: .emailSubmission), !sinceState.isEmpty else {
            let all = try await fetchAllSubmissions()
            let finalized = try await applySubmissions(
                all.list,
                destroyedIds: [],
                previousState: nil,
                newState: all.state,
                syncStartedAt: syncStartedAt,
                isFullReconcile: true,
                isFinalPage: true
            )
            let reconciled = try await reconcilePendingSubmissions(
                onlyOverdue: false,
                syncStartedAt: syncStartedAt,
                maxObjectsInGet: maxObjectsInGet
            )
            return (all.list.count, finalized + reconciled, true)
        }

        var totalUpdated = 0
        var totalFinalized = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil

        while true {
            let page = next
            next = nil
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getEmailSubmissionChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let all = try await fetchAllSubmissions()
                let finalized = try await applySubmissions(
                    all.list,
                    destroyedIds: [],
                    previousState: nil,
                    newState: all.state,
                    syncStartedAt: syncStartedAt,
                    isFullReconcile: true,
                    isFinalPage: true
                )
                let reconciled = try await reconcilePendingSubmissions(
                    onlyOverdue: false,
                    syncStartedAt: syncStartedAt,
                    maxObjectsInGet: maxObjectsInGet
                )
                return (all.list.count, totalFinalized + finalized + reconciled, true)
            }

            let fetchIds = page?.fetched == nil ? Array(Set(changes.created + changes.updated)) : []
            var fetched: [EmailSubmission] = page?.fetched?.list ?? []
            var goneIds: [String] = page?.fetched?.notFound ?? []
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let resp = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
                fetched.append(contentsOf: resp.list)
                goneIds.append(contentsOf: resp.notFound)
            }

            let isFinalPage = !changes.hasMoreChanges || changes.newState == sinceState
            let finalized = try await applySubmissions(
                fetched,
                destroyedIds: changes.destroyed + goneIds,
                previousState: sinceState,
                newState: changes.newState,
                syncStartedAt: syncStartedAt,
                isFullReconcile: false,
                isFinalPage: isFinalPage
            )
            totalUpdated += fetched.count
            totalFinalized += finalized

            if isFinalPage {
                break
            }
            sinceState = changes.newState
        }

        totalFinalized += try await reconcilePendingSubmissions(
            onlyOverdue: true,
            syncStartedAt: syncStartedAt,
            maxObjectsInGet: maxObjectsInGet
        )
        return (totalUpdated, totalFinalized, false)
    }

    /// Re-checks locally `pending` submissions with the server, deleting those it no longer has.
    ///
    /// Servers may destroy a submission once it is sent. If it was created and destroyed between two syncs,
    /// `EmailSubmission/changes` can omit it entirely, which would leave the row written by `send` pending forever.
    /// `onlyOverdue` limits the check to rows whose send time has passed, so most syncs make no extra request.
    /// Returns the number of submissions found to be finalized.
    private func reconcilePendingSubmissions(
        onlyOverdue: Bool,
        syncStartedAt: Double,
        maxObjectsInGet: Int
    ) async throws -> Int {
        let cutoff = onlyOverdue ? configuration.now().timeIntervalSince1970 : Double.greatestFiniteMagnitude
        let ids = try await database.reader.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM email_submissions
                    WHERE accountId = ? AND undoStatus = ? AND COALESCE(sendAt, updatedAt) <= ?
                """,
                arguments: [accountId, SubmissionUndoStatus.pending.rawValue, cutoff]
            )
        }
        guard !ids.isEmpty else { return 0 }

        var changed: [EmailSubmission] = []
        var goneIds: [String] = []
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: maxObjectsInGet) {
            let resp = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
            changed.append(contentsOf: resp.list.filter { $0.undoStatus != .pending })
            goneIds.append(contentsOf: resp.notFound)
        }
        guard !changed.isEmpty || !goneIds.isEmpty else { return 0 }

        return try await applySubmissions(
            changed,
            destroyedIds: goneIds,
            previousState: nil,
            newState: nil,
            syncStartedAt: syncStartedAt,
            isFullReconcile: false,
            isFinalPage: false
        )
    }

    /// Applies fetched `EmailSubmission` updates and detects scheduled submissions that transitioned
    /// to `undoStatus == .final`, enqueueing a patch moving the email out of `scheduled`, adding `sent`,
    /// and clearing `$draft`.
    private func applySubmissions(
        _ submissions: [EmailSubmission],
        destroyedIds: [String],
        previousState: String?,
        newState: String?,
        syncStartedAt: Double,
        isFullReconcile: Bool,
        isFinalPage: Bool
    ) async throws -> Int {
        // The state token and the moves it calls for are separate writes; cancelling between them
        // would lose the moves.
        try await MutationOutbox.runUninterruptible {
            try await self.storeSubmissions(
                submissions,
                destroyedIds: destroyedIds,
                previousState: previousState,
                newState: newState,
                syncStartedAt: syncStartedAt,
                isFullReconcile: isFullReconcile,
                isFinalPage: isFinalPage
            )
        }
    }

    private func storeSubmissions(
        _ submissions: [EmailSubmission],
        destroyedIds: [String],
        previousState: String?,
        newState: String?,
        syncStartedAt: Double,
        isFullReconcile: Bool,
        isFinalPage: Bool
    ) async throws -> Int {
        let now = configuration.now()

        let emailsNeedingFinalizedMove: [(emailId: String, scheduledId: String?, draftsId: String?, sentId: String)] =
            try await database.writer.write { db in
                let scheduledId = try MutationOutbox.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.scheduled, in: db)
                let draftsId = try MutationOutbox.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.drafts, in: db)
                let sentId = try MutationOutbox.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.sent, in: db)

                var toFinalize: [(String, String?, String?, String)] = []

                for sub in submissions {
                    let existing = try EmailSubmissionRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM email_submissions WHERE accountId = ? AND id = ?",
                        arguments: [accountId, sub.id]
                    )

                    let newRecord = SyncRecordMapper.submissionRecord(from: sub, accountId: accountId, now: now)
                    try newRecord.save(db)

                    // Check if a scheduled submission transitioned to `undoStatus == "final"`.
                    if sub.undoStatus == .final, let emailId = sub.emailId, !emailId.isEmpty, let sentId {
                        let wasPending = existing?.parsedUndoStatus == .pending
                        let email = try EmailFlags.fetch(accountId: accountId, ids: [emailId], in: db).first
                        let inScheduled = scheduledId.map { email?.mailboxIds.contains($0) == true } ?? false
                        let inDrafts = draftsId.map { email?.mailboxIds.contains($0) == true } ?? false
                        let isDraftKeyword = email?.keywords[EmailKeyword.draft] == true
                        let notYetSent = email?.mailboxIds.contains(sentId) != true

                        if wasPending || inScheduled || (inDrafts && isDraftKeyword && notYetSent) {
                            // Only enqueue if email still needs moving out of scheduled/drafts into sent or clearing $draft.
                            // Merely not being in Sent isn't enough: the user may have trashed or archived it since.
                            if inScheduled || inDrafts || isDraftKeyword {
                                toFinalize.append((emailId, inScheduled ? scheduledId : nil, inDrafts ? draftsId : nil, sentId))
                            }
                        }
                    }
                }

                // While those destroyed are still stored.
                try MutationOutbox.noteSubmissionsOfUnresolvedSends(accountId: accountId, now: now, in: db)
                for destroyedId in destroyedIds {
                    try db.execute(
                        sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?",
                        arguments: [accountId, destroyedId]
                    )
                }

                if let newState, !newState.isEmpty {
                    try Self.saveSyncState(
                        accountId: accountId,
                        dataType: .emailSubmission,
                        stateToken: newState,
                        oldestEagerSyncDate: nil,
                        now: now,
                        in: db
                    )
                }

                try MutationOutbox.pruneCaughtUpAckedMutations(
                    accountId: accountId,
                    dataType: .emailSubmission,
                    previousSyncState: previousState,
                    currentSyncState: newState,
                    deltaRequestStartedAt: syncStartedAt,
                    isFullReconcile: isFullReconcile,
                    isFinalPage: isFinalPage,
                    now: now,
                    in: db
                )

                return toFinalize
            }

        var finalizedCount = 0
        for item in emailsNeedingFinalizedMove {
            var patch = PatchObject()
            if let scheduledId = item.scheduledId {
                patch.setMailbox(scheduledId, included: false)
            }
            if let draftsId = item.draftsId {
                patch.setMailbox(draftsId, included: false)
            }
            patch.setMailbox(item.sentId, included: true)
            patch.setKeyword(EmailKeyword.draft, present: false)

            _ = try await outbox.enqueueEmailPatch(emailIds: [item.emailId], patch: patch)
            finalizedCount += 1
        }

        return finalizedCount
    }

    private func syncIdentityChanges(
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<Identity>?
    ) async throws -> (updated: Int, recalculated: Bool) {
        guard var sinceState = try await readStateToken(for: .identity), !sinceState.isEmpty else {
            let all = try await client.getIdentities(accountId: accountId)
            try await saveAllIdentities(all.list, state: all.state)
            return (all.list.count, true)
        }

        var totalUpdated = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil
        while true {
            let page = next
            next = nil
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getIdentityChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let all = try await client.getIdentities(accountId: accountId)
                try await saveAllIdentities(all.list, state: all.state)
                return (all.list.count, true)
            }

            let fetchIds = page?.fetched == nil ? Array(Set(changes.created + changes.updated)) : []
            var fetched: [Identity] = page?.fetched?.list ?? []
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let resp = try await client.getIdentities(accountId: accountId, ids: chunk)
                fetched.append(contentsOf: resp.list)
            }

            let now = configuration.now()
            let immutableFetched = fetched
            try await database.writer.write { db in
                for identity in immutableFetched {
                    let rec = SyncRecordMapper.identityRecord(from: identity, accountId: accountId)
                    try rec.save(db)
                }
                for destroyedId in changes.destroyed {
                    try db.execute(
                        sql: "DELETE FROM identities WHERE accountId = ? AND id = ?",
                        arguments: [accountId, destroyedId]
                    )
                }
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .identity,
                    stateToken: changes.newState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }

            totalUpdated += fetched.count
            if !changes.hasMoreChanges || changes.newState == sinceState {
                break
            }
            sinceState = changes.newState
        }

        return (totalUpdated, false)
    }

    private func saveAllIdentities(_ identities: [Identity], state: String) async throws {
        try await Self.saveAllIdentities(
            identities, state: state, accountId: accountId, database: database, now: configuration.now()
        )
    }

    static func saveAllIdentities(
        _ identities: [Identity], state: String, accountId: String, database: AppGroupDatabase, now: Date
    ) async throws {
        let serverIds = Set(identities.map(\.id))
        try await database.writer.write { db in
            for identity in identities {
                try SyncRecordMapper.identityRecord(from: identity, accountId: accountId).save(db)
            }
            let existingIds = try String.fetchAll(
                db,
                sql: "SELECT id FROM identities WHERE accountId = ?",
                arguments: [accountId]
            )
            for id in existingIds where !serverIds.contains(id) {
                try db.execute(
                    sql: "DELETE FROM identities WHERE accountId = ? AND id = ?",
                    arguments: [accountId, id]
                )
            }
            if !state.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .identity,
                    stateToken: state,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }
        }
    }

    private func syncContactCardChanges(
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<ContactCard>?
    ) async throws -> (updated: Int, supported: Bool, recalculated: Bool) {
        let supported = try await client.supportsContacts(accountId: accountId)
        guard supported else {
            return (0, false, false)
        }

        guard var sinceState = try await readStateToken(for: .contactCard), !sinceState.isEmpty else {
            let res = try await client.getContactCards(accountId: accountId)
            switch res {
            case .unsupported:
                return (0, false, false)
            case .available(let getResp):
                let count = try await saveAllContacts(getResp.list, state: getResp.state)
                return (count, true, true)
            }
        }

        var totalUpdated = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil
        while true {
            let page = next
            next = nil
            let changesResult: ContactCardResult<ChangesResponse>
            do {
                changesResult = if let page {
                    .available(page.changes)
                } else {
                    try await client.getContactCardChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let res = try await client.getContactCards(accountId: accountId)
                switch res {
                case .unsupported:
                    return (0, false, false)
                case .available(let getResp):
                    let count = try await saveAllContacts(getResp.list, state: getResp.state)
                    return (count, true, true)
                }
            }

            guard case .available(let changes) = changesResult else {
                return (totalUpdated, false, false)
            }

            let fetchIds = page?.fetched == nil ? Array(Set(changes.created + changes.updated)) : []
            var fetched: [ContactCard] = page?.fetched?.list ?? []
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let getRes = try await client.getContactCards(accountId: accountId, ids: chunk)
                if case .available(let resp) = getRes {
                    fetched.append(contentsOf: resp.list)
                }
            }

            let now = configuration.now()
            let immutableFetched = fetched
            try await database.writer.write { db in
                for card in immutableFetched {
                    // Remove any old secondary address rows for this card before saving updated addresses.
                    try db.execute(
                        sql: "DELETE FROM contacts_cache WHERE accountId = ? AND (id = ? OR id LIKE ?)",
                        arguments: [accountId, card.id, "\(card.id)#%"]
                    )
                    let records = SyncRecordMapper.contactRecords(from: card, accountId: accountId, now: now)
                    for rec in records {
                        try rec.save(db)
                    }
                }
                for destroyedId in changes.destroyed {
                    try db.execute(
                        sql: "DELETE FROM contacts_cache WHERE accountId = ? AND (id = ? OR id LIKE ?)",
                        arguments: [accountId, destroyedId, "\(destroyedId)#%"]
                    )
                }
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .contactCard,
                    stateToken: changes.newState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }

            totalUpdated += fetched.count
            if !changes.hasMoreChanges || changes.newState == sinceState {
                break
            }
            sinceState = changes.newState
        }

        return (totalUpdated, true, false)
    }

    private func saveAllContacts(_ cards: [ContactCard], state: String) async throws -> Int {
        let now = configuration.now()
        return try await database.writer.write { db in
            try db.execute(
                sql: "DELETE FROM contacts_cache WHERE accountId = ?",
                arguments: [accountId]
            )
            var count = 0
            for card in cards {
                for rec in SyncRecordMapper.contactRecords(from: card, accountId: accountId, now: now) {
                    try rec.save(db)
                    count += 1
                }
            }
            if !state.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .contactCard,
                    stateToken: state,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }
            return count
        }
    }

    // MARK: - On-Demand Older Mail Pagination

    /// Fetches the next `limit` emails of `mailboxId` back from where `MailboxHistory` says it is complete.
    public func loadOlderMail(
        inMailbox mailboxId: String,
        limit: Int = 50
    ) async throws -> PaginationResult {
        // The server can list emails it no longer has. Such a page is stepped over, but not many in a row.
        for _ in 0..<5 {
            let result = try await loadOlderPage(inMailbox: mailboxId, limit: limit)
            if result.fetchedCount > 0 || !result.hasMore { return result }
        }
        throw SyncEngineError.invalidOperation("The server listed mail it couldn't return. Try again.")
    }

    private func loadOlderPage(inMailbox mailboxId: String, limit: Int) async throws -> PaginationResult {
        let clampedLimit = max(1, limit)
        let session = try? await client.discoverSession()
        let maxObjectsInGet = max(1, session?.maxObjectsInGet ?? 100)
        var result = PaginationResult(fetchedCount: 0, hasMore: false, oldestReceivedAt: nil)

        try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
            let (reach, lastId) = try await database.reader.read { [accountId] db in
                (
                    try MailboxHistory.reach(accountId: accountId, mailboxId: mailboxId, in: db),
                    try MailboxHistory.lastEmailId(accountId: accountId, mailboxId: mailboxId, in: db)
                )
            }
            guard reach != .everything else { return true }
            let backTo: Double? = if case .since(let date) = reach { date } else { nil }

            let response = try await queryMailboxPage(mailboxId, backTo: backTo, after: lastId, limit: clampedLimit + 1)
            let hasMore = response.ids.count > clampedLimit || !response.reachesEnd
            let pageIds = Array(response.ids.prefix(clampedLimit))

            var fetchedEmails: [Email] = []
            for chunk in JMAPRequestChunker.chunkIDs(pageIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let response = try await client.getEmails(
                    accountId: accountId,
                    ids: chunk,
                    properties: SyncEmailProperties.metadata
                )
                fetchedEmails.append(contentsOf: response.list)
            }
            let records = fetchedEmails.map {
                SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false, validator: dkimValidator)
            }
            let oldest = records.map(\.receivedAt).min()
            let fetchedIds = Set(records.map(\.id))
            // With none returned, continue after the last one listed.
            let newLastId = pageIds.last(where: fetchedIds.contains) ?? pageIds.last

            let written = try await database.writer.write { [accountId, projector] db in
                // No sync may have run since before the query: one could have passed over an email that
                // moved here after it, as older than the history then reached.
                guard try isCurrent(db, nil) else { return false }
                var affectedThreads = Set<String>()
                for record in records {
                    try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                    affectedThreads.insert(record.threadId)
                }
                try Self.queueNewThreads(affectedThreads, as: .sweep, accountId: accountId, in: db)
                // Never later than where this page began: with many emails within a second of it, the last
                // one would otherwise not be recorded, and the same page asked for again.
                let reached: MailboxHistory.Reach? = hasMore
                    ? oldest.map { .since(min($0, backTo ?? $0)) } ?? backTo.map { .since($0) }
                    : .everything
                if let reached {
                    try MailboxHistory.extend(
                        accountId: accountId, mailboxId: mailboxId, to: reached, lastEmailId: newLastId, in: db
                    )
                }
                affectedThreads.formUnion(
                    try MutationOutbox.rebasePendingMutations(onto: .emails(records.map(\.id)), accountId: accountId, in: db)
                )
                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
                return true
            }
            if written {
                result = PaginationResult(
                    fetchedCount: records.count,
                    hasMore: hasMore,
                    oldestReceivedAt: oldest.map { Date(timeIntervalSince1970: $0) }
                )
            }
            return written
        }

        return result
    }

    /// The IDs that follow `lastId`, newest first, among the mailbox's emails received up to `backTo`.
    private func queryMailboxPage(_ mailboxId: String, backTo: Double?, after lastId: String?, limit: Int) async throws -> QueryResponse {
        // `before` excludes its own second, which may hold emails that weren't on the last page.
        let filter = EmailFilter.condition(
            EmailFilterCondition(inMailbox: mailboxId, before: backTo.map { Date(timeIntervalSince1970: $0 + 1) })
        )
        let sort = [Comparator(property: "receivedAt", isAscending: false)]
        // Continuing from an email, not a position, copes with mail arriving or going between pages.
        if let lastId {
            do {
                return try await client.queryEmails(
                    accountId: accountId, filter: filter, sort: sort, anchor: lastId, anchorOffset: 1, limit: limit,
                    calculateTotal: true
                )
            } catch JMAPError.methodError(let error) where error.type == .anchorNotFound {
                // It has left the mailbox. Start again at the top of its second.
            }
        }
        return try await client.queryEmails(
            accountId: accountId, filter: filter, sort: sort, position: 0, limit: limit, calculateTotal: true
        )
    }

    // MARK: - Query & DB Helpers

    private func eagerSyncPolicy(cutoff: Double) async throws -> EagerSyncPolicy {
        try await database.reader.read { db in
            try EagerSyncPolicy(accountId: accountId, cutoff: cutoff, in: db)
        }
    }

    private struct OlderEmails: Sendable {
        var ids: [String] = []
        /// What was asked for of whole mailboxes, and whether that was all there is.
        var mailboxes: [(mailboxId: String, ids: [String], isAll: Bool)] = []
        /// Whether no older pinned mail was left out.
        var isAllPinned = false
    }

    private static func recordHistory(_ older: OlderEmails, accountId: String, in db: Database) throws {
        if older.isAllPinned {
            try MailboxHistory.extend(
                accountId: accountId, mailboxId: StorageConstants.SmartView.pinned, to: .everything, lastEmailId: nil, in: db
            )
        }
        for mailbox in older.mailboxes {
            var reached: MailboxHistory.Reach? = .everything
            if !mailbox.isAll {
                reached = try Double.fetchOne(
                    db,
                    sql: """
                        SELECT MIN(receivedAt) FROM emails
                        WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
                    """,
                    arguments: [accountId, String(decoding: JSONEncoder().encode(mailbox.ids), as: UTF8.self)]
                ).map(MailboxHistory.Reach.since)
            }
            if let reached {
                try MailboxHistory.extend(
                    accountId: accountId, mailboxId: mailbox.mailboxId, to: reached, lastEmailId: nil, in: db
                )
            }
        }
    }

    /// The server's emails from outside the window that `policy` wants, plus all drafts and scheduled mail.
    /// Older Inbox and pinned mail is capped, as there can be any amount.
    private func queryOlderEmailIds(policy: EagerSyncPolicy) async throws -> OlderEmails {
        let cutoffDate = Date(timeIntervalSince1970: policy.cutoff)
        let cap = configuration.maxOlderEagerEmails
        var queries: [(EmailFilterCondition, Int)] = policy.draftMailboxIds.map { (EmailFilterCondition(inMailbox: $0), .max) }
        queries += policy.inboxIds.map { (EmailFilterCondition(inMailbox: $0, before: cutoffDate), cap) }
        let pinned = EmailFilterCondition(
            inMailboxOtherThan: policy.trashAndJunkIds.isEmpty ? nil : policy.trashAndJunkIds,
            before: cutoffDate,
            hasKeyword: EmailKeyword.flagged
        )
        queries.append((pinned, cap))

        var older = OlderEmails()
        var seen = Set<String>()
        for (condition, maxCount) in queries {
            let ids = try await queryEmailIds(filter: .condition(condition), maxCount: maxCount)
            older.ids += ids.filter { seen.insert($0).inserted }
            if condition.hasKeyword == EmailKeyword.flagged {
                older.isAllPinned = ids.count < maxCount
            }
            if let mailboxId = condition.inMailbox {
                older.mailboxes.append((mailboxId, ids, ids.count < maxCount))
            }
        }
        return older
    }

    /// All emails that match `filter`, or the newest `maxCount`. `first` is the start of the list, if known.
    private func queryEmailIds(
        filter: EmailFilter,
        maxCount: Int = .max,
        startingWith first: QueryResponse? = nil
    ) async throws -> [String] {
        try await QueryListing.complete(startingWith: first, maxCount: maxCount) { anchor in
            try await client.queryEmails(
                accountId: accountId,
                filter: filter,
                sort: [Comparator(property: "receivedAt", isAscending: false)],
                position: anchor == nil ? 0 : nil,
                anchor: anchor,
                anchorOffset: anchor == nil ? nil : 1,
                // A capped query asks for all it may take at once, to save round trips.
                limit: maxCount == .max ? configuration.bootstrapQueryPageSize : maxCount,
                calculateTotal: true
            )
        }.ids
    }

    private func fetchAllSubmissions() async throws -> GetResponse<EmailSubmission> {
        do {
            return try await client.getEmailSubmissions(accountId: accountId, ids: nil)
        } catch JMAPError.methodError {
            // Some servers reject ids: null on EmailSubmission/get; fall back to query + get. The state is read
            // first, so that `/changes` reports whatever happens meanwhile.
            let state = try await client.getEmailSubmissions(accountId: accountId, ids: []).state
            let ids = try await client.listSubmissionIds(accountId: accountId)
            let list = ids.isEmpty ? [] : try await client.getEmailSubmissions(accountId: accountId, ids: ids).list
            return GetResponse(accountId: accountId, state: state, list: list)
        }
    }

    private func readSyncStateRecord(for dataType: SyncDataType) async throws -> SyncStateRecord? {
        try await database.reader.read { db in
            try SyncStateRecord.fetchOne(
                db,
                sql: "SELECT * FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, dataType.rawValue]
            )
        }
    }

    private func readStateToken(for dataType: SyncDataType) async throws -> String? {
        try await readSyncStateRecord(for: dataType)?.stateToken
    }

    private static func saveSyncState(
        accountId: String,
        dataType: SyncDataType,
        stateToken: String,
        oldestEagerSyncDate: Double?,
        now: Date,
        in db: Database
    ) throws {
        let existingOldest: Double?
        if oldestEagerSyncDate == nil {
            existingOldest = try Double.fetchOne(
                db,
                sql: "SELECT oldestEagerSyncDate FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, dataType.rawValue]
            )
        } else {
            existingOldest = oldestEagerSyncDate
        }

        let record = SyncStateRecord(
            accountId: accountId,
            dataType: dataType.rawValue,
            stateToken: stateToken,
            oldestEagerSyncDate: existingOldest,
            updatedAt: now.timeIntervalSince1970
        )
        try record.save(db)
    }

    static func filterCachedEmailIds(
        accountId: String,
        ids: [String],
        in db: Database
    ) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        // Query in chunks to stay well under SQLite's bind parameter limit.
        var cached = Set<String>()
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: 400) where !chunk.isEmpty {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            var args: [any DatabaseValueConvertible] = [accountId]
            args.append(contentsOf: chunk)
            let found = try String.fetchAll(
                db,
                sql: "SELECT id FROM emails WHERE accountId = ? AND id IN (\(placeholders))",
                arguments: StatementArguments(args)
            )
            cached.formUnion(found)
        }
        return ids.filter { cached.contains($0) }
    }

    private func isCannotCalculateChanges(_ error: JMAPError) -> Bool {
        if case .methodError(let methodError) = error {
            return methodError.type == .cannotCalculateChanges
        }
        return false
    }
}
