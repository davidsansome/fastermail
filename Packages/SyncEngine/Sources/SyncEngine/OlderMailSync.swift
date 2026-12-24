import Foundation
import JMAPClient
import Storage

extension DeltaSyncCoordinator {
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

    func eagerSyncPolicy(cutoff: Double) async throws -> EagerSyncPolicy {
        try await database.reader.read { db in
            try EagerSyncPolicy(accountId: accountId, cutoff: cutoff, in: db)
        }
    }

    struct OlderEmails: Sendable {
        var ids: [String] = []
        /// What was asked for of whole mailboxes, and whether that was all there is.
        var mailboxes: [(mailboxId: String, ids: [String], isAll: Bool)] = []
        /// Whether no older pinned mail was left out.
        var isAllPinned = false
    }

    static func recordHistory(_ older: OlderEmails, accountId: String, in db: Database) throws {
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
                    arguments: [accountId, StorageJSON.encode(mailbox.ids)]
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
    func queryOlderEmailIds(policy: EagerSyncPolicy) async throws -> OlderEmails {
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
    func queryEmailIds(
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
}
