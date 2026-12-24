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

    private let dkimValidator = DKIMUnsubscribeValidator()
    private let networkMonitor = NetworkPathStateMonitor()

    /// Why a body is being downloaded, lowest priority first.
    private enum BodyFetchPriority: Int, Comparable, Sendable {
        case backfill, viewport, foreground

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// One request for the bodies of up to 20 emails.
    private struct BodyFetch: Sendable {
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

    private struct InFlightAttachmentDownload: Sendable {
        let token: UUID
        let task: Task<URL, Error>
    }

    /// A sync under way, shared by everyone who asks for one until it decides that it is done. Cancelled
    /// once all of them have gone. Used only on the engine's actor.
    private final class SharedRun<Value: Sendable> {
        let id = UUID()
        /// Set in the step that makes this.
        var task: Task<Value, any Error>!
        /// Those waiting for it.
        var callers: Set<UUID> = []
        /// Of `callers`, those who asked after its last pass began.
        var unanswered: Set<UUID> = []
    }

    /// A run of `backfillBodies`, which goes on while anyone wants it. Used only on the engine's actor.
    private final class BodyBackfill {
        let id = UUID()
        /// Those waiting for it, until `deadline`.
        var callers: [UUID: (deadline: ContinuousClock.Instant?, end: AsyncStream<Never>.Continuation)] = [:]
        /// Whether a sync asked for it. Nobody waits for that, and it has no deadline.
        var isScheduled = false
        /// Asked for since it last started looking, perhaps for mail it has already passed.
        var isRequestedAgain = false
    }

    /// Between `startListening` and `stopListening`.
    private(set) var isListening = false
    /// Syncs whenever one is owed. A stopped one is kept, so that every stop can await it.
    private var liveSyncLoop: Task<Void, Never>?
    /// Finishing it makes the loop look again.
    private var liveSyncWake: AsyncStream<Never>.Continuation?
    /// Set by a reason to sync, and cleared as a sync starts reading.
    private var isSyncOwed = false
    private var syncFailures = 0
    private var nextSyncAt: ContinuousClock.Instant?
    private var sseTask: Task<Void, Never>?
    /// The event stream in use, `nil` when there is none. A stopped one is ignored.
    private var eventStreamToken: UUID?
    /// `nil` until the first attempt to connect has succeeded or failed.
    private(set) var isEventStreamConnected: Bool?
    /// When the event stream was opened or last brought anything, pings included. The clock runs on while
    /// the app is suspended. `nil` once time in the background ran out: what it says then proves nothing.
    private let eventStreamHeardAt = Mutex<ContinuousClock.Instant?>(nil)
    /// This and `activeSync` are cleared by the sync itself, in the step on the actor that ends it. So a
    /// sync found here still takes requests, and nothing can join one that no longer looks for them.
    private var initialSync: SharedRun<SyncBootstrapResult>?
    private var activeSync: SharedRun<DeltaSyncResult>?
    /// How many of both have ended.
    private var endedSyncs = 0
    var isSyncing: Bool { activeSync != nil }
    /// How many are waiting for each, for tests.
    var callerCounts: (firstSync: Int, sync: Int, backfill: Int) {
        (initialSync?.callers.count ?? 0, activeSync?.callers.count ?? 0, activeBodyBackfill?.callers.count ?? 0)
    }
    private var statusContinuations: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]
    /// Every one running, cancelled or not, by token, until it has finished with the database.
    private var bodyFetches: [UUID: BodyFetch] = [:]
    /// The one to join for an email. Never a cancelled one.
    private var joinableBodyFetches: [String: UUID] = [:]
    private var inFlightAttachmentDownloads: [String: InFlightAttachmentDownload] = [:]
    private var activeBodyBackfill: BodyBackfill?
    /// The last one started. Kept once stopped, so that every stop, and the next one, can await it.
    private var bodyBackfillTask: Task<Void, Never>?
    private var scheduledBodyBackfillTask: Task<Void, Never>?
    /// A stopped one is kept, so that every stop, and the next one, can await it.
    private var olderMailTask: Task<Void, Never>?
    /// The one now fetching, `nil` when there is none. A stopped one is ignored.
    private var olderMailToken: UUID?
    private var isOlderMailFetchRequested = false
    /// Waits for the outbox to have something to retry, and flushes it. A stopped one is kept, so that
    /// every stop can await it.
    private var outboxLoop: Task<Void, Never>?
    private var isOutboxLoopActive = false
    /// Finishing it makes the loop look at the outbox again.
    private var outboxWake: AsyncStream<Never>.Continuation?
    private(set) var hasScheduledOutboxRetry = false
    /// Flushes started by a sync, the retry timer or `stopForBackground`; see `flushApart`.
    private var ownFlushes: [UUID: Task<Void, Never>] = [:]
    /// The work of every `stopForBackground` still running, abandoned ones included.
    private var backgroundDrains: [UUID: Task<Void, Never>] = [:]
    private var isNetworkAvailable = true
    /// Indexes mail for search as it arrives. A stopped one is kept, so that every stop can await it.
    private var searchIndexingLoop: Task<Void, Never>?
    /// The loop now indexing, `nil` when there is none. A stopped one is ignored.
    private var searchIndexingToken: UUID?
    /// Makes the loop look for more to index.
    private var searchIndexingWake: AsyncStream<Void>.Continuation?
    /// Finished once what was waiting when they were added has been indexed.
    private var searchIndexWaiters: [AsyncStream<Never>.Continuation] = []
    /// Set by `stopBackgroundFetches`, so a sync still finishing doesn't start more work.
    private var isStopped = false
    /// Set for good by `shutDown`: unlike a stopped engine, nothing starts this one again.
    private var isShutDown = false
    /// Number of viewport and foreground body fetches running; backfill waits until it drops to zero.
    private var higherPriorityBodyFetchCount = 0
    private var isBodyBackfillPaused = false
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

    private func updateStatus(_ newStatus: SyncStatus) {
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
    private func bootstrap(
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

    private func syncNow(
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
    private static func wait<T: Sendable>(unlessCancelledFor task: Task<T, any Error>) async {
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
    private func flushApart() async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        let task = Task { [outbox] in _ = try? await outbox.flush() }
        ownFlushes[id] = task
        await task.value
        ownFlushes[id] = nil
    }

    // MARK: - Outbox Retries

    /// The app's view of the network. Nothing is retried while there is none; on reconnecting, a
    /// listening engine reconnects and syncs at once.
    public func setNetworkAvailable(_ isAvailable: Bool) async {
        guard isAvailable != isNetworkAvailable else { return }
        isNetworkAvailable = isAvailable
        if isAvailable {
            await outbox.resetRetryPacing()
            if isListening, isNetworkAvailable {
                // The app has been showing "offline": say where things stand now. A failure from before
                // the network returned says nothing about it.
                updateStatus(isShowingFailure ? restingStatus : status)
                catchUpAndListen()
            }
        } else {
            hasScheduledOutboxRetry = false
            stopEventStream()
            liveSyncWake?.finish()
        }
        outboxWake?.finish()
    }

    private func startOutboxRetries() {
        guard !isOutboxLoopActive else { return }
        isOutboxLoopActive = true
        let previous = outboxLoop
        outboxLoop = Task { [weak self, outbox, database, configuration] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await outbox.resetRetryPacing()
            guard !Task.isCancelled else { return }

            // Rows also change without a flush, e.g. a send whose response was lost. This reports
            // writes without reading anything itself.
            let failed = Mutex(false)
            let observation = DatabaseRegionObservation(tracking: Table("pending_mutations")).start(
                in: database.writer,
                onError: { _ in failed.withLock { $0 = true } },
                onChange: { [weak self] _ in Task { await self?.wakeOutboxLoop() } }
            )
            defer { observation.cancel() }
            // Drafts are saved, sent and discarded in many places; their attached files follow from here.
            let drafts = DatabaseRegionObservation(tracking: Table("local_drafts")).start(
                in: database.writer,
                onError: { _ in },
                onChange: { [weak self] _ in Task { await self?.draftSync.tendAttachments() } }
            )
            defer { drafts.cancel() }
            if failed.withLock({ $0 }) {
                await self?.outboxLoopFailed()
                return
            }

            // Never sooner than this after a change or a flush, so that nothing can make it spin, and
            // so that whoever made a change gets to flush it first.
            var minimum = configuration.outboxBaseRetryDelay
            while !Task.isCancelled {
                guard let (woken, wake, wait) = await self?.prepareOutboxWait(atLeast: minimum) else { return }
                if let wait, wait <= 0 {
                    await self?.flushApart()
                    minimum = configuration.outboxBaseRetryDelay
                    continue
                }
                let timer = wait.map { wait in
                    Task {
                        guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return false }
                        wake.finish()
                        return true
                    }
                }
                // Ends when the timer fires, something changes, or the loop is cancelled.
                for await _ in woken {}
                timer?.cancel()
                // Asked again after a full sleep: a flush may have failed, or the clock moved.
                minimum = await timer?.value == true ? 0 : configuration.outboxBaseRetryDelay
            }
        }
    }

    /// How long to wait before looking again (`nil`: until something changes), and the stream that ends
    /// when something does. The stream is set up first, so that no change is missed while reading.
    private func prepareOutboxWait(
        atLeast minimum: TimeInterval
    ) async -> (AsyncStream<Never>, AsyncStream<Never>.Continuation, TimeInterval?) {
        let (woken, wake) = AsyncStream.makeStream(of: Never.self)
        outboxWake = wake
        var wait: TimeInterval?
        if isNetworkAvailable, !Task.isCancelled {
            wait = (try? await outbox.delayUntilNextAttempt()).map { max($0, minimum) }
        }
        // The network may have gone, or the loop been stopped, while the outbox was read.
        if !isNetworkAvailable || Task.isCancelled {
            wait = nil
        }
        if !Task.isCancelled {
            hasScheduledOutboxRetry = wait != nil
        }
        return (woken, wake, wait)
    }

    private func wakeOutboxLoop() {
        outboxWake?.finish()
    }

    /// Lets the next sync start it again.
    private func outboxLoopFailed() {
        if !Task.isCancelled {
            isOutboxLoopActive = false
        }
    }

    /// Outbox failures to tell the user about, until `acknowledgeFailures` is called.
    public func unreportedFailures() async throws -> [OutboxFailure] {
        let failures = try await outbox.unreportedFailures()
        // Sending retired the draft; let auto-save work again if the user reopens it.
        for draftId in failures.compactMap(\.draftId) {
            await draftSync.unretireDraft(clientId: draftId)
        }
        return failures
    }

    /// Fetches the identities now, for a sender that isn't among those stored.
    public nonisolated func refreshIdentities() async throws {
        try await SenderIdentity.refresh(
            accountId: accountId, client: client, database: database, now: configuration.now()
        )
    }

    public func acknowledgeFailures(ids: [String]) async throws {
        try await outbox.acknowledgeFailures(ids: ids)
    }

    // MARK: - Keeping Synced & Listening

    /// Keeps the mail synced and listens for changes until `stopListening`: syncs now, opens the JMAP
    /// `EventSource`, syncs on every (re)connection and advertised change, and retries what fails with
    /// backoff. Only a rejected token ends the retries. Call it again on returning to the app: that catches up
    /// at once if a sync failed or the stream may have missed something, and otherwise asks for nothing.
    public func startListening() {
        guard !isShutDown else { return }
        resumeSending()
        isStopped = false
        // Here as well as on a sync, which there is none of while offline.
        startSearchIndexing()
        Task { [draftSync] in
            await draftSync.rearmTimers()
            await draftSync.tendAttachments()
        }
        if isListening {
            if syncFailures > 0 || isEventStreamConnected == false || isEventStreamSilent {
                catchUpAndListen()
            }
            return
        }
        isListening = true
        catchUpAndListen()
        let previous = liveSyncLoop
        liveSyncLoop = Task { [weak self] in
            await previous?.value
            while !Task.isCancelled {
                guard let (woken, timer) = await self?.syncWhileDue() else { return }
                // Ends when the timer fires, something changes, or the loop is cancelled.
                for await _ in woken {}
                timer?.cancel()
            }
        }
    }

    /// Stops listening, syncing and any background downloads, and returns once all of them have finished
    /// with the database. A running sync is cancelled; each page of it is stored whole or not at all.
    /// A change being sent by it is cut off and reconciled later: use `stopForBackground` to let it finish.
    public func stopListening() async {
        let syncing = cancelSyncing()
        let drains = Array(backgroundDrains.values)
        drains.forEach { $0.cancel() }
        let flushes = Array(ownFlushes.values)
        flushes.forEach { $0.cancel() }
        await draftSync.cancelAllPendingTimers()
        for task in syncing + drains + flushes {
            await task.value
        }
    }

    /// Stops the engine for good, for sign-out: whatever still holds it can't make it sync, send or
    /// download again. Returns once what it was doing has stopped.
    public func shutDown() async {
        isShutDown = true
        outbox.haltFlush()
        await client.shutDown()
        // Downloads on demand are not among what `stopListening` waits for.
        let bodies = bodyFetches.values.map(\.task)
        let attachments = inFlightAttachmentDownloads.values.map(\.task)
        bodies.forEach { $0.cancel() }
        attachments.forEach { $0.cancel() }
        await stopListening()
        for task in bodies { _ = await task.result }
        for task in attachments { _ = await task.result }
        await draftSync.stopAttachmentUploads()
        // A flush or a send started by someone else (a notification action, Compose) still has its
        // result to store; with its request cancelled, that is soon.
        await outbox.waitForFlush()
        await submissionManager.waitForSends()
    }

    /// Stops listening, syncing and downloading for the background, but first lets what the user did reach
    /// the server: sends and draft syncs under way finish, and the outbox sends whatever falls due within
    /// `budget`, a send held for undo included. Returns once none of that touches the database any more,
    /// or when the budget runs out. From that point, or from the return if sooner, no change is taken up and
    /// nothing is written unasked, until `resumeSending`. On returning to the foreground, cancel the calling
    /// task and then call that; `startListening`, which includes it, may be called at any time.
    /// - Returns: whether changes are still waiting to be sent.
    @discardableResult
    public func stopForBackground(within budget: Duration) async -> Bool {
        let started = ContinuousClock.now
        let deadline = started + budget
        // Not if already back in the foreground. The outbox keeps to the deadline by itself.
        guard !isShutDown, let resumption = outbox.resumeFlushing(until: deadline) else { return false }
        // An earlier call's drain is superseded by this one.
        let superseded = Array(backgroundDrains.values)
        superseded.forEach { $0.cancel() }
        // Everything is cancelled before the first suspension, so a later `startListening` stands.
        let syncing = cancelSyncing() + superseded
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        let work = Task {
            // The cancelled reads end while the changes go out.
            async let reads: Void = Self.wait(for: syncing)
            await self.drainOutbox(until: deadline)
            await reads
            // Nothing more can go out in time, but something may have been taken up since.
            if outbox.haltFlush(ifStill: resumption) {
                await outbox.waitForFlush()
                await submissionManager.waitForSends()
            }
            self.backgroundDrains[id] = nil
            finish.yield()
            finish.finish()
        }
        backgroundDrains[id] = work
        let timer = Task { [draftSync] in
            guard (try? await Task.sleep(until: deadline)) != nil else { return }
            work.cancel()
            await draftSync.cutOffPausedUploads()
            // Even out of time, the cancelled reads are given a moment to let go of the database.
            try? await Task.sleep(until: max(deadline, started + .seconds(1)))
            finish.finish()
        }
        for await _ in finished {}
        timer.cancel()
        // Also when the caller was cancelled. Requests already out run in tasks of their own.
        outbox.haltFlush(ifStill: resumption)
        work.cancel()
        let hasLeftovers = await draftSync.hasLeftoverAttachments()
        // None may write once the database is closed.
        await draftSync.cutOffPausedUploads()
        await draftSync.waitForUploadsToPause(until: .now + .seconds(1))
        return await outbox.hasUnsentChanges() || hasLeftovers
    }

    /// Lifts the halt that `stopForBackground` or `abandonForExpiry` put on sending. Call it on returning to
    /// the app and when new background work starts.
    public nonisolated func resumeSending() {
        outbox.resumeFlushing()
    }

    /// For when there is no time left: stops the outbox taking changes at once, then cancels listening,
    /// syncing, downloads and the retry timer in the task returned, unless it is cancelled or
    /// `resumeSending` comes first.
    public nonisolated func abandonForExpiry() -> Task<Void, Never> {
        let resumption = outbox.haltFlush()
        // The app may be suspended before the task runs, and resume sending before it does.
        eventStreamHeardAt.withLock { $0 = nil }
        return Task { await abandon(since: resumption) }
    }

    private func abandon(since resumption: Int) async {
        guard !Task.isCancelled, resumption == outbox.resumption else { return }
        _ = cancelSyncing()
        backgroundDrains.values.forEach { $0.cancel() }
        await draftSync.cutOffPausedUploads()
    }

    private static func wait(for tasks: [Task<Void, Never>]) async {
        for task in tasks {
            await task.value
        }
    }

    private func drainOutbox(until deadline: ContinuousClock.Instant) async {
        // Sends and draft syncs don't go through the outbox unless they fail, and nothing waits for them.
        async let others: Void = finishWorkOutsideOutbox(until: deadline)
        await sendDueChanges(until: deadline)
        await others
        // What failed there has been queued.
        await sendDueChanges(until: deadline)
    }

    private func finishWorkOutsideOutbox(until deadline: ContinuousClock.Instant) async {
        await draftSync.finishPendingSyncs(until: deadline)
        await submissionManager.waitForSends()
        await draftSync.waitForAttachmentUploads(until: deadline)
    }

    private func sendDueChanges(until deadline: ContinuousClock.Instant) async {
        while !Task.isCancelled, isNetworkAvailable, ContinuousClock.now < deadline {
            await flushApart()
            // It may have joined a flush already running.
            await outbox.waitForFlush()
            guard let wait = try? await outbox.delayUntilNextAttempt() else { return }
            // Something due already gets a gap, so that this can't spin.
            let pause = wait > 0 ? wait : configuration.outboxBaseRetryDelay
            guard ContinuousClock.now + .seconds(pause) < deadline,
                  (try? await Task.sleep(for: .seconds(pause))) != nil
            else { return }
        }
        await outbox.waitForFlush()
    }

    /// Cancels listening, syncing and downloads at once, and returns the tasks to wait for.
    private func cancelSyncing() -> [Task<Void, Never>] {
        isListening = false
        let initial = initialSync?.task
        let sync = activeSync?.task
        var tasks = [liveSyncLoop, sseTask].compactMap { $0 }
        liveSyncLoop?.cancel()
        initial?.cancel()
        sync?.cancel()
        stopEventStream()
        tasks += cancelBackgroundFetches()
        if let initial {
            tasks.append(Task { _ = await initial.result })
        }
        if let sync {
            tasks.append(Task { _ = await sync.result })
        }
        return tasks
    }

    /// Cancels the work that runs on after a sync (older mail, thread completion, bodies, search indexing,
    /// outbox retries) and returns once it has finished with the database, so it can be suspended. What it hadn't got to
    /// stays queued, and the next `syncNow` starts it again. A change being sent is left to finish.
    public func stopBackgroundFetches() async {
        for task in cancelBackgroundFetches() {
            await task.value
        }
    }

    private func cancelBackgroundFetches() -> [Task<Void, Never>] {
        isStopped = true
        outboxLoop?.cancel()
        isOutboxLoopActive = false
        hasScheduledOutboxRetry = false
        olderMailTask?.cancel()
        olderMailToken = nil
        stopBodyBackfill()
        stopSearchIndexing()
        return [olderMailTask, bodyBackfillTask, outboxLoop, searchIndexingLoop].compactMap { $0 }
            + bodyFetches.values.map(\.task).filter(\.isCancelled).map { fetch in Task { _ = await fetch.result } }
    }

    /// Syncs at once, and replaces the event stream so that nothing waits out an old backoff.
    private func catchUpAndListen() {
        syncFailures = 0
        nextSyncAt = nil
        isSyncOwed = true
        stopEventStream()
        startEventStream()
        liveSyncWake?.finish()
    }

    /// Syncs while one is owed, then says what to wait for before looking again.
    private func syncWhileDue() async -> (AsyncStream<Never>, Task<Void, Never>?)? {
        var isOwed: Bool { isNetworkAvailable && isSyncOwed }
        while !Task.isCancelled, isOwed, nextSyncAt.map({ $0 <= .now }) ?? true {
            let failuresBefore = syncFailures
            do {
                _ = try await bootstrap(quietly: true)
            } catch is CancellationError {
                // Someone else's cancellation; the sync is still owed.
                await Task.yield()
            } catch {
                // Not every error gets as far as a sync that records it.
                if syncFailures == failuresBefore, !Task.isCancelled {
                    syncDidFail(error)
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        let (woken, wake) = AsyncStream.makeStream(of: Never.self)
        liveSyncWake = wake
        let timer = (isOwed ? nextSyncAt : nil).map { due in
            Task {
                try? await Task.sleep(until: due)
                wake.finish()
            }
        }
        return (woken, timer)
    }

    /// Whether a ping is overdue, so that the connection may have died without a word, e.g. while the app was
    /// suspended. Left alone, that is noticed only at `JMAPEventSource.silenceTimeout`.
    private var isEventStreamSilent: Bool {
        guard eventStreamToken != nil else { return false }
        guard let heardAt = eventStreamHeardAt.withLock({ $0 }) else { return true }
        return .now - heardAt > .seconds(Double(configuration.livePingSeconds) * 1.25)
    }

    private var restingStatus: SyncStatus {
        isEventStreamConnected == true ? .listening : .idle
    }

    private var isShowingFailure: Bool {
        if case .failed = status { return true }
        return false
    }

    private func syncDidSucceed(quietly: Bool) {
        // A stream that is backing off is tried again after a recovery, or a sync someone asked for.
        // Not after the syncs its own connections ask for, which would undo its backoff.
        let isWorthReconnecting = isEventStreamConnected == false && (!quietly || syncFailures > 0)
        syncFailures = 0
        nextSyncAt = nil
        Task { [draftSync] in await draftSync.tendAttachments() }
        if isListening, eventStreamToken == nil || isWorthReconnecting {
            stopEventStream()
            startEventStream()
        }
        liveSyncWake?.finish()
    }

    private func syncDidFail(_ error: Error) {
        // Stopping is not a failure.
        guard !Task.isCancelled else {
            isSyncOwed = true
            if case .failed = status {} else { updateStatus(restingStatus) }
            // The live loop may have looked while this sync seemed to cover what was owed.
            liveSyncWake?.finish()
            return
        }
        // Nor is running into the database closing for the background.
        guard !Self.isDatabaseClosed(error) else {
            isSyncOwed = true
            nextSyncAt = .now + .seconds(configuration.liveRetryPolicy.delay(forAttempt: 1))
            if case .failed = status {} else { updateStatus(restingStatus) }
            liveSyncWake?.finish()
            return
        }
        syncFailures += 1
        var delay = configuration.liveRetryPolicy.delay(forAttempt: syncFailures)
        if case JMAPError.rateLimited(let retryAfter?) = error {
            delay = max(delay, retryAfter)
        }
        nextSyncAt = .now + .seconds(delay)
        isSyncOwed = true
        if Self.isUnauthorized(error) {
            // A rejected token is not tried again until the next start, reconnect or successful sync.
            isSyncOwed = false
            stopEventStream()
        }
        updateStatus(.failed(error.localizedDescription))
        liveSyncWake?.finish()
    }

    /// What a suspended database answers a write with.
    private static func isDatabaseClosed(_ error: Error) -> Bool {
        guard let code = (error as? DatabaseError)?.resultCode else { return false }
        return code == .SQLITE_ABORT || code == .SQLITE_INTERRUPT
    }

    private static func isUnauthorized(_ error: Error) -> Bool {
        switch error {
        case JMAPError.unauthorized, SyncEngineError.jmapError(.unauthorized):
            return true
        default:
            return false
        }
    }

    private func startEventStream() {
        guard isListening, isNetworkAvailable else { return }
        let token = UUID()
        eventStreamToken = token
        eventStreamHeardAt.withLock { $0 = .now }
        let previous = sseTask
        let policy = configuration.liveRetryPolicy
        let pingInterval = configuration.livePingSeconds
        sseTask = Task { [weak self, client] in
            await previous?.value
            var failures = 0
            // `stateChanges` reconnects by itself; this opens a new one if it gives up.
            while !Task.isCancelled {
                do {
                    let eventSource = try await client.eventSource(
                        types: ["Mailbox", "Thread", "Email", "EmailSubmission", "Identity"],
                        pingInterval: pingInterval,
                        reconnectPolicy: policy
                    )
                    let changes = eventSource.stateChanges(
                        onConnectionChange: { [weak self] isConnected in
                            await self?.eventStreamConnectionChanged(isConnected, token: token)
                        },
                        onActivity: { [weak self] in self?.eventStreamHeardAt.withLock { if $0 != nil { $0 = .now } } }
                    )
                    for try await stateChange in changes {
                        guard !Task.isCancelled else { return }
                        await self?.handleStateChange(stateChange)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.eventStreamFailed(error, token: token)
                }
                failures += 1
                guard (try? await Task.sleep(for: .seconds(policy.delay(forAttempt: failures)))) != nil else { return }
            }
        }
    }

    private func stopEventStream() {
        sseTask?.cancel()
        eventStreamToken = nil
        isEventStreamConnected = nil
        if status == .listening {
            updateStatus(.idle)
        }
    }

    private func eventStreamConnectionChanged(_ isConnected: Bool, token: UUID) {
        guard eventStreamToken == token else { return }
        isEventStreamConnected = isConnected
        if isConnected {
            // Changes made before now were not announced. A sync yet to start reading covers them.
            isSyncOwed = true
            liveSyncWake?.finish()
        }
        // A sync or a failure on show stays until a sync says otherwise.
        if status == .idle || status == .listening {
            updateStatus(restingStatus)
        }
    }

    private func eventStreamFailed(_ error: Error, token: UUID) {
        guard eventStreamToken == token else { return }
        eventStreamConnectionChanged(false, token: token)
        // A sync settles whether the token is rejected, which ends the retries.
        if Self.isUnauthorized(error) {
            isSyncOwed = true
            liveSyncWake?.finish()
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
            isSyncOwed = true
            liveSyncWake?.finish()
        }
    }

    // MARK: - On-Demand Older Mail Pagination, Full Body Fetch & Attachment Download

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
    private func fetchEmailBodiesInternal(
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
        guard !uniqueIds.isEmpty else { return ([], nil) }
        let immutableIds = uniqueIds

        // Filter out emails already cached with `bodyFetched == 1` in local SQLite.
        let tCacheCheck = SyncPerfLogger.now()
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
        let cacheCheckMs = SyncPerfLogger.elapsedMs(since: tCacheCheck)
        guard !uncachedIds.isEmpty else {
            SyncPerfLogger.log(
                "[ThreadPerf] SyncEngine.fetchEmailBodies requested=\(immutableIds.count) uncached=0 cacheCheckMs=\(SyncPerfLogger.formatMs(cacheCheckMs)) totalMs=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: tStart)))"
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
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchEmailBodies.start requested=\(immutableIds.count) uncached=\(uncachedIds.count) joinedInFlight=\(joinedCount) toFetch=\(idsToFetchNow.count) chunks=\(plannedChunks) capped=\(!isUncappedRequest) cacheCheckMs=\(SyncPerfLogger.formatMs(cacheCheckMs))"
        )

        if !idsToFetchNow.isEmpty {
            for (chunkOffset, (chunk, bodyOnly)) in chunks.enumerated() {
                let currentChunkIndex = chunkOffset + 1
                let fetchToken = UUID()

                let chunkTask = Task<Set<String>, Error> { [weak self, client, database, accountId, dkimValidator] in
                    let tChunk = SyncPerfLogger.now()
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
                            let tJmap = SyncPerfLogger.now()
                            let response = try await client.getEmails(
                                accountId: accountId,
                                ids: chunk,
                                properties: bodyOnly ? SyncEmailProperties.bodyOnly : SyncEmailProperties.fullBody,
                                fetchTextBodyValues: true,
                                fetchHTMLBodyValues: true,
                                maxBodyValueBytes: maxBodyValueBytes
                            )
                            jmapRttMs = SyncPerfLogger.elapsedMs(since: tJmap)
                            notFound = Set(response.notFound)

                            completeCount = 0
                            truncatedCount = 0
                            totalHtmlBytes = 0
                            totalTextBytes = 0
                            var storedAll = true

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
                                let write = try await database.writer.write { db -> (storedAll: Bool, upsertMs: Double) in
                                    let tUpsert = SyncPerfLogger.now()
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
                                        return (true, SyncPerfLogger.elapsedMs(since: tUpsert))
                                    }
                                    let storedAll = try FetchGuard.storeBodies(
                                        of: immutableComplete + immutableTruncated,
                                        accountId: accountId,
                                        isCurrent: try isCurrent(db, response.state),
                                        in: db
                                    )
                                    return (storedAll, SyncPerfLogger.elapsedMs(since: tUpsert))
                                }
                                dbWriteMs = SyncPerfLogger.elapsedMs(since: tDbWrite)
                                upsertMs = write.upsertMs
                                storedAll = write.storedAll
                            }
                            return storedAll
                        }
                        let chunkTotalMs = SyncPerfLogger.elapsedMs(since: tChunk)
                        SyncPerfLogger.log(
                            "[ThreadPerf] SyncEngine.fetchEmailBodies.chunk idx=\(currentChunkIndex)/\(plannedChunks) reqIds=\(chunk.count) complete=\(completeCount) truncated=\(truncatedCount) notFound=\(notFound.count) htmlBytes=\(totalHtmlBytes) textBytes=\(totalTextBytes) jmapRttMs=\(SyncPerfLogger.formatMs(jmapRttMs)) mapMs=\(SyncPerfLogger.formatMs(mapMs)) dbWriteMs=\(SyncPerfLogger.formatMs(dbWriteMs)) upsertMs=\(SyncPerfLogger.formatMs(upsertMs)) chunkTotalMs=\(SyncPerfLogger.formatMs(chunkTotalMs))"
                        )
                        await self?.bodyFetchEnded(fetchToken)
                        return notFound
                    } catch {
                        SyncPerfLogger.log(
                            "[ThreadPerf] SyncEngine.fetchEmailBodies.chunkError idx=\(currentChunkIndex)/\(plannedChunks) reqIds=\(chunk.count) ms=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: tChunk)))"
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
        let totalMs = SyncPerfLogger.elapsedMs(since: tStart)
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchEmailBodies.done requested=\(immutableIds.count) uncached=\(uncachedIds.count) chunks=\(plannedChunks) failed=\(firstError != nil) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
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
    private func cancelAbandonedBodyFetches() {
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
    private func cancelBodyFetches(where isUnwanted: (UUID, BodyFetch) -> Bool) {
        for (token, fetch) in bodyFetches where isUnwanted(token, fetch) {
            fetch.task.cancel()
            stopJoining(token)
        }
    }

    private var prefetchMaxBodyBytes: Int {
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

    // MARK: - Body Backfill

    /// Downloads every missing body in the rolling window: Inbox newest first, then everything else newest
    /// first, skipping Trash and Spam. Cellular is limited to recent Inbox mail, and Low Power / Low Data Mode
    /// stops it. Progress is saved after each batch of 20, so an interrupted run continues where it left off.
    ///
    /// Concurrent callers share one run, which looks again for those who joined it, and is cancelled once all
    /// of them have been. Returns early if a more urgent fetch pauses it; it then resumes by itself, unless
    /// everyone who wanted it had a limit. Does nothing on a stopped engine: a sync has to resume it first.
    /// - Parameter maxDuration: Stops starting new batches after this long.
    public func backfillBodies(maxDuration: Duration? = nil) async {
        let deadline = maxDuration.map { ContinuousClock.now + $0 }
        guard let backfill = requestBodyBackfill(isLimited: deadline != nil) else { return }
        let caller = UUID()
        let (ended, end) = AsyncStream.makeStream(of: Never.self)
        backfill.callers[caller] = (deadline, end)
        // Ends with the run, at the first batch after the deadline, or when the caller is cancelled.
        for await _ in ended {}
        backfill.callers[caller] = nil
        if backfill.callers.isEmpty, !backfill.isScheduled, activeBodyBackfill === backfill {
            endBodyBackfill()
            cancelBodyFetches { $1.priority == .backfill }
        }
    }

    /// Checks mail a resync didn't fetch, then fetches the older mail that should be on the phone, then the
    /// rest of stored threads, and on the way clears out what is no longer needed. In its own task, so that
    /// neither the first screen nor new mail waits for old mail.
    private func scheduleOlderMailFetch() {
        guard !isStopped else { return }
        isOlderMailFetchRequested = true
        guard olderMailToken == nil else { return }
        let token = UUID()
        olderMailToken = token
        let previous = olderMailTask
        olderMailTask = Task(priority: .utility) { [weak self, deltaSync] in
            await previous?.value
            while await self?.takeOlderMailRequest(token: token) == true {
                // A failure is retried after the next sync.
                // Most urgent first: mail on show that a resync didn't fetch, older mail the phone should
                // have, and threads that changed. Then, when there is power and data to spare, the rest of
                // what the resync didn't fetch, and the sweep of stored threads.
                let maySpare: @Sendable () async -> Bool = { [weak self] in await self?.waitToSweepThreads() ?? false }
                try? await deltaSync.refreshStaleEmails { false }
                try? await deltaSync.fetchOlderEmailsIfNeeded()
                try? await deltaSync.completePendingThreads { false }
                try? await deltaSync.removeLeftovers()
                try? await deltaSync.refreshStaleEmails(mayCheckRest: maySpare)
                try? await deltaSync.completePendingThreads(maySweep: maySpare)
            }
        }
    }

    /// Whether to do a pass; a sync that finished during the last one asks for another.
    private func takeOlderMailRequest(token: UUID) -> Bool {
        // A cancelled task must not take the request, or the place, of its successor.
        guard !Task.isCancelled, olderMailToken == token else { return false }
        guard isOlderMailFetchRequested else {
            olderMailToken = nil
            return false
        }
        isOlderMailFetchRequested = false
        return true
    }

    /// Work on old mail (checking it after a resync, the sweep of threads) gives way to what the user is
    /// looking at, and stops as body backfill does in Low Power and Low Data Mode.
    private func waitToSweepThreads() async -> Bool {
        while higherPriorityBodyFetchCount > 0 {
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return false }
        }
        return !currentPrefetchEnvironment().shouldSkipPrefetch
    }

    func waitForOlderMail() async {
        await olderMailTask?.value
    }

    /// Returns once the backfill that a sync scheduled is over, for tests.
    func waitForScheduledBackfill() async {
        await scheduledBodyBackfillTask?.value
        await bodyBackfillTask?.value
    }

    /// The backfill in progress, starting one if there is none. `nil` if it has to wait, or may not start: the
    /// engine may have been stopped, or the caller cancelled, on the way here.
    private func requestBodyBackfill(isLimited: Bool) -> BodyBackfill? {
        guard !isStopped, !isShutDown, !Task.isCancelled else { return nil }
        guard higherPriorityBodyFetchCount == 0 else {
            if !isLimited {
                isBodyBackfillPaused = true
            }
            return nil
        }
        isBodyBackfillPaused = false
        if let running = activeBodyBackfill {
            running.isRequestedAgain = true
            return running
        }
        let backfill = BodyBackfill()
        let id = backfill.id
        let previous = bodyBackfillTask
        bodyBackfillTask = Task(priority: .utility) { [weak self] in
            await previous?.value
            await self?.runBodyBackfill(id: id)
            return
        }
        activeBodyBackfill = backfill
        return backfill
    }

    private func scheduleBodyBackfill() {
        guard !isStopped else { return }
        scheduledBodyBackfillTask?.cancel()
        scheduledBodyBackfillTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            await self?.startScheduledBodyBackfill()
        }
    }

    private func startScheduledBodyBackfill() {
        requestBodyBackfill(isLimited: false)?.isScheduled = true
    }

    private func pauseBodyBackfill() {
        guard let backfill = activeBodyBackfill else { return }
        // Nobody with a limit wants it beyond that.
        if backfill.isScheduled || backfill.callers.values.contains(where: { $0.deadline == nil }) {
            isBodyBackfillPaused = true
        }
        endBodyBackfill()
    }

    private func stopBodyBackfill() {
        scheduledBodyBackfillTask?.cancel()
        scheduledBodyBackfillTask = nil
        endBodyBackfill()
        isBodyBackfillPaused = false
        cancelAbandonedBodyFetches()
    }

    /// Lets everyone waiting for the backfill go, and makes room for another.
    private func endBodyBackfill() {
        guard let backfill = activeBodyBackfill else { return }
        activeBodyBackfill = nil
        bodyBackfillTask?.cancel()
        backfill.callers.values.forEach { $0.end.finish() }
    }

    /// What may be backfilled right now, or `nil` for nothing.
    private func currentBackfillScope() -> BodyCacheQueries.BackfillScope? {
        let environment = currentPrefetchEnvironment()
        guard !environment.shouldSkipPrefetch else { return nil }
        let window = environment.isExpensive
            ? min(configuration.rollingWindowSeconds, Self.cellularBackfillWindowSeconds)
            : configuration.rollingWindowSeconds
        return BodyCacheQueries.BackfillScope(
            receivedAfter: configuration.now().addingTimeInterval(-window).timeIntervalSince1970,
            inboxOnly: environment.isExpensive,
            maxBodyBytes: prefetchMaxBodyBytes
        )
    }

    private static let cellularBackfillWindowSeconds: TimeInterval = 14 * 24 * 60 * 60

    private func runBodyBackfill(id: UUID) async {
        guard let backfill = activeBodyBackfill, backfill.id == id else { return }
        defer {
            if activeBodyBackfill === backfill {
                endBodyBackfill()
            }
        }
        // Emails that didn't end up cached this time (deleted on the server, or failed). Retried when next asked for.
        var skippedIds = Set<String>()
        var consecutiveFailures = 0

        while !Task.isCancelled {
            for (caller, wait) in backfill.callers where wait.deadline.map({ $0 <= .now }) ?? false {
                wait.end.finish()
                backfill.callers[caller] = nil
            }
            guard backfill.isScheduled || !backfill.callers.isEmpty else { return }
            // Checked before every batch, so leaving Wi-Fi or entering Low Power Mode takes effect at once.
            guard let scope = currentBackfillScope() else { return }
            let excludedIds = skippedIds
            let batch = consecutiveFailures >= 2 ? [] : (try? await database.reader.read { db in
                try BodyCacheQueries.nextBackfillBatch(
                    accountId: accountId,
                    scope: scope,
                    excluding: excludedIds,
                    limit: 20,
                    in: db
                )
            }) ?? []
            guard !Task.isCancelled else { return }
            if batch.isEmpty {
                // Nothing may be awaited between this and the end.
                guard backfill.isRequestedAgain else { return }
                backfill.isRequestedAgain = false
                skippedIds = []
                consecutiveFailures = 0
                continue
            }

            do {
                _ = try await fetchEmailBodiesInternal(
                    emailIds: batch,
                    maxBodyValueBytes: scope.maxBodyBytes,
                    priority: .backfill
                )
                consecutiveFailures = 0
            } catch {
                consecutiveFailures += 1
            }
            guard !Task.isCancelled else { return }
            let stillUncached = try? await database.reader.read { db in
                try BodyCacheQueries.uncachedIds(accountId: accountId, among: batch, in: db)
            }
            skippedIds.formUnion(stillUncached ?? Set(batch))
        }
    }

    /// Drops cached bodies of mail that left the rolling window and was downloaded over 30 days ago.
    /// Such mail is downloaded again when it is next scrolled to or opened.
    public func evictOldBodies() async {
        guard !isShutDown else { return }
        let now = configuration.now()
        let receivedBefore = now.addingTimeInterval(-configuration.rollingWindowSeconds).timeIntervalSince1970
        let fetchedBefore = now.addingTimeInterval(-30 * 24 * 60 * 60).timeIntervalSince1970
        _ = try? await database.writer.write { db in
            try BodyCacheQueries.evictBodies(
                accountId: accountId,
                receivedBefore: receivedBefore,
                fetchedBefore: fetchedBefore,
                in: db
            )
        }
    }

    private func currentPrefetchEnvironment() -> PrefetchEnvironmentSnapshot {
        prefetchEnvironmentOverride ?? networkMonitor.currentSnapshot()
    }

    func setPrefetchEnvironmentOverride(_ override: PrefetchEnvironmentSnapshot?) {
        prefetchEnvironmentOverride = override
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
        let tStart = SyncPerfLogger.now()
        _ = try await client.discoverSession()

        let stateBefore = try await database.reader.read { [accountId] db in
            try FetchGuard.stateToken(.thread, accountId: accountId, in: db)
        }
        let tThread = SyncPerfLogger.now()
        let threadResp = try await client.getThreads(accountId: accountId, ids: [threadId])
        let threadGetMs = SyncPerfLogger.elapsedMs(since: tThread)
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
        let totalMs = SyncPerfLogger.elapsedMs(since: tStart)
        SyncPerfLogger.log(
            "[ThreadPerf] SyncEngine.fetchAndCacheThread emails=\(cachedCount) threadGetMs=\(SyncPerfLogger.formatMs(threadGetMs)) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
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
        guard !isShutDown else { throw CancellationError() }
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
        guard !Task.isCancelled, !isShutDown else { return }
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

    // MARK: - Search Indexing

    /// Starts the one loop that indexes mail for search, or has it look again. It looks after every write
    /// that may have left something to index, whoever made it.
    private func startSearchIndexing() {
        searchIndexingWake?.yield()
        guard searchIndexingToken == nil else { return }
        let token = UUID()
        searchIndexingToken = token
        // Holds one wake-up, so that mail marked while a pass is finishing gets another.
        let (woken, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        searchIndexingWake = wake
        let previous = searchIndexingLoop
        searchIndexingLoop = Task.detached(priority: .utility) { [weak self, database, accountId, configuration] in
            await previous?.value
            guard !Task.isCancelled else { return }
            // Reported before `start` returns, if it can't start.
            let failed = Mutex(false)
            let observation = DatabaseRegionObservation(
                tracking: SQLRequest<Row>(sql: "SELECT needsFtsIndex FROM emails")
            ).start(
                in: database.writer,
                onError: { _ in failed.withLock { $0 = true } },
                onChange: { _ in wake.yield() }
            )
            defer { observation.cancel() }
            if failed.withLock({ $0 }) {
                // Lets the next sync start it again.
                await self?.searchIndexingFailed(token)
                return
            }
            wake.yield()
            // Rows that failed, left until the next loop so that they are not retried without end.
            var unindexable: Set<Int64> = []
            for await _ in woken {
                // A wake-up still buffered is delivered even after cancellation.
                guard !Task.isCancelled else { return }
                let waiters = await self?.takeSearchIndexWaiters(for: token) ?? []
                // What isn't one row's fault (the database closing, a full disk) is retried at the next wake.
                _ = try? await FTS5Indexer().indexAllPending(
                    accountId: accountId,
                    batchSize: configuration.ftsBatchSize,
                    now: configuration.now,
                    unindexable: &unindexable,
                    in: database.writer
                )
                waiters.forEach { $0.finish() }
            }
        }
    }

    private func stopSearchIndexing() {
        searchIndexingLoop?.cancel()
        searchIndexingToken = nil
        searchIndexingWake = nil
        searchIndexWaiters.forEach { $0.finish() }
        searchIndexWaiters = []
    }

    private func searchIndexingFailed(_ token: UUID) {
        guard searchIndexingToken == token else { return }
        stopSearchIndexing()
    }

    /// Nothing for a loop that has been replaced, as the waiters are its successor's.
    private func takeSearchIndexWaiters(for token: UUID) -> [AsyncStream<Never>.Continuation] {
        guard searchIndexingToken == token else { return [] }
        defer { searchIndexWaiters = [] }
        return searchIndexWaiters
    }

    /// Returns once what is waiting to be indexed for search has been, or the caller is cancelled, or the
    /// engine's background work is stopped (used during `BGProcessingTask` maintenance). Does nothing on a
    /// stopped engine: a sync or `startListening` has to resume it first.
    public func indexAllPendingSearchEntries() async {
        guard !isStopped, !Task.isCancelled else { return }
        let (indexed, finish) = AsyncStream.makeStream(of: Never.self)
        searchIndexWaiters.append(finish)
        startSearchIndexing()
        for await _ in indexed {}
    }

    // MARK: - Cache Maintenance

    /// Runs LRU eviction on the attachment disk cache if configured.
    public func evictAttachmentCacheIfNeeded() {
        guard !isShutDown else { return }
        attachmentCache?.evictIfNeeded()
    }
}
