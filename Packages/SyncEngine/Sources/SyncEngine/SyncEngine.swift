import Foundation
import HTMLRendering
import JMAPClient
#if canImport(Network)
import Network
#endif
import Storage
import Synchronization

/// Snapshot of system power & network constraints governing background prefetching.
struct PrefetchEnvironmentSnapshot: Sendable, Equatable {
    let isLowPowerMode: Bool
    let isConstrained: Bool
    let isExpensive: Bool

    var shouldSkipPrefetch: Bool {
        isLowPowerMode || isConstrained
    }

    var defaultMaxAttachmentBytes: Int {
        isExpensive ? (1 * 1024 * 1024) : (5 * 1024 * 1024)
    }
}

/// Lightweight thread-safe `NWPathMonitor` wrapper tracking Low Data Mode (`isConstrained`)
/// and cellular/metered paths (`isExpensive`) for adaptive prefetching.
private final class NetworkPathStateMonitor: Sendable {
    private struct State: Sendable {
        var isConstrained: Bool = false
        var isExpensive: Bool = false
    }

    private let state = Mutex(State())
    #if canImport(Network)
    private let monitor: NWPathMonitor
    #endif

    init() {
        #if canImport(Network)
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            self?.state.withLock { s in
                s.isConstrained = path.isConstrained
                s.isExpensive = path.isExpensive
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.davidsansome.fastermail.sync-prefetch-path", qos: .utility))
        #endif
    }

    deinit {
        #if canImport(Network)
        monitor.cancel()
        #endif
    }

    func currentSnapshot() -> PrefetchEnvironmentSnapshot {
        let net = state.withLock { $0 }
        return PrefetchEnvironmentSnapshot(
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isConstrained: net.isConstrained,
            isExpensive: net.isExpensive
        )
    }
}

/// Single serialized coordinator for Fastermail's offline-first sync engine.
///
/// Orchestrates:
/// - Session bootstrap & 90-day rolling eager sync (`DeltaSyncCoordinator`)
/// - Incremental JMAP `/changes` delta sync with atomic optimistic rebasing
/// - Live JMAP EventSource (SSE) `StateChange` listening
/// - On-demand older mail pagination beyond the 90-day window
/// - On-demand full email body fetching & attachment downloads (`AttachmentDiskCache`)
/// - Serialized idempotent outbox flushing & crash recovery (`MutationOutbox`)
/// - Local/remote draft sync (`DraftSyncManager`), Undo/Scheduled send (`ComposeSubmissionManager`),
///   and hybrid local+remote search (`HybridSearchCoordinator`).
public actor SyncEngine {
    public nonisolated let accountId: String
    public nonisolated let client: JMAPClient
    public nonisolated let database: AppGroupDatabase
    public nonisolated let attachmentCache: AttachmentDiskCache?
    public nonisolated let configuration: SyncEngineConfiguration

    public nonisolated let outbox: MutationOutbox
    public nonisolated let deltaSync: DeltaSyncCoordinator
    public nonisolated let draftSync: DraftSyncManager
    public nonisolated let submissionManager: ComposeSubmissionManager
    public nonisolated let searchCoordinator: HybridSearchCoordinator

    public private(set) var status: SyncStatus = .idle

    private let ftsIndexer = FTS5Indexer()
    private let dkimValidator = DKIMUnsubscribeValidator()
    private let networkMonitor = NetworkPathStateMonitor()
    private struct InFlightBodyFetch: Hashable, Sendable {
        let token: UUID
        let isUncapped: Bool
        let task: Task<Set<String>, Error>
    }

    private struct InFlightAttachmentDownload: Sendable {
        let token: UUID
        let task: Task<URL, Error>
    }

    private var sseTask: Task<Void, Never>?
    private var activeSyncTask: Task<DeltaSyncResult, Error>?
    private var activeBootstrapToken: UUID?
    private var activeSyncToken: UUID?
    private var pendingSyncRequested = false
    private var statusContinuations: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]
    private var inFlightBodyFetches: [String: InFlightBodyFetch] = [:]
    private var inFlightAttachmentDownloads: [String: InFlightAttachmentDownload] = [:]
    private var activeInboxPrefetch: (token: UUID, task: Task<Void, Never>)?
    private var scheduledInboxPrefetchTask: Task<Void, Never>?
    private var prefetchEnvironmentOverride: PrefetchEnvironmentSnapshot?

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        attachmentCache: AttachmentDiskCache? = nil,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.attachmentCache = attachmentCache
        self.configuration = configuration

        let outbox = MutationOutbox(
            accountId: accountId,
            client: client,
            database: database,
            configuration: configuration
        )
        let deltaSync = DeltaSyncCoordinator(
            accountId: accountId,
            client: client,
            database: database,
            outbox: outbox,
            configuration: configuration
        )
        let draftSync = DraftSyncManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: outbox,
            configuration: configuration
        )
        let submissionManager = ComposeSubmissionManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: outbox,
            draftSync: draftSync,
            configuration: configuration
        )
        let searchCoordinator = HybridSearchCoordinator(
            accountId: accountId,
            client: client,
            database: database
        )

        self.outbox = outbox
        self.deltaSync = deltaSync
        self.draftSync = draftSync
        self.submissionManager = submissionManager
        self.searchCoordinator = searchCoordinator
    }

    deinit {
        sseTask?.cancel()
        scheduledInboxPrefetchTask?.cancel()
        activeInboxPrefetch?.task.cancel()
        for continuation in statusContinuations.values {
            continuation.finish()
        }
    }

    /// Returns a strictly FIFO-ordered stream of `SyncEngine.status` transitions
    /// (including live `.bootstrapping` and `.syncing(SyncProgress?)` updates),
    /// immediately yielding the current `status` upon subscription.
    public func statusUpdates() -> AsyncStream<SyncStatus> {
        let id = UUID()
        let currentStatus = status
        return AsyncStream { continuation in
            statusContinuations[id] = continuation
            continuation.yield(currentStatus)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStatusContinuation(id: id) }
            }
        }
    }

    private func removeStatusContinuation(id: UUID) {
        statusContinuations.removeValue(forKey: id)
    }

    private func updateStatus(_ newStatus: SyncStatus) {
        status = newStatus
        for continuation in statusContinuations.values {
            continuation.yield(newStatus)
        }
    }

    private func updateBootstrapProgress(completed: Int, total: Int, token: UUID) {
        guard activeBootstrapToken == token, case .bootstrapping = status else { return }
        updateStatus(.bootstrapping(completed: completed, total: total))
    }

    private func updateSyncProgress(_ progress: SyncProgress?, token: UUID) {
        guard activeSyncToken == token, case .syncing = status else { return }
        updateStatus(.syncing(progress))
    }

    // MARK: - Bootstrap & Sync

    /// Bootstraps the account on startup:
    /// 1. Recovers any `inFlight` outbox mutations from a prior crash/Jetsam kill.
    /// 2. Runs initial 90-day rolling sync if not yet bootstrapped, or incremental delta sync if already synced.
    /// 3. Flushes the mutation outbox.
    @discardableResult
    public func bootstrap(
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> SyncBootstrapResult? {
        _ = try await outbox.recoverFromCrash()

        let hasSyncedBefore = try await database.reader.read { db -> Bool in
            let token = try String.fetchOne(
                db,
                sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, SyncDataType.email.rawValue]
            )
            return token != nil && !token!.isEmpty
        }

        if !hasSyncedBefore {
            let bootstrapToken = UUID()
            activeBootstrapToken = bootstrapToken
            defer {
                if activeBootstrapToken == bootstrapToken {
                    activeBootstrapToken = nil
                }
            }
            updateStatus(.bootstrapping(completed: 0, total: 0))
            do {
                let result = try await deltaSync.performInitialSync { [weak self] completed, total in
                    await self?.updateBootstrapProgress(completed: completed, total: total, token: bootstrapToken)
                    await onProgress?(completed, total)
                }
                _ = try await outbox.flush()
                if activeBootstrapToken == bootstrapToken {
                    activeBootstrapToken = nil
                }
                updateStatus(sseTask != nil ? .listening : .idle)
                scheduleBackgroundInboxPrefetch()
                return result
            } catch {
                if activeBootstrapToken == bootstrapToken {
                    activeBootstrapToken = nil
                }
                updateStatus(.failed(error.localizedDescription))
                throw error
            }
        } else {
            _ = try await syncNow()
            return nil
        }
    }

    /// Runs a serialized flush + incremental delta sync cycle.
    /// Shares an in-flight sync `Task` so concurrent callers (including `BGTask` handlers) await
    /// actual completion rather than receiving a premature empty result, and schedules one extra pass
    /// if another sync was requested while running. Outbox flush errors never block delta sync.
    @discardableResult
    public func syncNow(
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> DeltaSyncResult {
        if let existingTask = activeSyncTask {
            pendingSyncRequested = true
            return try await existingTask.value
        }

        let task = Task<DeltaSyncResult, Error> {
            try await self.runSerializedSyncLoop(onProgress: onProgress)
        }
        activeSyncTask = task
        defer {
            activeSyncTask = nil
        }
        return try await task.value
    }

    private func runSerializedSyncLoop(
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> DeltaSyncResult {
        updateStatus(.syncing(nil))
        var combinedResult = DeltaSyncResult()
        var hasRun = false
        defer {
            activeSyncToken = nil
        }
        do {
            repeat {
                pendingSyncRequested = false
                let passToken = UUID()
                activeSyncToken = passToken
                // Never let an outbox flush error block incremental delta sync.
                _ = try? await outbox.flush()
                let passResult = try await deltaSync.performDeltaSync { [weak self] progress in
                    await self?.updateSyncProgress(progress, token: passToken)
                    await onProgress?(progress)
                }
                if activeSyncToken == passToken {
                    activeSyncToken = nil
                }
                if hasRun {
                    combinedResult = DeltaSyncResult(
                        mailboxesUpdated: combinedResult.mailboxesUpdated + passResult.mailboxesUpdated,
                        mailboxesDestroyed: combinedResult.mailboxesDestroyed + passResult.mailboxesDestroyed,
                        emailsCreatedOrUpdated: combinedResult.emailsCreatedOrUpdated + passResult.emailsCreatedOrUpdated,
                        emailsDestroyed: combinedResult.emailsDestroyed + passResult.emailsDestroyed,
                        outOfWindowUpdatesIgnored: combinedResult.outOfWindowUpdatesIgnored + passResult.outOfWindowUpdatesIgnored,
                        submissionsUpdated: combinedResult.submissionsUpdated + passResult.submissionsUpdated,
                        scheduledSubmissionsFinalized: combinedResult.scheduledSubmissionsFinalized + passResult.scheduledSubmissionsFinalized,
                        identitiesUpdated: combinedResult.identitiesUpdated + passResult.identitiesUpdated,
                        contactsUpdated: combinedResult.contactsUpdated + passResult.contactsUpdated,
                        contactsSupported: passResult.contactsSupported,
                        recalculatedTypes: combinedResult.recalculatedTypes.union(passResult.recalculatedTypes)
                    )
                } else {
                    combinedResult = passResult
                    hasRun = true
                }
                // If scheduled-send finalization enqueued a move patch, flush it immediately.
                if passResult.scheduledSubmissionsFinalized > 0 {
                    _ = try? await outbox.flush()
                }
            } while pendingSyncRequested

            activeSyncToken = nil
            updateStatus(sseTask != nil ? .listening : .idle)
            if combinedResult.emailsCreatedOrUpdated > 0 {
                scheduleBackgroundInboxPrefetch()
            }
            return combinedResult
        } catch {
            activeSyncToken = nil
            updateStatus(.failed(error.localizedDescription))
            throw error
        }
    }

    /// Flushes the mutation outbox immediately.
    @discardableResult
    public func flushOutbox() async throws -> OutboxFlushResult {
        try await outbox.flush()
    }

    // MARK: - Live SSE Listener

    /// Starts listening to JMAP `EventSource` (`StateChange`) events and triggers incremental delta sync
    /// whenever the server advertises a newer state token for this account.
    public func startListening(
        types: [String] = ["Mailbox", "Thread", "Email", "EmailSubmission", "Identity"],
        pingInterval: Int = 60
    ) async throws {
        stopListening()
        let eventSource = try await client.eventSource(
            types: types,
            closeAfter: .no,
            pingInterval: pingInterval
        )

        updateStatus(.listening)
        sseTask = Task { [weak self] in
            let stream = eventSource.stateChanges()
            do {
                for try await stateChange in stream {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleStateChange(stateChange)
                }
            } catch {
                await self?.handleSSEFailure(error)
            }
        }
    }

    /// Stops the live SSE listener and any background Inbox prefetch tasks cleanly.
    public func stopListening() {
        sseTask?.cancel()
        sseTask = nil
        scheduledInboxPrefetchTask?.cancel()
        scheduledInboxPrefetchTask = nil
        activeInboxPrefetch?.task.cancel()
        activeInboxPrefetch = nil
        if status == .listening {
            updateStatus(.idle)
        }
    }

    private func handleStateChange(_ stateChange: StateChange) async {
        let changed = stateChange.changedTypes(for: accountId)
        guard !changed.isEmpty else { return }

        // Check whether any advertised state differs from local `sync_states`.
        let needsSync = (try? await database.reader.read { db -> Bool in
            for (typeName, newState) in changed {
                let localState = try String.fetchOne(
                    db,
                    sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                    arguments: [accountId, typeName]
                )
                if localState != newState {
                    return true
                }
            }
            return false
        }) ?? true

        if needsSync {
            _ = try? await syncNow()
        }
    }

    private func handleSSEFailure(_ error: Error) {
        if !(error is CancellationError) {
            updateStatus(.failed(error.localizedDescription))
        }
    }

    // MARK: - On-Demand Older Mail Pagination, Full Body Fetch & Attachment Download

    /// Paginates older emails in `mailboxId` beyond the 90-day eager sync window.
    public func loadOlderMail(inMailbox mailboxId: String, limit: Int = 50) async throws -> PaginationResult {
        try await deltaSync.loadOlderMail(inMailbox: mailboxId, limit: limit)
    }

    /// Fetches the full body (`textBody`, `htmlBody`, `attachments`, `inlineParts`) for `emailId`
    /// on demand (uncapped), persists it to SQLite (`bodyFetched = true`, `needsFtsIndex = true`),
    /// and returns it. Delegates to `fetchEmailBodies(emailIds:maxBodyValueBytes: nil)` so
    /// concurrent foreground taps share one request, and throws `SyncEngineError.emailNotFound`
    /// if the server reports `notFound`.
    @discardableResult
    public func fetchEmailBody(emailId: String) async throws -> EmailRecord {
        let notFoundIds = try await fetchEmailBodiesInternal(emailIds: [emailId], maxBodyValueBytes: nil)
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
    /// so opening it later always fetches the complete uncapped body.
    public func fetchEmailBodies(
        emailIds: [String],
        maxBodyValueBytes: Int? = nil
    ) async throws {
        _ = try await fetchEmailBodiesInternal(emailIds: emailIds, maxBodyValueBytes: maxBodyValueBytes)
    }

    @discardableResult
    private func fetchEmailBodiesInternal(
        emailIds: [String],
        maxBodyValueBytes: Int?
    ) async throws -> Set<String> {
        let tStart = SyncPerfLogger.now()
        // Deduplicate preserving order and dropping empty IDs.
        var seen = Set<String>()
        var uniqueIds: [String] = []
        uniqueIds.reserveCapacity(emailIds.count)
        for id in emailIds where !id.isEmpty {
            if seen.insert(id).inserted {
                uniqueIds.append(id)
            }
        }
        guard !uniqueIds.isEmpty else { return [] }
        let immutableIds = uniqueIds

        // Filter out emails already cached with `bodyFetched == 1` in local SQLite.
        let tCacheCheck = SyncPerfLogger.now()
        let uncachedIds = try await database.reader.read { db -> [String] in
            let placeholders = Array(repeating: "?", count: immutableIds.count).joined(separator: ",")
            var arguments: [DatabaseValueConvertible] = [accountId]
            arguments.append(contentsOf: immutableIds)
            let alreadyFetched = Set(
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT id FROM emails
                        WHERE accountId = ? AND bodyFetched = 1 AND id IN (\(placeholders))
                    """,
                    arguments: StatementArguments(arguments)
                )
            )
            return immutableIds.filter { !alreadyFetched.contains($0) }
        }
        let cacheCheckMs = SyncPerfLogger.elapsedMs(since: tCacheCheck)
        guard !uncachedIds.isEmpty else {
            SyncPerfLogger.log(
                "[ThreadPerf] SyncEngine.fetchEmailBodies requested=\(immutableIds.count) uncached=0 cacheCheckMs=\(SyncPerfLogger.formatMs(cacheCheckMs)) totalMs=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: tStart)))"
            )
            return []
        }

        // Read `maxObjectsInGet` BEFORE inspecting/mutating `inFlightBodyFetches` so there is
        // zero actor suspension point between check and insert.
        let maxInGet = await client.currentSession()?.maxObjectsInGet ?? 20
        let chunkSize = min(20, max(1, maxInGet))
        let isUncappedRequest = (maxBodyValueBytes == nil)

        // Separate IDs already being fetched from brand-new IDs to batch into chunks.
        // Note: an uncapped foreground request joins an existing in-flight task only if that
        // task is also uncapped, so foreground opens never get stuck behind a truncated prefetch.
        var tasksToAwait: [Task<Set<String>, Error>] = []
        var seenTokens = Set<UUID>()
        var idsToFetchNow: [String] = []

        for id in uncachedIds {
            if let existing = inFlightBodyFetches[id],
               existing.isUncapped || !isUncappedRequest
            {
                if seenTokens.insert(existing.token).inserted {
                    tasksToAwait.append(existing.task)
                }
            } else {
                idsToFetchNow.append(id)
            }
        }

        let joinedCount = uncachedIds.count - idsToFetchNow.count
        let plannedChunks = idsToFetchNow.isEmpty ? 0 : (idsToFetchNow.count + chunkSize - 1) / chunkSize
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchEmailBodies.start requested=\(immutableIds.count) uncached=\(uncachedIds.count) joinedInFlight=\(joinedCount) toFetch=\(idsToFetchNow.count) chunks=\(plannedChunks) capped=\(!isUncappedRequest) cacheCheckMs=\(SyncPerfLogger.formatMs(cacheCheckMs))"
        )

        if !idsToFetchNow.isEmpty {
            var chunkStart = 0
            var chunkIndex = 0
            while chunkStart < idsToFetchNow.count {
                let chunkEnd = min(chunkStart + chunkSize, idsToFetchNow.count)
                let chunk = Array(idsToFetchNow[chunkStart..<chunkEnd])
                chunkStart = chunkEnd
                chunkIndex += 1
                let currentChunkIndex = chunkIndex
                let fetchToken = UUID()

                let chunkTask = Task<Set<String>, Error> { [weak self, client, database, accountId, dkimValidator] in
                    let tChunk = SyncPerfLogger.now()
                    do {
                        let tJmap = SyncPerfLogger.now()
                        let response = try await client.getEmails(
                            accountId: accountId,
                            ids: chunk,
                            properties: SyncEmailProperties.fullBody,
                            fetchTextBodyValues: true,
                            fetchHTMLBodyValues: true,
                            maxBodyValueBytes: maxBodyValueBytes
                        )
                        let jmapRttMs = SyncPerfLogger.elapsedMs(since: tJmap)
                        let notFound = Set(response.notFound)

                        var mapMs = 0.0
                        var dbWriteMs = 0.0
                        var upsertMs = 0.0
                        var rebaseMs = 0.0
                        var projectorMs = 0.0
                        var completeCount = 0
                        var truncatedCount = 0
                        var totalHtmlBytes = 0
                        var totalTextBytes = 0

                        if !response.list.isEmpty {
                            let tMap = SyncPerfLogger.now()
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
                            mapMs = SyncPerfLogger.elapsedMs(since: tMap)
                            completeCount = completeRecords.count
                            truncatedCount = truncatedRecords.count

                            let immutableComplete = completeRecords
                            let immutableTruncated = truncatedRecords
                            let tDbWrite = SyncPerfLogger.now()
                            let writeBreakdown = try await database.writer.write { db -> (upsertMs: Double, rebaseMs: Double, projectorMs: Double) in
                                var affectedThreads = Set<String>()
                                let tUpsert = SyncPerfLogger.now()
                                for record in immutableComplete {
                                    try record.upsert(
                                        in: db,
                                        preserveFetchedBody: false,
                                        syncMailboxIndex: true,
                                        forceReindex: true
                                    )
                                    affectedThreads.insert(record.threadId)
                                }
                                for record in immutableTruncated {
                                    try record.upsert(
                                        in: db,
                                        preserveFetchedBody: true,
                                        syncMailboxIndex: true,
                                        forceReindex: false
                                    )
                                    affectedThreads.insert(record.threadId)
                                }
                                let uMs = SyncPerfLogger.elapsedMs(since: tUpsert)
                                let tRebase = SyncPerfLogger.now()
                                let rebasedThreads = try MutationOutbox.rebasePendingMutations(accountId: accountId, in: db)
                                let rMs = SyncPerfLogger.elapsedMs(since: tRebase)
                                affectedThreads.formUnion(rebasedThreads)
                                let tProj = SyncPerfLogger.now()
                                if !affectedThreads.isEmpty {
                                    try ThreadSummaryProjector().recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                                }
                                let pMs = SyncPerfLogger.elapsedMs(since: tProj)
                                return (uMs, rMs, pMs)
                            }
                            dbWriteMs = SyncPerfLogger.elapsedMs(since: tDbWrite)
                            upsertMs = writeBreakdown.upsertMs
                            rebaseMs = writeBreakdown.rebaseMs
                            projectorMs = writeBreakdown.projectorMs
                        }
                        let chunkTotalMs = SyncPerfLogger.elapsedMs(since: tChunk)
                        SyncPerfLogger.log(
                            "[ThreadPerf] SyncEngine.fetchEmailBodies.chunk idx=\(currentChunkIndex)/\(plannedChunks) reqIds=\(chunk.count) complete=\(completeCount) truncated=\(truncatedCount) notFound=\(notFound.count) htmlBytes=\(totalHtmlBytes) textBytes=\(totalTextBytes) jmapRttMs=\(SyncPerfLogger.formatMs(jmapRttMs)) mapMs=\(SyncPerfLogger.formatMs(mapMs)) dbWriteMs=\(SyncPerfLogger.formatMs(dbWriteMs)) (upsertMs=\(SyncPerfLogger.formatMs(upsertMs)) rebaseMs=\(SyncPerfLogger.formatMs(rebaseMs)) projectorMs=\(SyncPerfLogger.formatMs(projectorMs))) chunkTotalMs=\(SyncPerfLogger.formatMs(chunkTotalMs))"
                        )
                        await self?.clearInFlightBodyFetches(ids: chunk, token: fetchToken)
                        return notFound
                    } catch {
                        SyncPerfLogger.log(
                            "[ThreadPerf] SyncEngine.fetchEmailBodies.chunkError idx=\(currentChunkIndex)/\(plannedChunks) reqIds=\(chunk.count) ms=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: tChunk)))"
                        )
                        await self?.clearInFlightBodyFetches(ids: chunk, token: fetchToken)
                        throw error
                    }
                }

                let entry = InFlightBodyFetch(token: fetchToken, isUncapped: isUncappedRequest, task: chunkTask)
                for id in chunk {
                    inFlightBodyFetches[id] = entry
                }
                tasksToAwait.append(chunkTask)
            }
        }

        var firstError: Error?
        var combinedNotFound = Set<String>()
        for task in tasksToAwait {
            do {
                let notFound = try await task.value
                combinedNotFound.formUnion(notFound)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        let totalMs = SyncPerfLogger.elapsedMs(since: tStart)
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchEmailBodies.done requested=\(immutableIds.count) uncached=\(uncachedIds.count) chunks=\(plannedChunks) failed=\(firstError != nil) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
        )
        if let firstError {
            throw firstError
        }
        return combinedNotFound
    }

    private func clearInFlightBodyFetches(ids: [String], token: UUID) {
        for id in ids {
            if inFlightBodyFetches[id]?.token == token {
                inFlightBodyFetches.removeValue(forKey: id)
            }
        }
    }

    /// Prefetches bodies for uncached emails belonging to `threadIds` (e.g. from list viewport prefetching),
    /// skipping emails larger than `maxEmailSizeBytes` (capped to 128 KB on cellular) and respecting
    /// Low Power / Low Data Mode.
    public func prefetchBodiesForThreads(
        threadIds: [String],
        maxEmailSizeBytes: Int = 512_000
    ) async {
        guard !Task.isCancelled else { return }
        let env = currentPrefetchEnvironment()
        guard !env.shouldSkipPrefetch else { return }

        let effectiveMaxBytes = env.isExpensive ? min(maxEmailSizeBytes, 128_000) : maxEmailSizeBytes

        var seen = Set<String>()
        var uniqueThreads: [String] = []
        uniqueThreads.reserveCapacity(threadIds.count)
        for tid in threadIds where !tid.isEmpty {
            if seen.insert(tid).inserted {
                uniqueThreads.append(tid)
            }
        }
        guard !uniqueThreads.isEmpty else { return }
        let immutableThreads = uniqueThreads

        let candidateIds: [String] = (try? await database.reader.read { db in
            let placeholders = Array(repeating: "?", count: immutableThreads.count).joined(separator: ",")
            var arguments: [DatabaseValueConvertible] = [accountId, effectiveMaxBytes]
            arguments.append(contentsOf: immutableThreads)
            return try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM emails
                    WHERE accountId = ?
                      AND bodyFetched = 0
                      AND (size = 0 OR size <= ?)
                      AND threadId IN (\(placeholders))
                    ORDER BY receivedAt DESC
                """,
                arguments: StatementArguments(arguments)
            )
        }) ?? []

        guard !candidateIds.isEmpty, !Task.isCancelled else { return }
        try? await fetchEmailBodies(emailIds: candidateIds, maxBodyValueBytes: effectiveMaxBytes)
    }

    /// Single-flight background prefetch of the newest `limit` uncached Inbox email bodies.
    /// Respects Low Power Mode, Low Data Mode, and cellular caps (10 emails / 128 KB max on cellular),
    /// batching in chunks of 20 at `.utility` priority.
    public func prefetchInboxBodies(
        limit: Int = 40,
        maxEmailSizeBytes: Int = 512_000
    ) async {
        guard limit > 0 else { return }
        let env = currentPrefetchEnvironment()
        guard !env.shouldSkipPrefetch else { return }

        let effectiveLimit = env.isExpensive ? min(limit, 10) : limit
        let effectiveMaxBytes = env.isExpensive ? min(maxEmailSizeBytes, 128_000) : maxEmailSizeBytes

        if let existing = activeInboxPrefetch {
            await existing.task.value
            return
        }

        let token = UUID()
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.performInboxBodyPrefetch(limit: effectiveLimit, maxEmailSizeBytes: effectiveMaxBytes)
        }
        activeInboxPrefetch = (token: token, task: task)
        defer {
            if activeInboxPrefetch?.token == token {
                activeInboxPrefetch = nil
            }
        }
        await task.value
    }

    private func scheduleBackgroundInboxPrefetch() {
        guard !currentPrefetchEnvironment().shouldSkipPrefetch else { return }
        scheduledInboxPrefetchTask?.cancel()
        scheduledInboxPrefetchTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            await self.prefetchInboxBodies()
        }
    }

    private func performInboxBodyPrefetch(
        limit: Int,
        maxEmailSizeBytes: Int
    ) async {
        guard !Task.isCancelled else { return }
        guard !currentPrefetchEnvironment().shouldSkipPrefetch else { return }

        let inboxEmailIds: [String] = (try? await database.reader.read { db in
            guard let inboxId = try String.fetchOne(
                db,
                sql: """
                    SELECT id FROM mailboxes
                    WHERE accountId = ? AND LOWER(role) = ?
                    LIMIT 1
                """,
                arguments: [accountId, StorageConstants.MailboxRole.inbox]
            ) else {
                return []
            }
            return try String.fetchAll(
                db,
                sql: """
                    SELECT e.id
                    FROM emails e
                    INNER JOIN email_mailboxes em
                        ON em.accountId = e.accountId AND em.emailId = e.id
                    WHERE e.accountId = ?
                      AND em.mailboxId = ?
                      AND e.bodyFetched = 0
                      AND (e.size = 0 OR e.size <= ?)
                    ORDER BY e.receivedAt DESC
                    LIMIT ?
                """,
                arguments: [accountId, inboxId, maxEmailSizeBytes, limit]
            )
        }) ?? []

        guard !inboxEmailIds.isEmpty else { return }

        let chunkSize = 20
        var offset = 0
        while offset < inboxEmailIds.count {
            guard !Task.isCancelled else { return }
            guard !currentPrefetchEnvironment().shouldSkipPrefetch else { return }
            let end = min(offset + chunkSize, inboxEmailIds.count)
            let batch = Array(inboxEmailIds[offset..<end])
            offset = end
            try? await fetchEmailBodies(emailIds: batch, maxBodyValueBytes: maxEmailSizeBytes)
        }
    }

    private func currentPrefetchEnvironment() -> PrefetchEnvironmentSnapshot {
        prefetchEnvironmentOverride ?? networkMonitor.currentSnapshot()
    }

    func setPrefetchEnvironmentOverride(_ override: PrefetchEnvironmentSnapshot?) {
        prefetchEnvironmentOverride = override
    }

    /// Fetches all emails belonging to `threadId` from the JMAP server (`Thread/get` + chunked `Email/get`),
    /// caches them in local SQLite (`emails`, `email_mailboxes`), rebases pending mutations, and recomputes
    /// `thread_mailbox_summaries` so remote-only search results open seamlessly in `ThreadDetailView`.
    public func fetchAndCacheThread(threadId: String) async throws {
        let tStart = SyncPerfLogger.now()
        let session = try await client.discoverSession()
        let maxObjectsInGet = max(1, session.maxObjectsInGet)

        let tThread = SyncPerfLogger.now()
        let threadResp = try await client.getThreads(accountId: accountId, ids: [threadId])
        let threadGetMs = SyncPerfLogger.elapsedMs(since: tThread)
        let emailIds = threadResp.list.first?.emailIds ?? []
        guard !emailIds.isEmpty else {
            throw SyncEngineError.invalidOperation("Thread '\(threadId)' not found on server.")
        }

        let tEmails = SyncPerfLogger.now()
        var fetchedRecords: [EmailRecord] = []
        var totalHtmlBytes = 0
        var totalTextBytes = 0
        for chunk in JMAPRequestChunker.chunkIDs(emailIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
            let resp = try await client.getEmails(
                accountId: accountId,
                ids: chunk,
                properties: SyncEmailProperties.fullBody,
                fetchTextBodyValues: true,
                fetchHTMLBodyValues: true
            )
            fetchedRecords.append(contentsOf: resp.list.map {
                let record = SyncRecordMapper.emailRecord(
                    from: $0,
                    accountId: accountId,
                    bodyFetched: true,
                    validator: dkimValidator
                )
                totalHtmlBytes += record.htmlBody?.utf8.count ?? 0
                totalTextBytes += record.textBody?.utf8.count ?? 0
                return record
            })
        }
        let emailsGetMs = SyncPerfLogger.elapsedMs(since: tEmails)

        guard !fetchedRecords.isEmpty else {
            throw SyncEngineError.invalidOperation("No emails returned for thread '\(threadId)'.")
        }

        let recordsToPersist = fetchedRecords
        let tDbWrite = SyncPerfLogger.now()
        try await database.writer.write { db in
            var affectedThreads = Set<String>([threadId])
            for record in recordsToPersist {
                try record.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true, forceReindex: true)
                affectedThreads.insert(record.threadId)
            }
            let rebasedThreads = try MutationOutbox.rebasePendingMutations(accountId: accountId, in: db)
            affectedThreads.formUnion(rebasedThreads)
            try ThreadSummaryProjector().recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
        let dbWriteMs = SyncPerfLogger.elapsedMs(since: tDbWrite)
        let totalMs = SyncPerfLogger.elapsedMs(since: tStart)
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchAndCacheThread emails=\(recordsToPersist.count) htmlBytes=\(totalHtmlBytes) textBytes=\(totalTextBytes) threadGetMs=\(SyncPerfLogger.formatMs(threadGetMs)) emailsGetMs=\(SyncPerfLogger.formatMs(emailsGetMs)) dbWriteMs=\(SyncPerfLogger.formatMs(dbWriteMs)) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
        )
    }

    /// Downloads an attachment blob on demand via `JMAPBlobTransfer`, caching it in `AttachmentDiskCache`.
    /// Returns the cached file URL immediately on cache hit and deduplicates concurrent in-flight
    /// downloads by `blobId` so foreground taps join any active background prefetch cleanly.
    public func downloadAttachment(
        blobId: String,
        filename: String,
        contentType: String = "application/octet-stream"
    ) async throws -> URL {
        let tStart = SyncPerfLogger.now()
        if let cache = attachmentCache, let cachedURL = cache.url(forBlobId: blobId) {
            return cachedURL
        }

        if let existing = inFlightAttachmentDownloads[blobId] {
            let url = try await existing.task.value
            SyncPerfLogger.log(
                "[ThreadPerf] SyncEngine.downloadAttachment outcome=joinedInFlight totalMs=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: tStart)))"
            )
            return url
        }

        let downloadToken = UUID()
        let task = Task<URL, Error> { [weak self, client, attachmentCache, accountId] in
            let tTask = SyncPerfLogger.now()
            do {
                let tNet = SyncPerfLogger.now()
                let transfer = try await client.blobTransfer()
                let (tempFileURL, _) = try await transfer.downloadToFile(
                    accountId: accountId,
                    blobId: blobId,
                    type: contentType,
                    name: filename
                )
                let netMs = SyncPerfLogger.elapsedMs(since: tNet)

                let tStore = SyncPerfLogger.now()
                let finalURL: URL
                if let cache = attachmentCache {
                    do {
                        finalURL = try cache.store(blobId: blobId, filename: filename, movingFileAt: tempFileURL)
                    } catch {
                        try? FileManager.default.removeItem(at: tempFileURL)
                        throw error
                    }
                } else {
                    finalURL = tempFileURL
                }
                let storeMs = SyncPerfLogger.elapsedMs(since: tStore)
                let taskTotalMs = SyncPerfLogger.elapsedMs(since: tTask)
                SyncPerfLogger.log(
                    "[ThreadPerf] SyncEngine.downloadAttachment outcome=downloaded netMs=\(SyncPerfLogger.formatMs(netMs)) storeMs=\(SyncPerfLogger.formatMs(storeMs)) totalMs=\(SyncPerfLogger.formatMs(taskTotalMs))"
                )
                await self?.clearInFlightAttachmentDownload(blobId: blobId, token: downloadToken)
                return finalURL
            } catch {
                SyncPerfLogger.log(
                    "[ThreadPerf] SyncEngine.downloadAttachment outcome=error ms=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: tTask)))"
                )
                await self?.clearInFlightAttachmentDownload(blobId: blobId, token: downloadToken)
                throw error
            }
        }

        inFlightAttachmentDownloads[blobId] = InFlightAttachmentDownload(token: downloadToken, task: task)
        return try await task.value
    }

    private func clearInFlightAttachmentDownload(blobId: String, token: UUID) {
        if inFlightAttachmentDownloads[blobId]?.token == token {
            inFlightAttachmentDownloads.removeValue(forKey: blobId)
        }
    }

    /// Prefetches inline `cid:` parts and small attachments for `emailIds` into `AttachmentDiskCache`
    /// with bounded concurrency (max 3) at `.utility` priority.
    ///
    /// Respects Low Power Mode & Low Data Mode, skips already-cached blobs, and defaults
    /// `maxAttachmentBytes` to 5 MB on Wi-Fi / 1 MB on cellular when `nil`.
    public func prefetchAttachments(
        for emailIds: [String],
        includeInlineCIDs: Bool = true,
        maxAttachmentBytes: Int? = nil,
        maxInlineBytes: Int = 2_000_000
    ) async {
        let tStart = SyncPerfLogger.now()
        guard !Task.isCancelled else { return }
        guard let cache = attachmentCache else { return }
        let env = currentPrefetchEnvironment()
        guard !env.shouldSkipPrefetch else { return }

        var seenIds = Set<String>()
        var uniqueEmailIds: [String] = []
        uniqueEmailIds.reserveCapacity(emailIds.count)
        for id in emailIds where !id.isEmpty {
            if seenIds.insert(id).inserted {
                uniqueEmailIds.append(id)
            }
        }
        guard !uniqueEmailIds.isEmpty else { return }
        let immutableEmailIds = uniqueEmailIds

        let effectiveMaxAttachmentBytes = maxAttachmentBytes ?? env.defaultMaxAttachmentBytes

        struct AttachmentCandidate: Sendable {
            let blobId: String
            let filename: String
            let contentType: String
        }

        let tDbRead = SyncPerfLogger.now()
        let attachmentRows: [(attachmentsJson: String, inlinePartsJson: String)] = (try? await database.reader.read { db in
            let placeholders = Array(repeating: "?", count: immutableEmailIds.count).joined(separator: ",")
            var arguments: [DatabaseValueConvertible] = [accountId]
            arguments.append(contentsOf: immutableEmailIds)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT attachmentsJson, inlinePartsJson FROM emails
                    WHERE accountId = ? AND id IN (\(placeholders))
                """,
                arguments: StatementArguments(arguments)
            )
            return rows.map { ($0["attachmentsJson"] as? String ?? "[]", $0["inlinePartsJson"] as? String ?? "[]") }
        }) ?? []
        let dbReadMs = SyncPerfLogger.elapsedMs(since: tDbRead)

        let tScan = SyncPerfLogger.now()
        var seenBlobs = Set<String>()
        var candidates: [AttachmentCandidate] = []
        var totalParts = 0
        var cacheHits = 0
        var skippedSize = 0

        func consider(_ part: EmailAttachmentValue, maxBytes: Int) {
            totalParts += 1
            guard !part.blobId.isEmpty else { return }
            guard part.size <= Int64(maxBytes) else {
                skippedSize += 1
                return
            }
            guard !cache.contains(blobId: part.blobId) else {
                cacheHits += 1
                return
            }
            guard seenBlobs.insert(part.blobId).inserted else { return }
            candidates.append(
                AttachmentCandidate(
                    blobId: part.blobId,
                    filename: part.name ?? "attachment",
                    contentType: part.type.isEmpty ? "application/octet-stream" : part.type
                )
            )
        }

        for row in attachmentRows {
            if includeInlineCIDs {
                let inlineParts = StorageJSON.decode([EmailAttachmentValue].self, from: row.inlinePartsJson) ?? []
                for part in inlineParts {
                    consider(part, maxBytes: maxInlineBytes)
                }
            }
            let attachments = StorageJSON.decode([EmailAttachmentValue].self, from: row.attachmentsJson) ?? []
            for part in attachments {
                let isInline = (part.disposition?.lowercased() == "inline" && part.cid != nil)
                if isInline {
                    if includeInlineCIDs {
                        consider(part, maxBytes: maxInlineBytes)
                    }
                } else {
                    consider(part, maxBytes: effectiveMaxAttachmentBytes)
                }
            }
        }
        let scanMs = SyncPerfLogger.elapsedMs(since: tScan)

        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.prefetchAttachments.plan emails=\(immutableEmailIds.count) parts=\(totalParts) cacheHits=\(cacheHits) skippedSize=\(skippedSize) toDownload=\(candidates.count) dbReadMs=\(SyncPerfLogger.formatMs(dbReadMs)) scanMs=\(SyncPerfLogger.formatMs(scanMs))"
        )

        guard !candidates.isEmpty, !Task.isCancelled else { return }

        let tDownload = SyncPerfLogger.now()
        let maxConcurrency = 3
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrency, candidates.count) {
                let item = candidates[nextIndex]
                nextIndex += 1
                group.addTask(priority: .utility) { [weak self] in
                    guard !Task.isCancelled, let self else { return }
                    _ = try? await self.downloadAttachment(
                        blobId: item.blobId,
                        filename: item.filename,
                        contentType: item.contentType
                    )
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                guard !currentPrefetchEnvironment().shouldSkipPrefetch else {
                    group.cancelAll()
                    return
                }
                if nextIndex < candidates.count {
                    let item = candidates[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .utility) { [weak self] in
                        guard !Task.isCancelled, let self else { return }
                        _ = try? await self.downloadAttachment(
                            blobId: item.blobId,
                            filename: item.filename,
                            contentType: item.contentType
                        )
                    }
                }
            }
        }
        let downloadMs = SyncPerfLogger.elapsedMs(since: tDownload)
        let totalMs = SyncPerfLogger.elapsedMs(since: tStart)
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.prefetchAttachments.done candidates=\(candidates.count) cancelled=\(Task.isCancelled) downloadMs=\(SyncPerfLogger.formatMs(downloadMs)) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
        )
    }

    // MARK: - Maintenance Helpers (FTS5 & Cache)

    /// Indexes a single batch of pending emails in FTS5.
    @discardableResult
    public func indexPendingSearchEntries(batchSize: Int? = nil) async throws -> Int {
        try await deltaSync.indexPendingFTSBatch(batchSize: batchSize)
    }

    /// Drains all pending FTS5 indexing batches (used during `BGProcessingTask` maintenance).
    @discardableResult
    public func indexAllPendingSearchEntries(batchSize: Int? = nil) async throws -> Int {
        let size = batchSize ?? configuration.ftsBatchSize
        let now = configuration.now()
        return try ftsIndexer.indexAllPending(
            accountId: accountId,
            batchSize: size,
            now: now,
            in: database.writer
        )
    }

    /// Runs LRU eviction on the attachment disk cache if configured.
    public func evictAttachmentCacheIfNeeded() {
        attachmentCache?.evictIfNeeded()
    }
}
