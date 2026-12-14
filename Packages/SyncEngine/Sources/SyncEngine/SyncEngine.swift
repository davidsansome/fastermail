import Foundation
import HTMLRendering
import JMAPClient
import Storage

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
    private var sseTask: Task<Void, Never>?
    private var activeSyncTask: Task<DeltaSyncResult, Error>?
    private var pendingSyncRequested = false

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

    // MARK: - Bootstrap & Sync

    /// Bootstraps the account on startup:
    /// 1. Recovers any `inFlight` outbox mutations from a prior crash/Jetsam kill.
    /// 2. Runs initial 90-day rolling sync if not yet bootstrapped, or incremental delta sync if already synced.
    /// 3. Flushes the mutation outbox.
    @discardableResult
    public func bootstrap(
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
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
            status = .bootstrapping(completed: 0, total: 0)
            do {
                let result = try await deltaSync.performInitialSync { completed, total in
                    onProgress?(completed, total)
                }
                _ = try await outbox.flush()
                status = sseTask != nil ? .listening : .idle
                return result
            } catch {
                status = .failed(error.localizedDescription)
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
    public func syncNow() async throws -> DeltaSyncResult {
        if let existingTask = activeSyncTask {
            pendingSyncRequested = true
            return try await existingTask.value
        }

        let task = Task<DeltaSyncResult, Error> {
            try await self.runSerializedSyncLoop()
        }
        activeSyncTask = task
        defer {
            activeSyncTask = nil
        }
        return try await task.value
    }

    private func runSerializedSyncLoop() async throws -> DeltaSyncResult {
        status = .syncing
        var combinedResult = DeltaSyncResult()
        var hasRun = false
        do {
            repeat {
                pendingSyncRequested = false
                // Never let an outbox flush error block incremental delta sync.
                _ = try? await outbox.flush()
                let passResult = try await deltaSync.performDeltaSync()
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

            status = sseTask != nil ? .listening : .idle
            return combinedResult
        } catch {
            status = .failed(error.localizedDescription)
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

        status = .listening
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

    /// Stops the live SSE listener cleanly.
    public func stopListening() {
        sseTask?.cancel()
        sseTask = nil
        if status == .listening {
            status = .idle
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
            status = .failed(error.localizedDescription)
        }
    }

    // MARK: - On-Demand Older Mail Pagination, Full Body Fetch & Attachment Download

    /// Paginates older emails in `mailboxId` beyond the 90-day eager sync window.
    public func loadOlderMail(inMailbox mailboxId: String, limit: Int = 50) async throws -> PaginationResult {
        try await deltaSync.loadOlderMail(inMailbox: mailboxId, limit: limit)
    }

    /// Fetches the full body (`textBody`, `htmlBody`, `attachments`, `inlineParts`) for `emailId`
    /// on demand, persists it to SQLite (`bodyFetched = true`, `needsFtsIndex = true`), and returns it.
    @discardableResult
    public func fetchEmailBody(emailId: String) async throws -> EmailRecord {
        let response = try await client.getEmails(
            accountId: accountId,
            ids: [emailId],
            properties: SyncEmailProperties.fullBody,
            fetchTextBodyValues: true,
            fetchHTMLBodyValues: true
        )
        guard let email = response.list.first else {
            throw SyncEngineError.emailNotFound(emailId)
        }

        let record = SyncRecordMapper.emailRecord(
            from: email,
            accountId: accountId,
            bodyFetched: true,
            validator: dkimValidator
        )

        try await database.writer.write { db in
            try record.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true, forceReindex: true)
            let rebasedThreads = try MutationOutbox.rebasePendingMutations(accountId: accountId, in: db)
            var affected = rebasedThreads
            affected.insert(record.threadId)
            try ThreadSummaryProjector().recompute(accountId: accountId, threadIds: affected, in: db)
        }

        return try await database.reader.read { db in
            try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) ?? record
        }
    }

    /// Fetches all emails belonging to `threadId` from the JMAP server (`Thread/get` + chunked `Email/get`),
    /// caches them in local SQLite (`emails`, `email_mailboxes`), rebases pending mutations, and recomputes
    /// `thread_mailbox_summaries` so remote-only search results open seamlessly in `ThreadDetailView`.
    public func fetchAndCacheThread(threadId: String) async throws {
        let session = try await client.discoverSession()
        let maxObjectsInGet = max(1, session.maxObjectsInGet)

        let threadResp = try await client.getThreads(accountId: accountId, ids: [threadId])
        let emailIds = threadResp.list.first?.emailIds ?? []
        guard !emailIds.isEmpty else {
            throw SyncEngineError.invalidOperation("Thread '\(threadId)' not found on server.")
        }

        var fetchedRecords: [EmailRecord] = []
        for chunk in JMAPRequestChunker.chunkIDs(emailIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
            let resp = try await client.getEmails(
                accountId: accountId,
                ids: chunk,
                properties: SyncEmailProperties.fullBody,
                fetchTextBodyValues: true,
                fetchHTMLBodyValues: true
            )
            fetchedRecords.append(contentsOf: resp.list.map {
                SyncRecordMapper.emailRecord(
                    from: $0,
                    accountId: accountId,
                    bodyFetched: true,
                    validator: dkimValidator
                )
            })
        }

        guard !fetchedRecords.isEmpty else {
            throw SyncEngineError.invalidOperation("No emails returned for thread '\(threadId)'.")
        }

        let recordsToPersist = fetchedRecords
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
    }

    /// Downloads an attachment blob on demand via `JMAPBlobTransfer`, caching it in `AttachmentDiskCache`.
    /// Returns the cached file URL immediately on cache hit.
    public func downloadAttachment(
        blobId: String,
        filename: String,
        contentType: String = "application/octet-stream"
    ) async throws -> URL {
        if let cache = attachmentCache, let cachedURL = cache.url(forBlobId: blobId) {
            return cachedURL
        }

        let transfer = try await client.blobTransfer()
        let (tempFileURL, _) = try await transfer.downloadToFile(
            accountId: accountId,
            blobId: blobId,
            type: contentType,
            name: filename
        )

        if let cache = attachmentCache {
            do {
                return try cache.store(blobId: blobId, filename: filename, movingFileAt: tempFileURL)
            } catch {
                try? FileManager.default.removeItem(at: tempFileURL)
                throw error
            }
        }
        return tempFileURL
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
