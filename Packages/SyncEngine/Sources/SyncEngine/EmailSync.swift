import Foundation
import JMAPClient
import Storage

extension DeltaSyncCoordinator {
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

    func syncThreadChanges(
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

    func syncEmailChanges(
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
}
