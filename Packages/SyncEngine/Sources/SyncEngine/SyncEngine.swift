import Foundation
import GRDB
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
final class NetworkPathStateMonitor: Sendable {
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
/// - Keeping synced and listening to JMAP EventSource (SSE) `StateChange` events, retrying what fails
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

    let dkimValidator = DKIMUnsubscribeValidator()
    let networkMonitor = NetworkPathStateMonitor()

    /// Why a body is being downloaded, lowest priority first.
    enum BodyFetchPriority: Int, Comparable, Sendable {
        case backfill, viewport, foreground

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// One request for the bodies of up to 20 emails.
    struct BodyFetch: Sendable {
        let ids: [String]
        let isUncapped: Bool
        /// The highest of those who asked for it.
        var priority: BodyFetchPriority
        /// How many are waiting for it, the backfill not counted. Without any it goes on, as the next rows on
        /// show may join it, but not past a stop.
        var urgentCallers: Int
        let task: Task<Set<String>, Error>

        /// Whether a request can join this one. An uncapped one can't be left with a body cut short.
        func canServe(isUncapped: Bool) -> Bool {
            self.isUncapped || !isUncapped
        }
    }

    struct InFlightAttachmentDownload: Sendable {
        let token: UUID
        let task: Task<URL, Error>
    }

    /// A sync under way, shared by everyone who asks for one until it decides that it is done. Cancelled
    /// once all of them have gone. Used only on the engine's actor.
    final class SharedRun<Value: Sendable> {
        let id = UUID()
        /// Set in the step that makes this.
        var task: Task<Value, any Error>!
        /// Those waiting for it.
        var callers: Set<UUID> = []
        /// Of `callers`, those who asked after its last pass began.
        var unanswered: Set<UUID> = []
    }

    /// A run of `backfillBodies`, which goes on while anyone wants it. Used only on the engine's actor.
    final class BodyBackfill {
        let id = UUID()
        /// Those waiting for it, until `deadline`.
        var callers: [UUID: (deadline: ContinuousClock.Instant?, end: AsyncStream<Never>.Continuation)] = [:]
        /// Whether a sync asked for it. Nobody waits for that, and it has no deadline.
        var isScheduled = false
        /// Asked for since it last started looking, perhaps for mail it has already passed.
        var isRequestedAgain = false
    }

    /// Between `startListening` and `stopListening`.
    var isListening = false
    /// Syncs whenever one is owed. A stopped one is kept, so that every stop can await it.
    var liveSyncLoop: Task<Void, Never>?
    /// Finishing it makes the loop look again.
    var liveSyncWake: AsyncStream<Never>.Continuation?
    /// Set by a reason to sync, and cleared as a sync starts reading.
    var isSyncOwed = false
    var syncFailures = 0
    var nextSyncAt: ContinuousClock.Instant?
    var sseTask: Task<Void, Never>?
    /// The event stream in use, `nil` when there is none. A stopped one is ignored.
    var eventStreamToken: UUID?
    /// `nil` until the first attempt to connect has succeeded or failed.
    var isEventStreamConnected: Bool?
    /// When the event stream was opened or last brought anything, pings included. The clock runs on while
    /// the app is suspended. `nil` once time in the background ran out: what it says then proves nothing.
    let eventStreamHeardAt = Mutex<ContinuousClock.Instant?>(nil)
    /// This and `activeSync` are cleared by the sync itself, in the step on the actor that ends it. So a
    /// sync found here still takes requests, and nothing can join one that no longer looks for them.
    var initialSync: SharedRun<SyncBootstrapResult>?
    var activeSync: SharedRun<DeltaSyncResult>?
    /// How many of both have ended.
    private var endedSyncs = 0
    var isSyncing: Bool { activeSync != nil }
    /// How many are waiting for each, for tests.
    var callerCounts: (firstSync: Int, sync: Int, backfill: Int) {
        (initialSync?.callers.count ?? 0, activeSync?.callers.count ?? 0, activeBodyBackfill?.callers.count ?? 0)
    }
    private var statusContinuations: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]
    /// Every one running, cancelled or not, by token, until it has finished with the database.
    var bodyFetches: [UUID: BodyFetch] = [:]
    /// The one to join for an email. Never a cancelled one.
    var joinableBodyFetches: [String: UUID] = [:]
    var inFlightAttachmentDownloads: [String: InFlightAttachmentDownload] = [:]
    var activeBodyBackfill: BodyBackfill?
    /// The last one started. Kept once stopped, so that every stop, and the next one, can await it.
    var bodyBackfillTask: Task<Void, Never>?
    var scheduledBodyBackfillTask: Task<Void, Never>?
    /// A stopped one is kept, so that every stop, and the next one, can await it.
    var olderMailTask: Task<Void, Never>?
    /// The one now fetching, `nil` when there is none. A stopped one is ignored.
    var olderMailToken: UUID?
    var isOlderMailFetchRequested = false
    /// Waits for the outbox to have something to retry, and flushes it. A stopped one is kept, so that
    /// every stop can await it.
    var outboxLoop: Task<Void, Never>?
    var isOutboxLoopActive = false
    /// Finishing it makes the loop look at the outbox again.
    var outboxWake: AsyncStream<Never>.Continuation?
    var hasScheduledOutboxRetry = false
    /// Flushes started by a sync, the retry timer or `stopForBackground`; see `flushApart`.
    var ownFlushes: [UUID: Task<Void, Never>] = [:]
    /// The work of every `stopForBackground` still running, abandoned ones included.
    var backgroundDrains: [UUID: Task<Void, Never>] = [:]
    var isNetworkAvailable = true
    /// Indexes mail for search as it arrives. A stopped one is kept, so that every stop can await it.
    var searchIndexingLoop: Task<Void, Never>?
    /// The loop now indexing, `nil` when there is none. A stopped one is ignored.
    var searchIndexingToken: UUID?
    /// Makes the loop look for more to index.
    var searchIndexingWake: AsyncStream<Void>.Continuation?
    /// Finished once what was waiting when they were added has been indexed.
    var searchIndexWaiters: [AsyncStream<Never>.Continuation] = []
    /// Set by `stopBackgroundFetches`, so a sync still finishing doesn't start more work.
    var isStopped = false
    /// Set for good by `shutDown`: unlike a stopped engine, nothing starts this one again.
    var isShutDown = false
    /// Number of viewport and foreground body fetches running; backfill waits until it drops to zero.
    var higherPriorityBodyFetchCount = 0
    var isBodyBackfillPaused = false
    var prefetchEnvironmentOverride: PrefetchEnvironmentSnapshot?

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
        outbox.onResume { [weak draftSync] in
            Task { [weak draftSync] in await draftSync?.uploadsChanged() }
        }
        // Compose or a send is done with files that no draft may name.
        database.draftAttachments.onRelease { [weak draftSync] in
            Task { [weak draftSync] in await draftSync?.tendAttachments() }
        }
    }

    deinit {
        liveSyncLoop?.cancel()
        sseTask?.cancel()
        outboxLoop?.cancel()
        scheduledBodyBackfillTask?.cancel()
        bodyBackfillTask?.cancel()
        olderMailTask?.cancel()
        searchIndexingLoop?.cancel()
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

    func updateStatus(_ newStatus: SyncStatus) {
        status = newStatus
        for continuation in statusContinuations.values {
            continuation.yield(newStatus)
        }
    }

    private func updateBootstrapProgress(completed: Int, total: Int, id: UUID) {
        guard initialSync?.id == id else { return }
        // A quiet retry shows as one only once it gets somewhere.
        if case .bootstrapping = status {} else if completed == 0 { return }
        updateStatus(.bootstrapping(completed: completed, total: total))
    }

    private func updateSyncProgress(_ progress: SyncProgress?, id: UUID) {
        guard activeSync?.id == id, case .syncing = status else { return }
        updateStatus(.syncing(progress))
    }

    // MARK: - Bootstrap & Sync

    /// Bootstraps the account on startup:
    /// 1. Runs initial 90-day rolling sync if not yet bootstrapped, or incremental delta sync if already synced.
    /// 2. Flushes the mutation outbox, which first recovers any `inFlight` mutations from a prior crash/Jetsam kill.
    @discardableResult
    public func bootstrap(
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> SyncBootstrapResult? {
        try await bootstrap(quietly: false, onProgress: onProgress)
    }

    /// - Parameter quietly: Leaves a failure showing until the sync succeeds, for automatic retries.
    func bootstrap(
        quietly: Bool,
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> SyncBootstrapResult? {
        guard !isShutDown else { throw CancellationError() }
        try Task.checkCancellation()
        isStopped = false
        startOutboxRetries()
        startSearchIndexing()

        while true {
            try checkStillWanted()
            let caller = UUID()
            if let running = initialSync, !running.task.isCancelled {
                running.callers.insert(caller)
                let result = try await value(of: running, for: caller)
                // It may have read past what this caller wants to see. The live loop knows whether it has.
                if !quietly {
                    try checkStillWanted()
                    _ = try await syncNow()
                }
                return result
            }

            let endedBefore = endedSyncs
            let hasSyncedBefore = try await database.reader.read { db -> Bool in
                let token = try String.fetchOne(
                    db,
                    sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                    arguments: [accountId, SyncDataType.email.rawValue]
                )
                return token != nil && !token!.isEmpty
            }
            try checkStillWanted()
            if hasSyncedBefore {
                _ = try await syncNow(quietly: quietly)
                return nil
            }
            // A sync already under way (a background task's, say) goes first, as the two never overlap, and
            // may leave nothing for a first sync to do. A cancelled first sync is only waited for.
            if let sync = activeSync?.task {
                await Self.wait(unlessCancelledFor: sync)
                continue
            }
            if let cancelled = initialSync, cancelled.task.isCancelled {
                await Self.wait(unlessCancelledFor: cancelled.task)
                continue
            }
            // So may one that came and went during the read.
            guard initialSync == nil, endedSyncs == endedBefore else { continue }

            let run = SharedRun<SyncBootstrapResult>()
            let id = run.id
            run.task = Task { try await self.runInitialSync(id: id, quietly: quietly, onProgress: onProgress) }
            run.callers = [caller]
            initialSync = run
            return try await value(of: run, for: caller)
        }
    }

    /// For a caller that has been waiting: throws if it was cancelled meanwhile, or the engine stopped.
    private func checkStillWanted() throws {
        try Task.checkCancellation()
        guard !isStopped, !isShutDown else { throw CancellationError() }
    }

    /// Waits for `run`, which `caller` has joined. A cancelled caller returns at once, and the last one to go
    /// takes the run with it.
    private func value<Value: Sendable>(of run: SharedRun<Value>, for caller: UUID) async throws -> Value {
        await Self.wait(unlessCancelledFor: run.task)
        run.callers.remove(caller)
        run.unanswered.remove(caller)
        guard !Task.isCancelled else {
            if run.callers.isEmpty {
                run.task.cancel()
            }
            throw CancellationError()
        }
        return try await run.task.value
    }

    private func runInitialSync(
        id: UUID,
        quietly: Bool,
        onProgress: (@Sendable (Int, Int) async -> Void)?
    ) async throws -> SyncBootstrapResult {
        defer {
            initialSync = nil
            endedSyncs += 1
        }
        try Task.checkCancellation()
        isSyncOwed = false
        if !(quietly && isShowingFailure) {
            updateStatus(.bootstrapping(completed: 0, total: 0))
        }
        do {
            let result = try await deltaSync.performInitialSync { [weak self] completed, total in
                await self?.updateBootstrapProgress(completed: completed, total: total, id: id)
                await onProgress?(completed, total)
            }
            await flushApart()
            try Task.checkCancellation()
            updateStatus(restingStatus)
            syncDidSucceed(quietly: quietly)
            scheduleBodyBackfill()
            scheduleOlderMailFetch()
            return result
        } catch {
            syncDidFail(error)
            throw Task.isCancelled || Self.isDatabaseClosed(error) ? CancellationError() : error
        }
    }

    /// Runs a serialized flush + incremental delta sync cycle.
    /// Returns after a complete pass that began after the call, or throws. Concurrent callers share one
    /// sync, which makes one more pass for all that asked during the last. Outbox flush errors never block
    /// delta sync.
    @discardableResult
    public func syncNow(
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> DeltaSyncResult {
        try await syncNow(quietly: false, onProgress: onProgress)
    }

    func syncNow(
        quietly: Bool,
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> DeltaSyncResult {
        guard !isShutDown else { throw CancellationError() }
        // Before anything is started for it.
        try Task.checkCancellation()
        isStopped = false
        startOutboxRetries()
        startSearchIndexing()
        let caller = UUID()
        let run: SharedRun<DeltaSyncResult>
        if let running = activeSync, !running.task.isCancelled {
            run = running
            run.unanswered.insert(caller)
        } else {
            run = SharedRun()
            let previous = activeSync?.task
            let bootstrapping = initialSync?.task
            run.task = Task {
                try await self.runSync(
                    run, after: previous, and: bootstrapping, quietly: quietly, onProgress: onProgress
                )
            }
            activeSync = run
        }
        run.callers.insert(caller)
        return try await value(of: run, for: caller)
    }

    /// Returns when `task` ends, or when the caller is cancelled, which leaves `task` running: it is
    /// someone else's.
    static func wait<T: Sendable>(unlessCancelledFor task: Task<T, any Error>) async {
        // Unlike `task.result`, iterating a stream ends when the caller is cancelled.
        let (ended, end) = AsyncStream.makeStream(of: Never.self)
        Task {
            _ = await task.result
            end.finish()
        }
        for await _ in ended {}
    }

    /// Whether anyone still waiting has asked for a sync since the last pass began. The pass that follows
    /// covers them. Throws if they can't have one.
    private func takeSyncRequest(of run: SharedRun<DeltaSyncResult>) throws -> Bool {
        guard !run.unanswered.isEmpty else { return false }
        run.unanswered = []
        try Task.checkCancellation()
        return true
    }

    private func runSync(
        _ run: SharedRun<DeltaSyncResult>,
        after previous: Task<DeltaSyncResult, Error>?,
        and bootstrapping: Task<SyncBootstrapResult, Error>?,
        quietly: Bool,
        onProgress: (@Sendable (SyncProgress?) async -> Void)?
    ) async throws -> DeltaSyncResult {
        // Nothing may be awaited between the last `takeSyncRequest` and this.
        defer {
            if activeSync === run {
                activeSync = nil
            }
            endedSyncs += 1
        }
        let id = run.id
        // A cancelled sync is only waited for.
        _ = await previous?.result
        // A delta sync waits for a first sync under way, which is still storing what it would read and
        // write. Each of the two waits only for one started before it, so neither can wait for itself.
        if let bootstrapping {
            await Self.wait(unlessCancelledFor: bootstrapping)
        }
        try Task.checkCancellation()
        if !(quietly && isShowingFailure) {
            updateStatus(.syncing(nil))
        }
        var combinedResult = DeltaSyncResult()
        var hasRun = false
        do {
            // The first pass covers whoever joined while this was waiting.
            _ = try takeSyncRequest(of: run)
            repeat {
                // Never let an outbox flush error block incremental delta sync.
                await flushApart()
                try Task.checkCancellation()
                // Whatever asked for a sync before this is covered by it.
                isSyncOwed = false
                let passResult = try await deltaSync.performDeltaSync { [weak self] progress in
                    await self?.updateSyncProgress(progress, id: id)
                    await onProgress?(progress)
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
                    await flushApart()
                }
            } while try takeSyncRequest(of: run)

            updateStatus(restingStatus)
            syncDidSucceed(quietly: quietly)
            // Even when nothing changed, an earlier backfill may have been interrupted.
            scheduleBodyBackfill()
            // Covers upgrades, and a fetch that was interrupted.
            scheduleOlderMailFetch()
            return combinedResult
        } catch {
            syncDidFail(error)
            // However the request reports it, a stopped sync was cancelled, not refused.
            throw Task.isCancelled || Self.isDatabaseClosed(error) ? CancellationError() : error
        }
    }

    /// Flushes the mutation outbox immediately.
    @discardableResult
    public func flushOutbox() async throws -> OutboxFlushResult {
        guard !isShutDown else { throw CancellationError() }
        return try await outbox.flush()
    }

    /// Flushes in a task of its own, so that cancelling a sync or the retry timer to go to the background
    /// doesn't cut off a change being sent. Only `stopListening` cancels it.
    func flushApart() async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        let task = Task { [outbox] in _ = try? await outbox.flush() }
        ownFlushes[id] = task
        await task.value
        ownFlushes[id] = nil
    }
}
