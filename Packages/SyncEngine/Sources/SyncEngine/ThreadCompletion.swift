import Foundation
import JMAPClient
import Storage

extension DeltaSyncCoordinator {
    // MARK: - Thread Completion

    // Only some of a thread's emails may be stored: a reply to an old conversation arrives alone.
    // `thread_completeness` records which threads have them all, and which are still to be completed.

    /// The values of `thread_completeness.pending`, most urgent first after `complete`.
    enum ThreadPending: Int {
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

    static func setPending(_ pending: ThreadPending, threadId: String, accountId: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO thread_completeness (accountId, threadId, pending) VALUES (?, ?, ?)
                ON CONFLICT(accountId, threadId) DO UPDATE SET pending = excluded.pending
            """,
            arguments: [accountId, threadId, pending.rawValue]
        )
    }

    /// Queues the threads of newly stored mail that aren't queued or complete already.
    static func queueNewThreads(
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
    static func forgetCompleteThreads(accountId: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM thread_completeness WHERE accountId = ?", arguments: [accountId])
        try db.execute(
            sql: "DELETE FROM sync_states WHERE accountId = ? AND dataType = ?",
            arguments: [accountId, SyncDataType.threadSweep.rawValue]
        )
    }

    /// Drops queued threads none of whose emails are stored, like old mail a bulk change touched.
    func pruneThreadQueue() async throws {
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
}
