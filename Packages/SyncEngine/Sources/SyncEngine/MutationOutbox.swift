import Foundation
import JMAPClient
import Storage
import Synchronization

/// Local-first, idempotent JMAP mutation outbox with optimistic SQLite writes,
/// serialized flushing, crash/Jetsam recovery, state-based Message-ID reconciliation,
/// `id_mappings` client-to-server ID resolution, and anti-flicker rebase support.
public actor MutationOutbox {
    /// Per-launch process identifier embedded in `attemptId` so crash recovery distinguishes
    /// stale rows from prior launches versus live in-flight operations in this process.
    private static let processLaunchId = UUID().uuidString

    /// Active in-flight attempt IDs currently executing inside this process (both `MutationOutbox`
    /// and `ComposeSubmissionManager`). Crash recovery never touches rows whose `attemptId` is live.
    static let liveAttemptIds = Mutex<Set<String>>([])

    static func registerLiveAttemptId() -> String {
        let attemptId = "\(processLaunchId):\(UUID().uuidString)"
        liveAttemptIds.withLock { _ = $0.insert(attemptId) }
        return attemptId
    }

    static func unregisterLiveAttemptId(_ attemptId: String) {
        liveAttemptIds.withLock { _ = $0.remove(attemptId) }
    }

    /// `attemptId` of a `failed` row the user has not been told about yet.
    public static let unreportedFailureMarker = "unreported"
    /// The same, for a send that may or may not have gone out.
    public static let unconfirmedSendMarker = "unconfirmed-send"
    /// Every `attemptId` by which a `failed` row says that the user has yet to be told.
    public static let untoldMarkers = [
        unreportedFailureMarker, unconfirmedSendMarker,
        OutboxFailure.UndoOutcome.canceled.rawValue,
        OutboxFailure.UndoOutcome.alreadySent.rawValue,
        OutboxFailure.UndoOutcome.cancelFailed.rawValue,
    ]

    /// What an error says about the mutation that hit it.
    enum Verdict {
        /// The server never judged the change (offline, cancelled, signed out, rate limited), so it
        /// must never use up retries or fail: that would lose the user's action.
        case unjudged
        /// Server trouble or a garbled answer: retry, but not forever.
        case serverTrouble
        /// The server refused the change.
        case refused
    }

    static func verdict(on error: any Error) -> Verdict {
        guard let error = error as? JMAPError else {
            return error is CancellationError || error is URLError ? .unjudged : .serverTrouble
        }
        func verdict(status: Int) -> Verdict? {
            if status == 408 || status == 429 { return .unjudged }
            return status >= 500 ? .serverTrouble : nil
        }
        switch error {
        case .transportError, .rateLimited, .unauthorized:
            return .unjudged
        case .codingError, .missingMethodResponse:
            // Also a captive portal's HTML page. Counted, so an unreadable answer can't loop forever.
            return .serverTrouble
        case .httpStatus(let code, _):
            return verdict(status: code) ?? .refused
        case .requestProblem(let problem):
            if let verdict = problem.status.flatMap(verdict(status:)) { return verdict }
            // Only the concurrency limits pass by themselves; the same request breaks the others again.
            let passingLimit = problem.type == "urn:ietf:params:jmap:error:limit"
                && ["maxConcurrentRequests", "maxConcurrentUpload"].contains(problem.limit)
            return passingLimit ? .unjudged : .refused
        case .methodError(let method):
            switch method.type {
            case .serverUnavailable, .serverFail, .serverPartialFail: return .serverTrouble
            default: return .refused
            }
        case .setErrors(let notCreated, let notUpdated, let notDestroyed):
            let errors = [notCreated, notUpdated, notDestroyed].flatMap(\.values)
            return !errors.isEmpty && errors.allSatisfy { $0.type == .rateLimit } ? .unjudged : .refused
        default:
            return .refused
        }
    }

    /// Executes a critical SQLite state transition shielded from parent Task cancellation
    /// (e.g., BGTask expiration) so rows are never left wedged in `inFlight`.
    static func runUninterruptible<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try await operation()
        }.value
    }

    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let configuration: SyncEngineConfiguration

    let projector = ThreadSummaryProjector()
    private var isFlushing = false
    var isFlushRequested = false
    /// When flushes take no more rows and nothing is written unasked, if ever, and how often that has been
    /// lifted. A time rather than a flag, so that no timer has to be punctual. One lock, so that a halt
    /// decided before a resume can't land after it.
    private let halt = Mutex<(deadline: ContinuousClock.Instant?, resumptions: Int)>((nil, 0))
    nonisolated var isHaltRequested: Bool { halt.withLock { $0.deadline.map { $0 <= .now } ?? false } }
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set when a flush stops short because trying again at once would be no use.
    var isHeldUp = false
    var didRestore = false
    /// A cancel that wasn't there when the pass began. The pass ends early, for the next to begin with it.
    var isCancelNew = false
    /// Told each time a draft upload's row has left `inFlight`, or will not.
    var uploadWaiters: [CheckedContinuation<Void, Never>] = []
    var settledUploads = 0
    /// Drafts being discarded, whose upload under way must not leave a copy.
    let withdrawnDrafts = Mutex<Set<String>>([])
    private let resumeHandler = Mutex<(@Sendable () -> Void)?>(nil)
    /// By draft, the `LocalDraftRecord.revision` of the snapshot stored last.
    let draftSnapshots = Mutex<[String: UInt64]>([:])
    /// By `EmailAttachmentValue.localFile`, the result of its last upload.
    let uploadedFiles = Mutex<[String: EmailAttachmentValue]>([:])
    /// Drafts being sent or discarded, whose saves are ignored.
    let retiredDrafts = Mutex<Set<String>>([])
    /// By `OutcomeHold`, the rows whose outcome its owner is about to show. Only in memory: if the app ends
    /// before that, the banner says it at the next launch.
    nonisolated let heldRows = Mutex<[UUID: Set<String>]>([:])
    private var heldUpFlushes = 0
    /// Earliest time for an unprompted retry after held up flushes.
    private var notBefore: Date?

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.configuration = configuration
    }

    /// `row` as it is now, or `nil` if it has left the state or attempt it was read in. A write that
    /// follows a network call or another suspension goes through this, inside its transaction: an undo,
    /// a lookup or a failed parent may have taken the row over, and its payload may have changed.
    /// - Parameter states: Others it may have moved to, for what holds in those too.
    static func current(
        _ row: PendingMutationRecord,
        orIn states: [PendingMutationState] = [],
        in db: Database
    ) throws -> PendingMutationRecord? {
        guard let now = try PendingMutationRecord.fetchOne(accountId: row.accountId, id: row.id, in: db),
           now.state == row.state || states.contains(where: { $0.rawValue == now.state }),
           now.attemptId == row.attemptId, now.targetId == row.targetId
        else { return nil }
        return now
    }

    static func submitPayload(accountId: String, mutationId: String, in db: Database) throws -> SubmitEmailPayload? {
        try String.fetchOne(
            db,
            sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND id = ? AND mutationType = ?",
            arguments: [accountId, mutationId, MutationType.submitEmail.rawValue]
        ).flatMap { StorageJSON.decode(SubmitEmailPayload.self, from: $0) }
    }

    // MARK: - Crash / Jetsam Recovery

    /// Transitions stale `inFlight` mutations (from prior crashes, Jetsam kills, or cancelled BGTasks)
    /// to `needsReconcile`, without touching any rows whose `attemptId` is currently live in this process.
    @discardableResult
    public func recoverFromCrash() async throws -> Int {
        let now = configuration.now().timeIntervalSince1970
        return try await database.writer.write { [self] db in
            guard !isHaltRequested else { return 0 }
            // Read here: an attempt may start while this waits to write.
            let activeIds = Self.liveAttemptIds.withLock { $0 }
            let inFlightRows = try PendingMutationRecord.fetchAll(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND state = ?",
                arguments: [accountId, PendingMutationState.inFlight.rawValue]
            )
            var recovered = 0
            for row in inFlightRows {
                if let attemptId = row.attemptId, activeIds.contains(attemptId) {
                    continue
                }
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, nextAttemptAt = NULL, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.needsReconcile.rawValue,
                        now,
                        accountId,
                        row.id,
                    ]
                )
                recovered += 1
            }
            return recovered
        }
    }

    // MARK: - Serialized Flush Loop

    /// Recovers stale `inFlight` rows, reconciles eligible `needsReconcile` mutations,
    /// and flushes eligible `queued` mutations sequentially. Rows touching the same object go out in
    /// the order they were made; see `MutationFootprint`.
    /// A call made while a flush is running returns at once, and that flush makes one more pass, so work
    /// that became due behind it is not left waiting.
    @discardableResult
    public func flush() async throws -> OutboxFlushResult {
        guard !isFlushing else {
            isFlushRequested = true
            return OutboxFlushResult()
        }
        isFlushing = true
        defer {
            isFlushing = false
            let waiters = flushWaiters
            flushWaiters = []
            waiters.forEach { $0.resume() }
        }

        var total = OutboxFlushResult()
        // As of the last pass that could tell.
        var heldUp = false
        var progressed = false
        repeat {
            isFlushRequested = false
            isHeldUp = false
            isCancelNew = false
            didRestore = false
            let pass = try await flushOnce()
            total = OutboxFlushResult(
                processedCount: total.processedCount + pass.processedCount,
                ackedCount: total.ackedCount + pass.ackedCount,
                reconciledCount: total.reconciledCount + pass.reconciledCount,
                retriedCount: total.retriedCount + pass.retriedCount,
                failedCount: total.failedCount + pass.failedCount
            )
            let passProgressed = didRestore || pass.ackedCount + pass.reconciledCount + pass.failedCount > 0
            progressed = progressed || passProgressed
            if isHeldUp || passProgressed {
                heldUp = isHeldUp
            }
        } while isFlushRequested && !isHaltRequested
        if heldUp {
            heldUpFlushes += 1
            let delay = min(
                Self.maxHeldUpDelay,
                configuration.outboxBaseRetryDelay * pow(2.0, Double(min(heldUpFlushes, 16) - 1))
            )
            notBefore = configuration.now().addingTimeInterval(delay)
        } else if progressed {
            resetRetryPacing()
        }
        return total
    }

    var isFlushRunning: Bool { isFlushing }

    /// Returns once no flush is running.
    func waitForFlush() async {
        guard isFlushing else { return }
        await withCheckedContinuation { flushWaiters.append($0) }
    }

    /// How many times `resumeFlushing` has been called.
    nonisolated var resumption: Int {
        halt.withLock { $0.resumptions }
    }

    /// Has flushes finish the request they are on and take nothing more, until `resumeFlushing`.
    /// - Returns: the `resumption` this halt follows.
    @discardableResult
    nonisolated func haltFlush() -> Int {
        halt.withLock {
            $0.deadline = min($0.deadline ?? .now, .now)
            return $0.resumptions
        }
    }

    /// `haltFlush`, unless flushing has been resumed since `resumption`.
    @discardableResult
    nonisolated func haltFlush(ifStill resumption: Int) -> Bool {
        halt.withLock {
            guard $0.resumptions == resumption else { return false }
            $0.deadline = min($0.deadline ?? .now, .now)
            return true
        }
    }

    /// The one end of a halt, and of the pause of uploads that goes with it.
    nonisolated func resumeFlushing() {
        halt.withLock { $0 = (nil, $0.resumptions + 1) }
        resumeHandler.withLock { $0 }?()
    }

    /// Resumes flushing until `deadline`, which halts it by itself.
    /// - Returns: the `resumption` this is, or `nil` if the calling task was cancelled. That is decided in
    ///   the same step, so whoever cancels the task and then resumes is never halted by it.
    nonisolated func resumeFlushing(until deadline: ContinuousClock.Instant) -> Int? {
        let resumption = halt.withLock { halt -> Int? in
            guard !Task.isCancelled else { return nil }
            halt = (deadline, halt.resumptions + 1)
            return halt.resumptions
        }
        if resumption != nil {
            resumeHandler.withLock { $0 }?()
        }
        return resumption
    }

    /// Has `handler` called whenever flushing is resumed.
    nonisolated func onResume(_ handler: @escaping @Sendable () -> Void) {
        resumeHandler.withLock { $0 = handler }
    }

    /// Whether any change has yet to reach the server.
    func hasUnsentChanges() async -> Bool {
        (try? await database.reader.read { [accountId] db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM pending_mutations WHERE accountId = ? AND state IN (?, ?, ?) LIMIT 1",
                arguments: [
                    accountId,
                    PendingMutationState.queued.rawValue,
                    PendingMutationState.inFlight.rawValue,
                    PendingMutationState.needsReconcile.rawValue,
                ]
            ) != nil
        }) ?? false
    }

    // MARK: - Retry Schedule

    private static let maxHeldUpDelay: TimeInterval = 60

    /// Forgets earlier held up flushes, e.g. once the network is back.
    func resetRetryPacing() {
        heldUpFlushes = 0
        notBefore = nil
    }

    /// Seconds until a flush can next make progress, or `nil` when nothing is waiting for one.
    func delayUntilNextAttempt() async throws -> TimeInterval? {
        let (due, held) = try await database.reader.read { [accountId] db -> (Double?, Double?) in
            var footprints: OutboxOrder.Cache = [:]
            let rows = try OutboxOrder.unresolved(accountId: accountId, cache: &footprints, in: db)
            var times = rows.filter { !$0.isHeld }
                .compactMap { row -> Double? in
                    // A blocked row waits for its blocker, which has a time of its own. Patches and
                    // destroys are requeued by reconciliation even when blocked.
                    let canProgress = switch row.state {
                    case .queued: !row.isBlocked
                    case .needsReconcile: !row.isBlocked || row.type?.isIdempotentPatchOrDestroy == true
                    default: false
                    }
                    return canProgress ? row.nextAttemptAt ?? 0 : nil
                }
            // Restores still owed for failed rows.
            if let restore = try Double.fetchOne(
                db,
                sql: "SELECT MIN(nextAttemptAt) FROM pending_mutations WHERE accountId = ? AND state = ?",
                arguments: [accountId, PendingMutationState.failed.rawValue]
            ) {
                times.append(restore)
            }
            let held = rows.filter { $0.isHeld && $0.state == .queued && !$0.isBlocked }.compactMap(\.nextAttemptAt)
            return (times.min(), held.min())
        }
        // Other rows' troubles don't postpone a send being held: it goes out at its time.
        let paced = due.map { max($0, notBefore?.timeIntervalSince1970 ?? 0) }
        guard let next = [paced, held].compactMap({ $0 }).min() else { return nil }
        let delay = max(0, next - configuration.now().timeIntervalSince1970)
        // The running flush may well take care of it.
        return isFlushing ? max(delay, configuration.outboxBaseRetryDelay) : delay
    }

    private func flushOnce() async throws -> OutboxFlushResult {
        let tStart = PerfLogger.now()
        // 0. Recover any stale `inFlight` rows from prior crashes or expired BGTasks.
        let tRecover = PerfLogger.now()
        _ = try? await recoverFromCrash()
        let recoverMs = PerfLogger.elapsedMs(since: tRecover)

        var processedCount = 0
        var ackedCount = 0
        var reconciledCount = 0
        var retriedCount = 0
        var failedCount = 0

        // 1. Reconcile eligible `needsReconcile` rows before dequeuing new work (isolated per row; never throws).
        let tReconcile = PerfLogger.now()
        var footprints: OutboxOrder.Cache = [:]
        let reconcileOutcome = await reconcileAllPending(footprints: &footprints)
        let reconcileMs = PerfLogger.elapsedMs(since: tReconcile)
        reconciledCount += reconcileOutcome.reconciled
        failedCount += reconcileOutcome.failed

        // Failed mutations whose refetch did not get through still show a change that never happened.
        await restoreFailedMutations()

        // 2. Drain eligible `queued` mutations one by one. A lookup that timed out above does not stop
        // this: if the server really is unreachable, the first send here says so.
        let tDrain = PerfLogger.now()
        var serverErrorsInARow = 0
        // A cancelled flush takes no more rows: nothing would get through.
        drain: while !Task.isCancelled, !isHaltRequested, !isCancelNew, let inFlight = try await dequeueNextToInFlight(footprints: &footprints) {
            let attemptId = inFlight.attemptId
            defer {
                if let attemptId {
                    Self.unregisterLiveAttemptId(attemptId)
                }
                if inFlight.mutationType == MutationType.draftSync.rawValue {
                    draftUploadSettled()
                }
            }
            processedCount += 1
            let outcome = await executeInFlightMutation(inFlight)
            switch outcome {
            case .acked:
                ackedCount += 1
                serverErrorsInARow = 0
            case .retrying(let serverAnswered):
                retriedCount += 1
                // Server trouble may be this row's alone, so others still go; but stop when the server is
                // unreachable, or keeps erroring and is probably down.
                serverErrorsInARow += 1
                if !serverAnswered || serverErrorsInARow >= 3 {
                    isHeldUp = true
                    break drain
                }
            case .deferredLocally:
                // Row was deferred to a future `nextAttemptAt` (e.g. local undo hold when maxDelayedSend == 0);
                // keep draining other unrelated queued mutations!
                continue
            case .failed:
                failedCount += 1
            }
        }
        let drainMs = PerfLogger.elapsedMs(since: tDrain)
        let totalMs = PerfLogger.elapsedMs(since: tStart)
        if processedCount > 0 || reconciledCount > 0 {
            PerfLogger.log(
                "[ThreadPerf] MutationOutbox.flush processed=\(processedCount) acked=\(ackedCount) reconciled=\(reconciledCount) retrying=\(retriedCount) failed=\(failedCount) recoverMs=\(PerfLogger.formatMs(recoverMs)) reconcileMs=\(PerfLogger.formatMs(reconcileMs)) drainMs=\(PerfLogger.formatMs(drainMs)) totalMs=\(PerfLogger.formatMs(totalMs))"
            )
        }

        return OutboxFlushResult(
            processedCount: processedCount,
            ackedCount: ackedCount,
            reconciledCount: reconciledCount,
            retriedCount: retriedCount,
            failedCount: failedCount
        )
    }

    // MARK: - Reconciliation of `needsReconcile` Rows

    private func reconcileAllPending(footprints: inout OutboxOrder.Cache) async -> (reconciled: Int, failed: Int) {
        let now = configuration.now().timeIntervalSince1970
        let rows: [PendingMutationRecord]
        do {
            rows = try await database.reader.read { db in
                try PendingMutationRecord.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM pending_mutations
                        WHERE accountId = ?
                          AND state = ?
                          AND (nextAttemptAt IS NULL OR nextAttemptAt <= ?)
                        -- A cancel may have only seconds left.
                        ORDER BY mutationType != ?, COALESCE(nextAttemptAt, 0), rowid
                    """,
                    arguments: [
                        accountId, PendingMutationState.needsReconcile.rawValue, now,
                        MutationType.cancelSubmission.rawValue,
                    ]
                )
            }
        } catch {
            return (0, 0)
        }

        var reconciledCount = 0
        var failedCount = 0
        var unreachable = false

        for row in rows {
            if isHaltRequested || isCancelNew { break }
            // One before it may have settled it: a cancel does its sends.
            guard (try? await database.reader.read({ try Self.current(row, in: $0) })) != nil else { continue }
            guard let type = MutationType(rawValue: row.mutationType) else {
                await markFailedShielded(row, error: "Unknown mutationType \(row.mutationType)")
                failedCount += 1
                continue
            }

            do {
                if type.isIdempotentPatchOrDestroy {
                    // Plain patches & destroys are safely idempotent in JMAP: re-queue preserving backoff.
                    try await requeueDirectly(row)
                    reconciledCount += 1
                    continue
                }

                // One failed request is enough to know; don't try the rest while offline.
                if unreachable { continue }

                // Finishing this before an earlier change to the same object would reorder them.
                if try await isBlocked(row.id, footprints: &footprints) { continue }

                switch type {
                case .mailboxCreate:
                    try await reconcileMailboxCreate(row)
                    reconciledCount += 1
                case .draftSync:
                    try await reconcileDraftSync(row)
                    reconciledCount += 1
                case .submitEmail:
                    try await reconcileSubmitEmail(row)
                    reconciledCount += 1
                case .cancelSubmission:
                    _ = try await carryOut(row)
                    reconciledCount += 1
                default:
                    try await requeueDirectly(row)
                    reconciledCount += 1
                }
            } catch let error as SyncEngineError where type != .cancelSubmission {
                await markFailedShielded(row, error: String(describing: error))
                failedCount += 1
            } catch {
                var verdict = Self.verdict(on: error)
                // A failed lookup says nothing about whether the email went out, so never give up on it.
                // Nor on a discarded draft whose copy may be on the server, or a canceled send still in Scheduled.
                if verdict == .refused {
                    if type == .submitEmail || type == .cancelSubmission {
                        verdict = .serverTrouble
                    } else if await mayOweRemoval(row) {
                        verdict = .serverTrouble
                    }
                }
                if verdict == .refused {
                    // Permanent server/protocol error during reconcile -> isolate poison pill and continue!
                    await markFailedShielded(row, error: String(describing: error))
                    failedCount += 1
                    continue
                }
                if verdict == .unjudged {
                    unreachable = true
                    isHeldUp = true
                }
                let didFail = await recordReconcileTransientFailure(
                    row: row,
                    message: String(describing: error),
                    retryAfter: Self.retryAfter(of: error),
                    countsTowardLimit: verdict == .serverTrouble
                )
                if didFail { failedCount += 1 }
            }
        }
        return (reconciledCount, failedCount)
    }

    private func isBlocked(_ mutationId: String, footprints: inout OutboxOrder.Cache) async throws -> Bool {
        let (isBlocked, decoded) = try await database.reader.read {
            [accountId, footprints] db -> (Bool, OutboxOrder.Cache) in
            var footprints = footprints
            let rows = try OutboxOrder.unresolved(accountId: accountId, cache: &footprints, in: db)
            return (rows.contains { $0.id == mutationId && $0.isBlocked }, footprints)
        }
        footprints = decoded
        return isBlocked
    }

    func isBlocked(_ mutationId: String) async throws -> Bool {
        var footprints: OutboxOrder.Cache = [:]
        return try await isBlocked(mutationId, footprints: &footprints)
    }

    func maxObjectsInGet() async -> Int {
        if let session = await client.currentSession() {
            return max(1, session.maxObjectsInGet)
        }
        return 100
    }

    func fetchEmailsChunked(
        ids: [String],
        properties: [String]
    ) async throws -> (list: [Email], notFound: [String], state: String) {
        guard !ids.isEmpty else { return ([], [], "") }
        let limit = await maxObjectsInGet()
        var list: [Email] = []
        var notFound: [String] = []
        var latestState = ""
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            let resp = try await client.getEmails(accountId: accountId, ids: chunk, properties: properties)
            list.append(contentsOf: resp.list)
            notFound += resp.notFound
            if !resp.state.isEmpty { latestState = resp.state }
        }
        return (list, notFound, latestState)
    }

    func fetchMailboxesChunked(ids: [String]) async throws -> (list: [Mailbox], state: String) {
        guard !ids.isEmpty else { return ([], "") }
        let limit = await maxObjectsInGet()
        var list: [Mailbox] = []
        var latestState = ""
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            let resp = try await client.getMailboxes(accountId: accountId, ids: chunk)
            list.append(contentsOf: resp.list)
            if !resp.state.isEmpty { latestState = resp.state }
        }
        return (list, latestState)
    }

    func fetchSubmissionsChunked(ids: [String]) async throws -> (list: [EmailSubmission], notFound: [String], state: String) {
        guard !ids.isEmpty else { return ([], [], "") }
        let limit = await maxObjectsInGet()
        var list: [EmailSubmission] = []
        var notFound: [String] = []
        var latestState = ""
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            let resp = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
            list.append(contentsOf: resp.list)
            notFound.append(contentsOf: resp.notFound)
            if !resp.state.isEmpty { latestState = resp.state }
        }
        return (list, notFound, latestState)
    }

    func deleteMutationRow(_ row: PendingMutationRecord) async throws {
        try await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                _ = try Self.current(row, in: db)?.delete(db)
            }
        }
    }

    // MARK: - Atomic Dequeue & Execution

    enum ExecutionOutcome {
        case acked
        case retrying(serverAnswered: Bool)
        case deferredLocally
        case failed
    }

    enum LocalDeferralSignal: Error {
        case holdUntil(Date)
        /// Mail changed under every attempt of a destroy, or while a canceled email was looked at.
        case overtaken
    }

    /// Atomically selects the next eligible queued mutation, marks it `inFlight` with `inFlightSince`,
    /// launch-tagged `attemptId`, and snapshots `preRequestState` before any network `await`.
    /// `footprints` saves decoding each payload again within one flush.
    private func dequeueNextToInFlight(
        footprints: inout OutboxOrder.Cache
    ) async throws -> PendingMutationRecord? {
        let now = configuration.now().timeIntervalSince1970
        let attemptId = Self.registerLiveAttemptId()

        do {
            let (chosen, decoded) = try await database.writer.write {
                [accountId, footprints] db -> (PendingMutationRecord?, OutboxOrder.Cache) in
                var footprints = footprints
                // Of the due, unblocked rows, take the one that has waited longest since it was last
                // put off, so a row that keeps timing out can't stay ahead of everything else.
                let next = try OutboxOrder.unresolved(accountId: accountId, cache: &footprints, in: db)
                    .filter { $0.state == .queued && ($0.nextAttemptAt ?? 0) <= now && !$0.isBlocked }
                    .min { ($0.nextAttemptAt ?? 0) < ($1.nextAttemptAt ?? 0) } // first of equals: rowid order
                guard let next,
                      var chosen = try PendingMutationRecord.fetchOne(accountId: accountId, id: next.id, in: db)
                else {
                    return (nil, footprints)
                }

                // Snapshot current sync_states tokens BEFORE any network await.
                let preSnapshot = try MutationType(rawValue: chosen.mutationType).flatMap {
                    try Self.preRequestState(for: $0, accountId: accountId, in: db)
                }

                // Here, as time may have run out while this waited to write.
                guard !isHaltRequested else { return (nil, footprints) }
                chosen.state = PendingMutationState.inFlight.rawValue
                chosen.inFlightSince = now
                chosen.attemptId = attemptId
                chosen.preRequestState = preSnapshot
                chosen.updatedAt = now
                chosen.sentAfter = try Self.lastAckedOrder(accountId: accountId, in: db)

                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = ?, attemptId = ?, preRequestState = ?, updatedAt = ?, sentAfter = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        chosen.state,
                        chosen.inFlightSince,
                        chosen.attemptId,
                        chosen.preRequestState,
                        chosen.updatedAt,
                        chosen.sentAfter,
                        accountId,
                        chosen.id,
                    ]
                )
                return (chosen, footprints)
            }
            footprints = decoded

            if chosen == nil {
                Self.unregisterLiveAttemptId(attemptId)
            }
            return chosen
        } catch {
            Self.unregisterLiveAttemptId(attemptId)
            throw error
        }
    }

    /// The state to ask for changes since, should the answer to the request be lost.
    static func preRequestState(for type: MutationType, accountId: String, in db: Database) throws -> String? {
        func token(_ dataType: SyncDataType) throws -> String? {
            try FetchGuard.stateToken(dataType, accountId: accountId, in: db).flatMap { $0.isEmpty ? nil : $0 }
        }
        guard type == .submitEmail else { return try token(type.syncDataType) }
        var states: [String: String] = [:]
        for dataType in [SyncDataType.email, .emailSubmission] {
            states[dataType.rawValue] = try token(dataType)
        }
        return PreRequestStateSnapshot(states).encodeToString()
    }

    private func executeInFlightMutation(_ row: PendingMutationRecord) async -> ExecutionOutcome {
        guard let type = MutationType(rawValue: row.mutationType) else {
            await markFailedShielded(row, error: "Unknown mutationType: \(row.mutationType)")
            return .failed
        }

        do {
            try await requireDependency(of: row)
            switch type {
            case .emailPatch:
                try await executeEmailPatch(row)
            case .emailDestroy:
                try await executeEmailDestroy(row)
            case .mailboxCreate:
                try await executeMailboxCreate(row)
            case .mailboxUpdate:
                try await executeMailboxUpdate(row)
            case .mailboxDestroy:
                try await executeMailboxDestroy(row)
            case .draftSync:
                try await executeDraftSync(row)
            case .submitEmail:
                try await executeSubmitEmail(row)
            case .cancelSubmission:
                _ = try await carryOut(row)
            }
            return .acked
        } catch LocalDeferralSignal.overtaken {
            // The server is fine and other rows can go, so this one alone backs off.
            await postponeOvertaken(row)
            return .deferredLocally
        } catch LocalDeferralSignal.holdUntil(let resumeAt) {
            // Drops it instead if the user undid it while this was being prepared.
            try? await requeueUnsentSubmit(row, serverEmailId: nil, notBefore: resumeAt)
            return .deferredLocally
        } catch let error as SyncEngineError {
            // Permanent local/capability/payload errors (e.g. invalidOperation, delayedSendNotSupported):
            // isolate immediately as `.failed` so they never wedge the outbox queue!
            var isSenderUnavailable = false
            if case .senderUnavailable = error { isSenderUnavailable = true }
            await markFailedShielded(
                row, error: String(describing: error), isSenderUnavailable: isSenderUnavailable
            )
            return .failed
        } catch {
            return await handleExecutionError(error, row: row, type: type)
        }
    }

    /// A row is only chosen with its dependency unmapped when nothing is left to create it.
    private func requireDependency(of row: PendingMutationRecord) async throws {
        guard let dependency = row.dependsOnClientId, !dependency.isEmpty else { return }
        let isMapped = try await database.reader.read { [accountId] db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM id_mappings WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, dependency]
            ) != nil
        }
        if !isMapped {
            throw SyncEngineError.invalidOperation("Depends on \(dependency), which was never created")
        }
    }

    func isCannotCalculateChanges(_ error: JMAPError) -> Bool {
        if case .methodError(let methodError) = error {
            return methodError.type == .cannotCalculateChanges
        }
        return false
    }
}
