import Foundation
import JMAPClient
import Storage

extension DeltaSyncCoordinator {
    // MARK: - Mailboxes

    /// Rolls back the write of a page that would drop changes to mailboxes not fetched with it.
    private struct MissingMailboxes: Error {
        let ids: Set<String>
    }

    func syncMailboxChanges(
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
    func storeAllMailboxes(_ response: GetResponse<Mailbox>, syncStartedAt: Double) async throws {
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
}
