import Foundation
import GRDB
import Storage

/// Keeps a slow response from overwriting newer mail. While it is on the wire, a delta sync can apply a
/// later change or deletion and move the state token past it, so `/changes` never reports it again.
/// Our own outbox changes need no check: they are rebased onto every row written until a sync catches up.
enum FetchGuard {
    static func stateToken(_ dataType: SyncDataType = .email, accountId: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
            arguments: [accountId, dataType.rawValue]
        )
    }

    /// Whether a response may be written: nothing was synced since `before`, read ahead of the request,
    /// or what was synced is exactly the `state` the response was made at.
    static func isCurrent(
        _ dataType: SyncDataType = .email,
        since before: String?,
        responseState: String?,
        accountId: String,
        in db: Database
    ) throws -> Bool {
        let token = try stateToken(dataType, accountId: accountId, in: db)
        return token == before || (token != nil && token == responseState)
    }

    /// Runs `attempt`, which makes a request and writes its response. Its `isCurrent` is called inside the
    /// write transaction with the response's `state` (the oldest, if there were several). An `attempt` that
    /// had to leave something unwritten returns `false` and is run again. `guarded: false` is for writes
    /// that cannot go stale.
    static func retryingWhileOvertaken(
        _ dataType: SyncDataType = .email,
        guarded: Bool = true,
        accountId: String,
        database: AppGroupDatabase,
        isolation: isolated (any Actor)? = #isolation,
        _ attempt: (_ isCurrent: @escaping @Sendable (Database, String?) throws -> Bool) async throws -> Bool
    ) async throws {
        guard guarded else {
            _ = try await attempt { _, _ in true }
            return
        }
        for _ in 0..<5 {
            let before = try await database.reader.read { try stateToken(dataType, accountId: accountId, in: $0) }
            let done = try await attempt { db, responseState in
                try isCurrent(dataType, since: before, responseState: responseState, accountId: accountId, in: db)
            }
            if done { return }
        }
        throw SyncEngineError.invalidOperation("Mail kept changing while loading. Try again.")
    }

    /// Stores emails that came with their bodies. Cached rows only gain the body, as delta sync keeps the
    /// rest current. Others are inserted only if `isCurrent`; returns `false` if any had to be left out.
    static func storeBodies(
        of records: [EmailRecord],
        accountId: String,
        isCurrent: Bool,
        in db: Database
    ) throws -> Bool {
        var affectedThreads = Set<String>()
        var inserted: [String] = []
        var storedAll = true
        for record in records {
            let isCached = try Bool.fetchOne(
                db,
                sql: "SELECT 1 FROM emails WHERE accountId = ? AND id = ?",
                arguments: [accountId, record.id]
            ) != nil
            if isCached {
                if record.bodyFetched {
                    try BodyCacheQueries.storeBody(of: record, in: db)
                }
            } else if isCurrent {
                try record.upsert(in: db)
                affectedThreads.insert(record.threadId)
                inserted.append(record.id)
            } else {
                storedAll = false
            }
        }
        if !inserted.isEmpty {
            affectedThreads.formUnion(
                try MutationOutbox.rebasePendingMutations(onto: .emails(inserted), accountId: accountId, in: db)
            )
            try ThreadSummaryProjector().recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
        return storedAll
    }
}
