import Foundation
import GRDB
import JMAPClient
import Storage

extension SyncEngine {
    // MARK: - On-Demand Older Mail Pagination & Full Body Fetch

    /// Paginates older emails in `mailboxId` beyond the 90-day eager sync window.
    public func loadOlderMail(inMailbox mailboxId: String, limit: Int = 50) async throws -> PaginationResult {
        guard !isShutDown else { throw CancellationError() }
        let result = try await deltaSync.loadOlderMail(inMailbox: mailboxId, limit: limit)
        // Completes the threads of what was just stored.
        if result.fetchedCount > 0 {
            scheduleOlderMailFetch()
        }
        return result
    }

    /// Fetches the full body (`textBody`, `htmlBody`, `attachments`, `inlineParts`) for `emailId`
    /// on demand (uncapped), persists it to SQLite (`bodyFetched = true`, `needsFtsIndex = true`),
    /// and returns it. Delegates to `fetchEmailBodies(emailIds:maxBodyValueBytes: nil)` so
    /// concurrent foreground taps share one request, and throws `SyncEngineError.emailNotFound`
    /// if the server reports `notFound`.
    @discardableResult
    public func fetchEmailBody(emailId: String) async throws -> EmailRecord {
        let notFoundIds = try await fetchEmailBodiesInternal(
            emailIds: [emailId],
            maxBodyValueBytes: nil,
            priority: .foreground
        )
        if notFoundIds.contains(emailId) {
            throw SyncEngineError.emailNotFound(emailId)
        }
        guard let record = try await database.reader.read({ db in
            try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db)
        }) else {
            throw SyncEngineError.emailNotFound(emailId)
        }
        return record
    }

    /// Fetches full bodies (`textBody`, `htmlBody`, `attachments`, `inlineParts`) for `emailIds`
    /// in batched chunks of up to 20 (`Email/get`), deduplicating against any in-flight fetches for
    /// the same `emailId`.
    ///
    /// Pass `maxBodyValueBytes: nil` (the default) for foreground loads so large emails are fetched
    /// completely. Background prefetches pass an explicit cap (e.g. `512_000` / `128_000`) — any
    /// email whose returned `bodyValues` report `isTruncated == true` is NOT marked `bodyFetched = true`
    /// so opening it later always fetches the complete uncapped body. Its size is remembered so
    /// prefetches with the same cap skip it.
    public func fetchEmailBodies(
        emailIds: [String],
        maxBodyValueBytes: Int? = nil
    ) async throws {
        _ = try await fetchEmailBodiesInternal(
            emailIds: emailIds,
            maxBodyValueBytes: maxBodyValueBytes,
            priority: maxBodyValueBytes == nil ? .foreground : .viewport
        )
    }

    /// Downloads the bodies of `emailIds`, for showing them, and returns those that are still not
    /// stored, with the reason. That includes a body which the server cut off, as it isn't stored.
    /// An email that is no longer stored at all is left out.
    public func loadBodies(emailIds: [String]) async -> [String: MissingBodyReason] {
        let notFound = (try? await fetchEmailBodiesReportingEach(
            emailIds: emailIds,
            maxBodyValueBytes: nil,
            priority: .foreground
        ))?.notFound ?? []
        // What is stored decides: a request can fail for some of them, or succeed without a whole body.
        let missing = (try? await database.reader.read { [accountId] db in
            try BodyCacheQueries.uncachedIds(accountId: accountId, among: emailIds, in: db)
        }) ?? Set(emailIds)
        return Dictionary(uniqueKeysWithValues: missing.map { ($0, notFound.contains($0) ? .notFound : .failed) })
    }

    /// Throws if any of the requests failed.
    @discardableResult
    func fetchEmailBodiesInternal(
        emailIds: [String],
        maxBodyValueBytes: Int?,
        priority: BodyFetchPriority
    ) async throws -> Set<String> {
        let result = try await fetchEmailBodiesReportingEach(
            emailIds: emailIds, maxBodyValueBytes: maxBodyValueBytes, priority: priority
        )
        if let error = result.error {
            throw error
        }
        return result.notFound
    }

    /// Returns the emails that the server doesn't have, and the first error of any request that failed.
    private func fetchEmailBodiesReportingEach(
        emailIds: [String],
        maxBodyValueBytes: Int?,
        priority: BodyFetchPriority
    ) async throws -> (notFound: Set<String>, error: Error?) {
        guard !isShutDown else { throw CancellationError() }
        let tStart = PerfLogger.now()
        // Deduplicate preserving order and dropping empty IDs.
        var seen = Set<String>()
        var uniqueIds: [String] = []
        uniqueIds.reserveCapacity(emailIds.count)
        for id in emailIds where !id.isEmpty {
            if seen.insert(id).inserted {
                uniqueIds.append(id)
            }
        }
        guard !uniqueIds.isEmpty else { return ([], nil) }
        let immutableIds = uniqueIds

        // Filter out emails already cached with `bodyFetched == 1` in local SQLite.
        let tCacheCheck = PerfLogger.now()
        let (uncachedIds, storedIds) = try await database.reader.read { db -> ([String], Set<String>) in
            let placeholders = Array(repeating: "?", count: immutableIds.count).joined(separator: ",")
            var arguments: [DatabaseValueConvertible] = [accountId]
            arguments.append(contentsOf: immutableIds)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, bodyFetched FROM emails
                    WHERE accountId = ? AND id IN (\(placeholders))
                """,
                arguments: StatementArguments(arguments)
            )
            let alreadyFetched = Set(rows.filter { $0["bodyFetched"] as Bool }.map { $0["id"] as String })
            return (immutableIds.filter { !alreadyFetched.contains($0) }, Set(rows.map { $0["id"] as String }))
        }
        let cacheCheckMs = PerfLogger.elapsedMs(since: tCacheCheck)
        guard !uncachedIds.isEmpty else {
            PerfLogger.log(
                "[ThreadPerf] SyncEngine.fetchEmailBodies requested=\(immutableIds.count) uncached=0 cacheCheckMs=\(PerfLogger.formatMs(cacheCheckMs)) totalMs=\(PerfLogger.formatMs(PerfLogger.elapsedMs(since: tStart)))"
            )
            return ([], nil)
        }

        let maxInGet = await client.currentSession()?.maxObjectsInGet ?? 20
        let chunkSize = min(20, max(1, maxInGet))
        let isUncappedRequest = (maxBodyValueBytes == nil)

        // From here until every request is made, nothing may be awaited: a caller cancelled, or an engine
        // shut down, during the reads above must not pause, cancel, join or start anything.
        guard !isShutDown, !Task.isCancelled else { throw CancellationError() }
        var joined: [UUID] = []
        if priority > .backfill {
            cancelLowerPriorityBodyFetches(than: priority, isUncapped: isUncappedRequest, wanted: uncachedIds)
            higherPriorityBodyFetchCount += 1
        }
        defer {
            if priority > .backfill {
                leaveBodyFetches(joined)
                higherPriorityBodyFetchCount -= 1
                if higherPriorityBodyFetchCount == 0, isBodyBackfillPaused {
                    scheduleBodyBackfill()
                }
            }
        }

        // Separate IDs already being fetched from brand-new IDs to batch into chunks.
        // Note: an uncapped foreground request joins an existing in-flight task only if that
        // task is also uncapped, so foreground opens never get stuck behind a truncated prefetch.
        var tasksToAwait: [Task<Set<String>, Error>] = []
        var idsToFetchNow: [String] = []

        for id in uncachedIds {
            if let token = joinableBodyFetches[id], let existing = bodyFetches[token],
               existing.canServe(isUncapped: isUncappedRequest)
            {
                if !joined.contains(token) {
                    joined.append(token)
                    // Whoever has it cancelled for being less urgent mustn't take it from this caller.
                    bodyFetches[token]?.priority = max(existing.priority, priority)
                    bodyFetches[token]?.urgentCallers += priority > .backfill ? 1 : 0
                    tasksToAwait.append(existing.task)
                }
            } else {
                idsToFetchNow.append(id)
            }
        }

        let joinedCount = uncachedIds.count - idsToFetchNow.count
        // Stored rows (and all prefetches) only need the body, which can't go stale. The rest are inserted
        // whole, so they are fetched whole and guarded against a sync overtaking the request.
        let isBodyOnly = { (id: String) in !isUncappedRequest || storedIds.contains(id) }
        let chunks = [true, false].flatMap { bodyOnly in
            JMAPRequestChunker.chunkIDs(idsToFetchNow.filter { isBodyOnly($0) == bodyOnly }, maxObjectsInGet: chunkSize)
                .filter { !$0.isEmpty }
                .map { (ids: $0, bodyOnly: bodyOnly) }
        }
        let plannedChunks = chunks.count
        PerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchEmailBodies.start requested=\(immutableIds.count) uncached=\(uncachedIds.count) joinedInFlight=\(joinedCount) toFetch=\(idsToFetchNow.count) chunks=\(plannedChunks) capped=\(!isUncappedRequest) cacheCheckMs=\(PerfLogger.formatMs(cacheCheckMs))"
        )

        if !idsToFetchNow.isEmpty {
            for (chunkOffset, (chunk, bodyOnly)) in chunks.enumerated() {
                let currentChunkIndex = chunkOffset + 1
                let fetchToken = UUID()

                let chunkTask = Task<Set<String>, Error> { [weak self, client, database, accountId, dkimValidator] in
                    let tChunk = PerfLogger.now()
                    do {
                        var notFound = Set<String>()
                        var jmapRttMs = 0.0
                        var mapMs = 0.0
                        var dbWriteMs = 0.0
                        var upsertMs = 0.0
                        var completeCount = 0
                        var truncatedCount = 0
                        var totalHtmlBytes = 0
                        var totalTextBytes = 0

                        try await FetchGuard.retryingWhileOvertaken(guarded: !bodyOnly, accountId: accountId, database: database) { isCurrent in
                            let tJmap = PerfLogger.now()
                            let response = try await client.getEmails(
                                accountId: accountId,
                                ids: chunk,
                                properties: bodyOnly ? SyncEmailProperties.bodyOnly : SyncEmailProperties.fullBody,
                                fetchTextBodyValues: true,
                                fetchHTMLBodyValues: true,
                                maxBodyValueBytes: maxBodyValueBytes
                            )
                            jmapRttMs = PerfLogger.elapsedMs(since: tJmap)
                            notFound = Set(response.notFound)

                            completeCount = 0
                            truncatedCount = 0
                            totalHtmlBytes = 0
                            totalTextBytes = 0
                            var storedAll = true

                            if !response.list.isEmpty {
                                let tMap = PerfLogger.now()
                                var completeRecords: [EmailRecord] = []
                                var truncatedRecords: [EmailRecord] = []

                                for email in response.list {
                                    let isTruncated = email.bodyValues?.values.contains(where: { $0.isTruncated == true }) == true
                                    if isTruncated {
                                        // Never permanently persist truncated HTML/text as `bodyFetched = true`:
                                        // keep `bodyFetched = false` so opening the message fetches the full body.
                                        var record = SyncRecordMapper.emailRecord(
                                            from: email,
                                            accountId: accountId,
                                            bodyFetched: false,
                                            validator: dkimValidator
                                        )
                                        record.bodyFetched = false
                                        record.plainTextExtracted = nil
                                        record.textBody = nil
                                        record.htmlBody = nil
                                        truncatedRecords.append(record)
                                    } else {
                                        let record = SyncRecordMapper.emailRecord(
                                            from: email,
                                            accountId: accountId,
                                            bodyFetched: true,
                                            validator: dkimValidator
                                        )
                                        totalHtmlBytes += record.htmlBody?.utf8.count ?? 0
                                        totalTextBytes += record.textBody?.utf8.count ?? 0
                                        completeRecords.append(record)
                                    }
                                }
                                mapMs = PerfLogger.elapsedMs(since: tMap)
                                completeCount = completeRecords.count
                                truncatedCount = truncatedRecords.count

                                let immutableComplete = completeRecords
                                let immutableTruncated = truncatedRecords
                                let tDbWrite = PerfLogger.now()
                                let write = try await database.writer.write { db -> (storedAll: Bool, upsertMs: Double) in
                                    let tUpsert = PerfLogger.now()
                                    if bodyOnly {
                                        // Metadata is already stored, so save just the bodies.
                                        for record in immutableComplete {
                                            try BodyCacheQueries.storeBody(of: record, in: db)
                                        }
                                        if let maxBodyValueBytes {
                                            try BodyCacheQueries.markTruncated(
                                                accountId: accountId,
                                                ids: immutableTruncated.map(\.id),
                                                maxBodyBytes: maxBodyValueBytes,
                                                in: db
                                            )
                                        }
                                        return (true, PerfLogger.elapsedMs(since: tUpsert))
                                    }
                                    let storedAll = try FetchGuard.storeBodies(
                                        of: immutableComplete + immutableTruncated,
                                        accountId: accountId,
                                        isCurrent: try isCurrent(db, response.state),
                                        in: db
                                    )
                                    return (storedAll, PerfLogger.elapsedMs(since: tUpsert))
                                }
                                dbWriteMs = PerfLogger.elapsedMs(since: tDbWrite)
                                upsertMs = write.upsertMs
                                storedAll = write.storedAll
                            }
                            return storedAll
                        }
                        let chunkTotalMs = PerfLogger.elapsedMs(since: tChunk)
                        PerfLogger.log(
                            "[ThreadPerf] SyncEngine.fetchEmailBodies.chunk idx=\(currentChunkIndex)/\(plannedChunks) reqIds=\(chunk.count) complete=\(completeCount) truncated=\(truncatedCount) notFound=\(notFound.count) htmlBytes=\(totalHtmlBytes) textBytes=\(totalTextBytes) jmapRttMs=\(PerfLogger.formatMs(jmapRttMs)) mapMs=\(PerfLogger.formatMs(mapMs)) dbWriteMs=\(PerfLogger.formatMs(dbWriteMs)) upsertMs=\(PerfLogger.formatMs(upsertMs)) chunkTotalMs=\(PerfLogger.formatMs(chunkTotalMs))"
                        )
                        await self?.bodyFetchEnded(fetchToken)
                        return notFound
                    } catch {
                        PerfLogger.log(
                            "[ThreadPerf] SyncEngine.fetchEmailBodies.chunkError idx=\(currentChunkIndex)/\(plannedChunks) reqIds=\(chunk.count) ms=\(PerfLogger.formatMs(PerfLogger.elapsedMs(since: tChunk)))"
                        )
                        await self?.bodyFetchEnded(fetchToken)
                        throw error
                    }
                }

                bodyFetches[fetchToken] = BodyFetch(
                    ids: chunk,
                    isUncapped: isUncappedRequest,
                    priority: priority,
                    urgentCallers: priority > .backfill ? 1 : 0,
                    task: chunkTask
                )
                joined.append(fetchToken)
                for id in chunk {
                    joinableBodyFetches[id] = fetchToken
                }
                tasksToAwait.append(chunkTask)
            }
        }

        var firstError: Error?
        var combinedNotFound = Set<String>()
        for task in tasksToAwait {
            await Self.wait(unlessCancelledFor: task)
            // A cancelled caller leaves at once. Only the backfill, which every stop waits for, waits for its
            // cancelled requests; not for one that goes on for someone else.
            if Task.isCancelled, !(priority == .backfill && task.isCancelled) { throw CancellationError() }
            do {
                let notFound = try await task.value
                combinedNotFound.formUnion(notFound)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        let totalMs = PerfLogger.elapsedMs(since: tStart)
        PerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchEmailBodies.done requested=\(immutableIds.count) uncached=\(uncachedIds.count) chunks=\(plannedChunks) failed=\(firstError != nil) totalMs=\(PerfLogger.formatMs(totalMs))"
        )
        return (combinedNotFound, firstError)
    }

    /// For a caller other than the backfill, whether or not they have ended.
    private func leaveBodyFetches(_ tokens: [UUID]) {
        for token in tokens {
            bodyFetches[token]?.urgentCallers -= 1
        }
        if isStopped {
            cancelAbandonedBodyFetches()
        }
    }

    /// For a stop: cancels the backfill's requests, and those whose callers have gone.
    func cancelAbandonedBodyFetches() {
        cancelBodyFetches { $1.urgentCallers == 0 }
    }

    private func bodyFetchEnded(_ token: UUID) {
        stopJoining(token)
        bodyFetches[token] = nil
    }

    private func stopJoining(_ token: UUID) {
        for id in bodyFetches[token]?.ids ?? [] where joinableBodyFetches[id] == token {
            joinableBodyFetches[id] = nil
        }
    }

    /// Cancels prefetch requests that would compete with a more urgent fetch for `wanted` emails, except
    /// those it is going to join.
    ///
    /// Backfill always pauses, and fetches the rest of a cancelled request when it resumes. A new viewport
    /// fetch also supersedes earlier viewport requests, since their rows have scrolled away.
    private func cancelLowerPriorityBodyFetches(than priority: BodyFetchPriority, isUncapped: Bool, wanted: [String]) {
        pauseBodyBackfill()

        let wantedTokens = Set(wanted.compactMap { joinableBodyFetches[$0] })
        cancelBodyFetches { token, fetch in
            !(wantedTokens.contains(token) && fetch.canServe(isUncapped: isUncapped))
                && (fetch.priority == .backfill || (fetch.priority == .viewport && priority == .viewport))
        }
    }

    /// Later requests don't join a cancelled download.
    func cancelBodyFetches(where isUnwanted: (UUID, BodyFetch) -> Bool) {
        for (token, fetch) in bodyFetches where isUnwanted(token, fetch) {
            fetch.task.cancel()
            stopJoining(token)
        }
    }

    var prefetchMaxBodyBytes: Int {
        currentPrefetchEnvironment().isExpensive ? 128_000 : 512_000
    }

    /// Downloads missing bodies for `threadIds` (rows on screen in the thread list) immediately, cancelling
    /// lower-priority downloads. Runs even in Low Power / Low Data Mode, since these are the emails the user is
    /// most likely to open. Body text is capped at 512 KB, or 128 KB on cellular.
    ///
    /// - Returns: The threads whose bodies are now all cached. Others should be requested again.
    @discardableResult
    public func prefetchBodiesForThreads(threadIds: [String]) async -> Set<String> {
        guard !threadIds.isEmpty, !Task.isCancelled else { return [] }
        let maxBodyBytes = prefetchMaxBodyBytes

        let missingIds = (try? await database.reader.read { db in
            try BodyCacheQueries.missingBodies(
                accountId: accountId,
                threadIds: threadIds,
                maxBodyBytes: maxBodyBytes,
                in: db
            )
        }) ?? []
        guard !Task.isCancelled else { return [] }

        if !missingIds.isEmpty {
            _ = try? await fetchEmailBodiesInternal(
                emailIds: missingIds,
                maxBodyValueBytes: maxBodyBytes,
                priority: .viewport
            )
        }
        return (try? await database.reader.read { db in
            try BodyCacheQueries.fullyCachedThreads(accountId: accountId, among: threadIds, in: db)
        }) ?? []
    }

    /// Stores any of `threadId`'s emails the phone doesn't have yet. Makes no request if none can be missing.
    public func completeThread(threadId: String) async throws {
        guard !isShutDown else { throw CancellationError() }
        try await deltaSync.completeThreads([threadId])
    }

    /// Fetches `threadId`'s emails from the server (`Thread/get` + `Email/get`) and caches whatever is
    /// missing, so remote-only search results open seamlessly in `ThreadDetailView`.
    public func fetchAndCacheThread(threadId: String) async throws {
        guard !isShutDown else { throw CancellationError() }
        let tStart = PerfLogger.now()
        _ = try await client.discoverSession()

        let stateBefore = try await database.reader.read { [accountId] db in
            try FetchGuard.stateToken(.thread, accountId: accountId, in: db)
        }
        let tThread = PerfLogger.now()
        let threadResp = try await client.getThreads(accountId: accountId, ids: [threadId])
        let threadGetMs = PerfLogger.elapsedMs(since: tThread)
        let emailIds = threadResp.list.first?.emailIds ?? []
        guard !emailIds.isEmpty else {
            throw SyncEngineError.invalidOperation("Thread '\(threadId)' not found on server.")
        }

        try await fetchEmailBodies(emailIds: emailIds)
        // Opening it now needs no second `Thread/get`.
        try await deltaSync.markThreadComplete(threadId, emailIds: emailIds, since: stateBefore, responseState: threadResp.state)

        let cachedCount = try await database.reader.read { [accountId] db in
            try DeltaSyncCoordinator.filterCachedEmailIds(accountId: accountId, ids: emailIds, in: db).count
        }
        guard cachedCount > 0 else {
            throw SyncEngineError.invalidOperation("No emails returned for thread '\(threadId)'.")
        }
        let totalMs = PerfLogger.elapsedMs(since: tStart)
        PerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchAndCacheThread emails=\(cachedCount) threadGetMs=\(PerfLogger.formatMs(threadGetMs)) totalMs=\(PerfLogger.formatMs(totalMs))"
        )
    }
}
