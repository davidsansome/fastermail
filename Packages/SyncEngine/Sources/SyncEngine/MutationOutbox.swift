import Foundation
import JMAPClient
import Storage
import Synchronization

/// Outcome of attempting to cancel a `submitEmail` mutation in the outbox.
enum SubmissionCancelPreparation: Sendable {
    case canceledQueued
    case markedCancelRequested
    /// The server has it: `cancel` is begun, for `requestCancel`.
    case accepted(cancel: PendingMutationRecord)
    case unconfirmed
    case notFoundOrFinal
}

/// Local-first, idempotent JMAP mutation outbox with optimistic SQLite writes,
/// serialized flushing, crash/Jetsam recovery, state-based Message-ID reconciliation,
/// `id_mappings` client-to-server ID resolution, and anti-flicker rebase support.
public actor MutationOutbox {
    /// Per-launch process identifier embedded in `attemptId` so crash recovery distinguishes
    /// stale rows from prior launches versus live in-flight operations in this process.
    private static let processLaunchId = UUID().uuidString

    /// Active in-flight attempt IDs currently executing inside this process (both `MutationOutbox`
    /// and `ComposeSubmissionManager`). Crash recovery never touches rows whose `attemptId` is live.
    private static let liveAttemptIds = Mutex<Set<String>>([])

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

    private let projector = ThreadSummaryProjector()
    private var isFlushing = false
    private var isFlushRequested = false
    /// When flushes take no more rows and nothing is written unasked, if ever, and how often that has been
    /// lifted. A time rather than a flag, so that no timer has to be punctual. One lock, so that a halt
    /// decided before a resume can't land after it.
    private let halt = Mutex<(deadline: ContinuousClock.Instant?, resumptions: Int)>((nil, 0))
    nonisolated var isHaltRequested: Bool { halt.withLock { $0.deadline.map { $0 <= .now } ?? false } }
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set when a flush stops short because trying again at once would be no use.
    private var isHeldUp = false
    private var didRestore = false
    /// A cancel that wasn't there when the pass began. The pass ends early, for the next to begin with it.
    private var isCancelNew = false
    /// Told each time a draft upload's row has left `inFlight`, or will not.
    private var uploadWaiters: [CheckedContinuation<Void, Never>] = []
    private var settledUploads = 0
    /// Drafts being discarded, whose upload under way must not leave a copy.
    private let withdrawnDrafts = Mutex<Set<String>>([])
    private let resumeHandler = Mutex<(@Sendable () -> Void)?>(nil)
    /// By draft, the `LocalDraftRecord.revision` of the snapshot stored last.
    let draftSnapshots = Mutex<[String: UInt64]>([:])
    /// By `EmailAttachmentValue.localFile`, the result of its last upload.
    let uploadedFiles = Mutex<[String: EmailAttachmentValue]>([:])
    /// Drafts being sent or discarded, whose saves are ignored.
    private let retiredDrafts = Mutex<Set<String>>([])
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

    // MARK: - Optimistic Local Email Mutations

    /// Marks emails read (`$seen: true`) or unread (`$seen: null`).
    @discardableResult
    public func markRead(emailIds: [String], isRead: Bool) async throws -> PendingMutationRecord? {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.seen, present: isRead)
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch)
    }

    /// Marks emails in a thread read or unread, patching ONLY messages whose current `$seen`
    /// keyword actually differs from `isRead`. Returns `nil` with zero SQLite writes when no
    /// messages need updating.
    @discardableResult
    public func markThreadRead(threadId: String, isRead: Bool) async throws -> PendingMutationRecord? {
        let t0 = SyncPerfLogger.now()
        let tFetch = SyncPerfLogger.now()
        let (targetIds, totalInThread) = try fetchThreadEmailIdsNeedingReadState(threadId: threadId, isRead: isRead)
        let fetchIdsMs = SyncPerfLogger.elapsedMs(since: tFetch)
        guard !targetIds.isEmpty else {
            SyncPerfLogger.log(
                "[ThreadPerf] MutationOutbox.markThreadRead isRead=\(isRead) totalInThread=\(totalInThread) changed=0 fetchIdsMs=\(SyncPerfLogger.formatMs(fetchIdsMs)) enqueueMs=0.00 totalMs=\(SyncPerfLogger.formatMs(SyncPerfLogger.elapsedMs(since: t0)))"
            )
            return nil
        }
        let tEnqueue = SyncPerfLogger.now()
        let result = try await markRead(emailIds: targetIds, isRead: isRead)
        let enqueueMs = SyncPerfLogger.elapsedMs(since: tEnqueue)
        let totalMs = SyncPerfLogger.elapsedMs(since: t0)
        SyncPerfLogger.log(
            "[ThreadPerf] MutationOutbox.markThreadRead isRead=\(isRead) totalInThread=\(totalInThread) changed=\(targetIds.count) fetchIdsMs=\(SyncPerfLogger.formatMs(fetchIdsMs)) enqueueMs=\(SyncPerfLogger.formatMs(enqueueMs)) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
        )
        return result
    }

    /// Pins (`$flagged: true`) or unpins (`$flagged: null`) emails.
    @discardableResult
    public func setPinned(emailIds: [String], isPinned: Bool) async throws -> PendingMutationRecord? {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.flagged, present: isPinned)
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch)
    }

    /// Pins or unpins all emails in a thread.
    @discardableResult
    public func setThreadPinned(threadId: String, isPinned: Bool) async throws -> PendingMutationRecord? {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await setPinned(emailIds: emailIds, isPinned: isPinned)
    }

    /// Archives emails: removes `inbox` mailbox via patch path, and adds `archive` role mailbox
    /// whenever removing `inbox` would leave an email with zero mailboxes (JMAP at-least-one-mailbox rule).
    @discardableResult
    public func archive(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            guard let inboxId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.inbox)
            }
            let archiveId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.archive, in: db)

            var needsArchiveIds: [String] = []
            var removeInboxOnlyIds: [String] = []

            for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
                let remaining = email.mailboxIds.subtracting([inboxId])
                if remaining.isEmpty {
                    guard archiveId != nil else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    needsArchiveIds.append(email.id)
                } else {
                    removeInboxOnlyIds.append(email.id)
                }
            }

            var records: [PendingMutationRecord] = []
            var affectedThreads = Set<String>()

            if !needsArchiveIds.isEmpty, let archiveId {
                var patch = PatchObject()
                patch.setMailbox(inboxId, included: false)
                patch.setMailbox(archiveId, included: true)
                let (rec, threads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: needsArchiveIds,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(rec)
                affectedThreads.formUnion(threads)
            }

            if !removeInboxOnlyIds.isEmpty {
                var patch = PatchObject()
                patch.setMailbox(inboxId, included: false)
                let (rec, threads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: removeInboxOnlyIds,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(rec)
                affectedThreads.formUnion(threads)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Archives all emails in a thread.
    @discardableResult
    public func archiveThread(threadId: String) async throws -> [PendingMutationRecord] {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await archive(emailIds: emailIds)
    }

    /// Moves emails to Trash using strictly patch paths (`mailboxIds/<old>: null`, `mailboxIds/<trash>: true`).
    @discardableResult
    public func moveToTrash(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let trashId = try await database.reader.read { db -> String in
            guard let id = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.trash, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.trash)
            }
            return id
        }
        return try await moveToMailbox(emailIds: emailIds, toMailboxId: trashId, fromMailboxId: nil)
    }

    /// Moves all emails in a thread to Trash.
    @discardableResult
    public func moveThreadToTrash(threadId: String) async throws -> [PendingMutationRecord] {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await moveToTrash(emailIds: emailIds)
    }

    /// Permanently deletes emails locally and enqueues `Email/set destroy`.
    @discardableResult
    public func deletePermanently(emailIds: [String], from source: DeletionSource) async throws -> PendingMutationRecord? {
        let uniqueIds = Array(Set(emailIds)).sorted()
        guard !uniqueIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { [accountId, projector] db in
            try Self.applyAndInsertEmailDestroy(
                accountId: accountId, emailIds: uniqueIds, from: source, now: now, projector: projector, in: db
            )
        }
    }

    @discardableResult
    static func applyAndInsertEmailDestroy(
        accountId: String,
        emailIds: [String],
        from source: DeletionSource,
        now: Date,
        projector: ThreadSummaryProjector,
        in db: Database
    ) throws -> PendingMutationRecord {
        let sources: Set<String> = switch source {
        case .mailbox(let mailboxId): [mailboxId]
        case .trashAndSpam: try discardMailboxIds(accountId: accountId, roles: binRoles, in: db)
        case .drafts: try discardMailboxIds(accountId: accountId, roles: [draftsRole], in: db)
        }
        let resolvedIds = try resolveMappedIds(accountId: accountId, entityType: .email, ids: emailIds, in: db)

        let record = PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.emailDestroy.rawValue,
            targetId: emailIds.count == 1 ? emailIds[0] : nil,
            payloadJson: StorageJSON.encode(
                EmailDestroyPayload(emailIds: emailIds, fromMailboxIds: sources.sorted())
            ),
            state: .queued,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
        try MailboxCounts.remember(accountId: accountId, mutationId: record.id, emailIds: resolvedIds, in: db)
        // Whoever deletes it need not hear that it wasn't sent.
        try db.execute(
            sql: "DELETE FROM pending_mutations WHERE \(failedSends)",
            arguments: [accountId, StorageJSON.encode(resolvedIds)]
        )
        let affectedThreads = try applyDestroyLocally(accountId: accountId, ids: resolvedIds, from: sources, in: db)
        if !affectedThreads.isEmpty {
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }

        try record.insert(db)
        return record
    }

    /// The failed sends of drafts here, or of emails on the server (`recordConfirmedCancel`). Takes the account and
    /// their IDs.
    static let failedSends = """
        accountId = ? AND mutationType = 'submitEmail' AND state = 'failed'
            AND targetId IN (SELECT value FROM json_each(?))
        """

    /// Queues the removal of server copies of a draft that `replacement` has taken over from, in the write
    /// that records it, so that each is checked like any permanent deletion. Once per copy. Stored copies
    /// still only in Drafts go from here at once.
    /// Call before the draft's row is changed: the copy it names is one of those replaced.
    /// - Returns: whether anything was queued.
    @discardableResult
    static func queueRemovalOfReplacedDrafts(
        of localDraftId: String?,
        alsoAt previousId: String? = nil,
        replacedBy replacement: String?,
        accountId: String,
        now: Double,
        in db: Database
    ) throws -> Bool {
        let storedId = try String.fetchOne(
            db,
            sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
            arguments: [accountId, localDraftId]
        )
        var replaced = Set(try resolveMappedIds(
            accountId: accountId, entityType: .email, ids: [storedId, previousId].compactMap { $0 }, in: db
        ))
        replaced.remove("")
        if let replacement {
            replaced.remove(replacement)
        }
        guard !replaced.isEmpty else { return false }
        if let replacement {
            try db.execute(
                sql: "UPDATE pending_mutations SET targetId = ? WHERE \(failedSends)",
                arguments: [replacement, accountId, StorageJSON.encode(replaced.sorted())]
            )
        }
        for json in try String.fetchAll(
            db,
            sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state <> ?",
            arguments: [accountId, MutationType.emailDestroy.rawValue, PendingMutationState.failed.rawValue]
        ) {
            replaced.subtract(StorageJSON.decode(EmailDestroyPayload.self, from: json)?.emailIds ?? [])
        }
        guard !replaced.isEmpty else { return false }
        try applyAndInsertEmailDestroy(
            accountId: accountId, emailIds: replaced.sorted(), from: .drafts,
            now: Date(timeIntervalSince1970: now), projector: ThreadSummaryProjector(), in: db
        )
        return true
    }

    private static let binRoles = [StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
    private static let draftsRole = StorageConstants.MailboxRole.drafts

    private static func discardMailboxIds(accountId: String, roles: [String], in db: Database) throws -> Set<String> {
        Set(try roles.compactMap { try mailboxId(accountId: accountId, role: $0, in: db) })
    }

    /// Where a destroy row's mail is being deleted from, also for rows that don't say.
    private static func destroySources(
        _ payload: EmailDestroyPayload, targetId: String?, accountId: String, in db: Database
    ) throws -> Set<String> {
        if let from = payload.fromMailboxIds { return Set(from) }
        // Older "empty" rows name their mailbox in `targetId`. An email's ID may equal some other
        // mailbox's, so only Trash and Spam count.
        if let targetId, try discardMailboxIds(accountId: accountId, roles: binRoles, in: db).contains(targetId) {
            return [targetId]
        }
        return try discardMailboxIds(accountId: accountId, roles: binRoles + [draftsRole], in: db)
    }

    /// The local half of a destroy (`FlagChange.leave`), returning the threads of the stored emails.
    private static func applyDestroyLocally(
        accountId: String, ids: [String], from sources: Set<String>, in db: Database
    ) throws -> Set<String> {
        try applyLocally([(.leave(sources), ids)], accountId: accountId, in: db)
    }

    /// Reports emails as spam: moves to `junk` role mailbox, sets `$junk: true`, clears `$notjunk`.
    @discardableResult
    public func reportSpam(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            guard let junkId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.junk, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.junk)
            }

            var records: [PendingMutationRecord] = []
            var affectedThreads = Set<String>()

            // Group emails with identical patch sets for compact batching.
            var grouped: [PatchObject: [String]] = [:]
            for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
                var patch = PatchObject()
                for existingMb in email.mailboxIds where existingMb != junkId {
                    patch.setMailbox(existingMb, included: false)
                }
                patch.setMailbox(junkId, included: true)
                patch.setKeyword(EmailKeyword.junk, present: true)
                patch.setKeyword(EmailKeyword.notJunk, present: false)
                grouped[patch, default: []].append(email.id)
            }

            for (patch, ids) in grouped {
                let (record, threads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: ids,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(record)
                affectedThreads.formUnion(threads)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Marks emails as not spam: moves from `junk` to `inbox`, sets `$notjunk: true`, clears `$junk`.
    @discardableResult
    public func markNotSpam(emailIds: [String]) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { db in
            guard let inboxId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.inbox)
            }
            let junkId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.junk, in: db)

            var patch = PatchObject()
            if let junkId {
                patch.setMailbox(junkId, included: false)
            }
            patch.setMailbox(inboxId, included: true)
            patch.setKeyword(EmailKeyword.notJunk, present: true)
            patch.setKeyword(EmailKeyword.junk, present: false)

            let (record, affectedThreads) = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: emailIds,
                patch: patch,
                dependsOnClientId: nil,
                now: now,
                in: db
            )
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return record
        }
    }

    /// Adds a mailbox/label to emails using patch path `mailboxIds/<mailboxId>: true`.
    @discardableResult
    public func addLabel(emailIds: [String], mailboxId: String) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty else { return nil }
        var patch = PatchObject()
        patch.setMailbox(mailboxId, included: true)
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch, dependsOnClientId: dependsOn)
    }

    /// Removes a mailbox/label from emails using patch paths.
    /// Enforces JMAP's at-least-one-mailbox invariant: if removing `mailboxId` would leave an email
    /// with zero mailboxes, atomically adds the `archive` role mailbox in the same patch.
    @discardableResult
    public func removeLabel(emailIds: [String], mailboxId: String) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            let archiveId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.archive, in: db)

            var needsArchiveIds: [String] = []
            var simpleRemoveIds: [String] = []

            for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
                let remaining = email.mailboxIds.subtracting([mailboxId])
                if remaining.isEmpty {
                    guard let archiveId, archiveId != mailboxId else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    needsArchiveIds.append(email.id)
                } else {
                    simpleRemoveIds.append(email.id)
                }
            }

            let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil
            var records: [PendingMutationRecord] = []
            var affectedThreads = Set<String>()

            if !needsArchiveIds.isEmpty, let archiveId {
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                patch.setMailbox(archiveId, included: true)
                let (rec, threads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: needsArchiveIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(rec)
                affectedThreads.formUnion(threads)
            }

            if !simpleRemoveIds.isEmpty {
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                let (rec, threads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: simpleRemoveIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(rec)
                affectedThreads.formUnion(threads)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Moves emails to `toMailboxId` using individual `mailboxIds/<id>` patch paths (never full-object replacement).
    /// When `fromMailboxId` is nil, removes all current mailboxes other than `toMailboxId`.
    @discardableResult
    public func moveToMailbox(
        emailIds: [String],
        toMailboxId: String,
        fromMailboxId: String? = nil
    ) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            let dependsOn = Self.isClientGeneratedId(toMailboxId) ? toMailboxId : nil

            if let fromMailboxId {
                var patch = PatchObject()
                if fromMailboxId != toMailboxId {
                    patch.setMailbox(fromMailboxId, included: false)
                }
                patch.setMailbox(toMailboxId, included: true)
                let (record, affectedThreads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: emailIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
                return [record]
            }

            var grouped: [PatchObject: [String]] = [:]
            var affectedThreads = Set<String>()

            for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
                var patch = PatchObject()
                for currentMb in email.mailboxIds where currentMb != toMailboxId {
                    patch.setMailbox(currentMb, included: false)
                }
                patch.setMailbox(toMailboxId, included: true)
                grouped[patch, default: []].append(email.id)
            }

            var records: [PendingMutationRecord] = []
            for (patch, ids) in grouped {
                let (record, threads) = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: ids,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(record)
                affectedThreads.formUnion(threads)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Empties a `trash` or `junk` mailbox by permanently destroying all emails inside it in batches.
    @discardableResult
    public func emptyMailbox(role: String) async throws -> [PendingMutationRecord] {
        let lowerRole = role.lowercased()
        guard lowerRole == StorageConstants.MailboxRole.trash || lowerRole == StorageConstants.MailboxRole.junk else {
            throw SyncEngineError.emptyMailboxForbidden(role)
        }
        let mailboxId = try await database.reader.read { db -> String in
            guard let id = try Self.mailboxId(accountId: accountId, role: lowerRole, in: db) else {
                throw SyncEngineError.mailboxNotFound(lowerRole)
            }
            return id
        }
        return try await emptyMailbox(mailboxId: mailboxId)
    }

    /// Empties the specified mailbox after verifying its role is `trash` or `junk`.
    /// The stored mail leaves the list at once. Then the server is asked (best effort) for the rest, so that
    /// mail older than the stored window is purged too. Nothing is destroyed without the check in
    /// `executeEmailDestroy`.
    @discardableResult
    public func emptyMailbox(mailboxId: String) async throws -> [PendingMutationRecord] {
        let now = configuration.now()

        let (localIds, held) = try await database.writer.write { db -> ([String], [PendingMutationRecord]) in
            guard let mailbox = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, mailboxId]
            ) else {
                throw SyncEngineError.mailboxNotFound(mailboxId)
            }
            guard mailbox.isTrashOrJunk else {
                throw SyncEngineError.emptyMailboxForbidden(mailbox.role ?? mailbox.name)
            }
            let ids = try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, mailboxId]
            )
            // Held while the server is asked: destroying meanwhile would shift the pages of its answer.
            // The hold is renewed with each page, and runs out by itself if the app dies here.
            let records = try Self.insertEmptyRows(
                accountId: accountId, mailboxId: mailboxId, ids: ids, now: now,
                notBefore: now.addingTimeInterval(Self.emptyHold), projector: projector, in: db
            )
            return (ids, records)
        }

        let listed = try? await listServerEmails(inMailbox: mailboxId, before: now) {
            await self.renewHold(of: held)
        }
        let serverIds = listed?.ids ?? []

        return try await database.writer.write { db in
            let known = Set(localIds).union(try Self.idsBeingRemoved(from: mailboxId, accountId: accountId, in: db))
            let records = try Self.insertEmptyRows(
                accountId: accountId, mailboxId: mailboxId, ids: serverIds.filter { !known.contains($0) },
                now: now, notBefore: nil, isServerOnly: true, projector: projector, in: db
            )
            for record in held {
                try db.execute(
                    sql: "UPDATE pending_mutations SET nextAttemptAt = NULL WHERE accountId = ? AND id = ? AND state = ?",
                    arguments: [accountId, record.id, PendingMutationState.queued.rawValue]
                )
            }
            // Only if all of it was listed is all of it to go.
            if listed?.isAll == true {
                for record in held + records {
                    try MailboxCounts.markEmptying(accountId: accountId, mailboxId: mailboxId, mutationId: record.id, in: db)
                }
            }
            return held + records
        }
    }

    private static func insertEmptyRows(
        accountId: String,
        mailboxId: String,
        ids: [String],
        now: Date,
        notBefore: Date?,
        isServerOnly: Bool = false,
        projector: ThreadSummaryProjector,
        in db: Database
    ) throws -> [PendingMutationRecord] {
        guard !ids.isEmpty else { return [] }
        var affectedThreads = Set<String>()
        let records = try JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: 250).map { chunk in
            var payload = EmailDestroyPayload(emailIds: chunk, fromMailboxIds: [mailboxId])
            payload.isServerOnly = isServerOnly ? true : nil
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.emailDestroy.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                state: .queued,
                nextAttemptAt: notBefore?.timeIntervalSince1970,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            try MailboxCounts.remember(accountId: accountId, mutationId: record.id, emailIds: chunk, in: db)
            affectedThreads.formUnion(
                try applyDestroyLocally(accountId: accountId, ids: chunk, from: [mailboxId], in: db)
            )
            return record
        }
        if !affectedThreads.isEmpty {
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
        return records
    }

    /// Longer than one request can take.
    private static let emptyHold: TimeInterval = 120

    private func renewHold(of rows: [PendingMutationRecord]) async {
        let until = configuration.now().addingTimeInterval(Self.emptyHold).timeIntervalSince1970
        try? await database.writer.write { [accountId] db in
            for row in rows {
                try db.execute(
                    sql: "UPDATE pending_mutations SET nextAttemptAt = ? WHERE accountId = ? AND id = ? AND state = ?",
                    arguments: [until, accountId, row.id, PendingMutationState.queued.rawValue]
                )
            }
        }
    }

    /// Mail that changes not yet sent take out of `mailboxId`. They win over what the server lists.
    private static func idsBeingRemoved(from mailboxId: String, accountId: String, in db: Database) throws -> Set<String> {
        let payloads = try String.fetchAll(
            db,
            sql: """
                SELECT payloadJson FROM pending_mutations
                WHERE accountId = ? AND mutationType = ? AND state IN (?, ?, ?, ?)
                ORDER BY rowid
            """,
            arguments: [
                accountId,
                MutationType.emailPatch.rawValue,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
                PendingMutationState.acked.rawValue,
            ]
        )
        var removed = Set<String>()
        for json in payloads {
            guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: json),
                  let value = try resolvePatchObjectMailboxIds(accountId: accountId, patches: payload.patches, in: db)
                      .patches["mailboxIds/\(mailboxId)"]
            else { continue }
            let ids = try resolveMappedIds(accountId: accountId, entityType: .email, ids: payload.emailIds, in: db)
            if value == .bool(true) {
                removed.subtract(ids)
            } else {
                removed.formUnion(ids)
            }
        }
        return removed
    }

    /// The server's mail in `mailboxId`, without what got there after the user asked, at `before`: mail received
    /// since, and older mail moved there while the pages were asked for. `isAll` is `false` if mail may have
    /// been left out for that.
    private func listServerEmails(
        inMailbox mailboxId: String,
        before: Date,
        beforeEachPage: () async -> Void
    ) async throws -> (ids: [String], isAll: Bool) {
        func query(after anchor: String?) -> EmailQueryRequest {
            EmailQueryRequest(
                accountId: accountId,
                filter: .condition(EmailFilterCondition(inMailbox: mailboxId, before: before)),
                sort: [Comparator(property: "receivedAt", isAscending: false)],
                position: anchor == nil ? 0 : nil,
                anchor: anchor,
                anchorOffset: anchor == nil ? nil : 1,
                limit: max(50, configuration.bootstrapQueryPageSize),
                calculateTotal: true
            )
        }
        func request(after anchor: String?, withState: Bool) async throws -> (page: QueryResponse, state: String?) {
            await beforeEachPage()
            var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
            let stateCall = withState ? builder.addRaw(method: "Email/get", arguments: [
                "accountId": .string(accountId), "ids": .array([]), "properties": .array([.string(EmailProperty.id)]),
            ]) : nil
            let queryCall = try builder.add(method: "Email/query", arguments: query(after: anchor))
            let response = try await client.execute(builder.build())
            return (
                try response.decodeResponse(QueryResponse.self, forCallId: queryCall),
                try stateCall.map { try response.decodeResponse(GetResponse<Email>.self, forCallId: $0).state }
            )
        }

        // The state is read ahead of the first page, to ask later what has changed since.
        let (first, state) = try await request(after: nil, withState: true)
        let listing = try await QueryListing.complete(startingWith: first) { anchor in
            try await request(after: anchor, withState: false).page
        }
        guard !listing.isUnchanged, let state else { return (listing.ids, true) }

        // What was on the first page was there when the user asked. Of the rest, anything changed since may
        // have been moved there since.
        let changes = try await collectAllChanges(for: .email, sinceState: state)
        let suspects = Set(changes.created + changes.updated).subtracting(first.ids)
        let ids = listing.ids.filter { !suspects.contains($0) }
        return (ids, ids.count == listing.ids.count)
    }

    /// Enqueues a custom patch-path mutation on one or more emails (e.g., scheduled-send finalized move).
    @discardableResult
    public func enqueueEmailPatch(
        emailIds: [String],
        patch: PatchObject,
        dependsOnClientId: String? = nil
    ) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty, !patch.isEmpty else { return nil }
        let now = configuration.now()
        let t0 = SyncPerfLogger.now()

        let outcome = try await database.writer.write { db -> (record: PendingMutationRecord, applyMs: Double, projectorMs: Double) in
            let tApply = SyncPerfLogger.now()
            let (record, affectedThreads) = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: emailIds,
                patch: patch,
                dependsOnClientId: dependsOnClientId,
                now: now,
                in: db
            )
            let applyMs = SyncPerfLogger.elapsedMs(since: tApply)

            let tProj = SyncPerfLogger.now()
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            let projectorMs = SyncPerfLogger.elapsedMs(since: tProj)
            return (record, applyMs, projectorMs)
        }
        let totalMs = SyncPerfLogger.elapsedMs(since: t0)
        SyncPerfLogger.log(
            "[ThreadPerf] MutationOutbox.enqueueEmailPatch emails=\(emailIds.count) patchKeys=\(patch.patches.count) applyMs=\(SyncPerfLogger.formatMs(outcome.applyMs)) projectorMs=\(SyncPerfLogger.formatMs(outcome.projectorMs)) totalWriteMs=\(SyncPerfLogger.formatMs(totalMs))"
        )
        return outcome.record
    }

    // MARK: - Optimistic Local Mailbox Mutations

    /// Creates a new mailbox/label optimistically with a client-generated ID and enqueues `Mailbox/set create`.
    public func createMailbox(
        name: String,
        parentId: String? = nil,
        sortOrder: Int = 0,
        localColor: String? = nil,
        sidebarVisibility: SidebarVisibility = .alwaysShow
    ) async throws -> (mailbox: MailboxRecord, mutation: PendingMutationRecord) {
        let clientId = Self.makeClientId(prefix: "mb")
        let now = configuration.now()
        let dependsOn = parentId.flatMap { Self.isClientGeneratedId($0) ? $0 : nil }

        return try await database.writer.write { db in
            let mailbox = MailboxRecord(
                accountId: accountId,
                id: clientId,
                name: name,
                parentId: parentId,
                role: nil,
                sortOrder: sortOrder,
                localColor: localColor,
                isSubscribed: true,
                sidebarVisibility: sidebarVisibility
            )
            try mailbox.insert(db)

            let payload = MailboxCreatePayload(
                clientId: clientId,
                name: name,
                parentId: parentId,
                sortOrder: sortOrder,
                localColor: localColor,
                isSubscribed: true,
                sidebarVisibility: sidebarVisibility
            )
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxCreate.rawValue,
                targetId: clientId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: dependsOn,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return (mailbox, mutation)
        }
    }

    /// Renames a mailbox/label optimistically and enqueues `Mailbox/set update`.
    @discardableResult
    public func renameMailbox(mailboxId: String, newName: String) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil

        return try await database.writer.write { db in
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            try db.execute(
                sql: "UPDATE mailboxes SET name = ? WHERE accountId = ? AND id = ?",
                arguments: [newName, accountId, resolvedId]
            )

            let patch = PatchObject.mailboxUpdate(name: newName)
            let payload = MailboxUpdatePayload(mailboxId: mailboxId, patches: patch.patches)
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxUpdate.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: resolvedId == mailboxId ? dependsOn : nil,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return mutation
        }
    }

    /// Updates a mailbox's parent optimistically and enqueues `Mailbox/set update`.
    @discardableResult
    public func updateMailboxParent(mailboxId: String, parentId: String?) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn: String?
        if Self.isClientGeneratedId(mailboxId) {
            dependsOn = mailboxId
        } else if let parentId, Self.isClientGeneratedId(parentId) {
            dependsOn = parentId
        } else {
            dependsOn = nil
        }

        return try await database.writer.write { db in
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            let resolvedParent = try parentId.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: $0, in: db)
            }
            try db.execute(
                sql: "UPDATE mailboxes SET parentId = ? WHERE accountId = ? AND id = ?",
                arguments: [resolvedParent, accountId, resolvedId]
            )

            let patch = PatchObject.mailboxUpdate(parentId: .some(parentId))
            let payload = MailboxUpdatePayload(mailboxId: mailboxId, patches: patch.patches)
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxUpdate.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: dependsOn,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return mutation
        }
    }

    /// Deletes a mailbox/label optimistically and enqueues `Mailbox/set destroy`.
    @discardableResult
    public func deleteMailbox(mailboxId: String, onDestroyRemoveEmails: Bool = false) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil

        return try await database.writer.write { [projector] db in
            let binsBefore = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, resolvedId]
            )
            // Another client may have made it Trash or Spam.
            try projector.recompute(
                accountId: accountId,
                threadIds: ThreadSummaryProjector.threadIds(
                    inBinsChangedSince: binsBefore, accountId: accountId, in: db
                ),
                in: db
            )

            let payload = MailboxDestroyPayload(
                mailboxId: mailboxId,
                onDestroyRemoveEmails: onDestroyRemoveEmails
            )
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxDestroy.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: resolvedId == mailboxId ? dependsOn : nil,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return mutation
        }
    }

    // MARK: - Enqueue Draft Sync & Submit Email Mutations

    // MARK: - Draft Uploads

    nonisolated func setWithdrawn(_ isWithdrawn: Bool, draft localDraftId: String) {
        withdrawnDrafts.withLock {
            if isWithdrawn {
                $0.insert(localDraftId)
            } else {
                $0.remove(localDraftId)
            }
        }
    }

    nonisolated func setRetired(_ isRetired: Bool, draft localDraftId: String) {
        retiredDrafts.withLock {
            if isRetired {
                $0.insert(localDraftId)
            } else {
                $0.remove(localDraftId)
                setWithdrawn(false, draft: localDraftId)
            }
        }
    }

    nonisolated func isRetired(_ localDraftId: String) -> Bool {
        retiredDrafts.withLock { $0.contains(localDraftId) }
    }

    private nonisolated func isWithdrawn(_ localDraftId: String) -> Bool {
        withdrawnDrafts.withLock { $0.contains(localDraftId) }
    }

    /// Returns once no upload of the draft is running: its row is `inFlight` from before the request is
    /// built until the outcome is stored.
    func waitForDraftUpload(_ localDraftId: String) async {
        while true {
            let seen = settledUploads
            let isUploading = (try? await database.reader.read { [accountId] db in
                // Not one left behind by a flush that could not store its outcome.
                let live = Self.liveAttemptIds.withLock { $0 }
                return try Self.unresolvedDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db)
                    .contains { $0.parsedState == .inFlight && $0.attemptId.map(live.contains) == true }
            }) ?? false
            guard isUploading else { return }
            // Unless it settled while being read.
            if seen == settledUploads {
                await withCheckedContinuation { uploadWaiters.append($0) }
            }
        }
    }

    private func draftUploadSettled() {
        settledUploads += 1
        let waiters = uploadWaiters
        uploadWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Whether a discarded draft's upload may have left a copy on the server, which must not be forgotten.
    private func mayOweRemoval(_ row: PendingMutationRecord) async -> Bool {
        guard row.mutationType == MutationType.draftSync.rawValue, let localDraftId = row.targetId else { return false }
        if isWithdrawn(localDraftId) { return true }
        let exists = try? await database.reader.read { [accountId] db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, localDraftId]
            ) != nil
        }
        return exists == false
    }

    /// Enqueues a `submitEmail` mutation (e.g. for offline send or deferred submission),
    /// superseding the uploads of its draft.
    @discardableResult
    public func enqueueSubmitEmail(
        payload: SubmitEmailPayload,
        nextAttemptAt: Date? = nil,
        undo: UndoableSend? = nil,
        hold: OutcomeHold? = nil
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { db in
            if let localDraftId = payload.localDraftId {
                try Self.makeWayForSend(
                    accountId: accountId, localDraftId: localDraftId, instead: hold?.rowIds ?? [], in: db
                )
            }
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.submitEmail.rawValue,
                targetId: payload.localDraftId ?? payload.existingServerEmailId ?? payload.emailCreationId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                state: .queued,
                nextAttemptAt: nextAttemptAt?.timeIntervalSince1970,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            guard undo?.record(mutationId: record.id) != false else { throw SendUndoneError() }
            return record
        }
    }

    /// Undoes a send in one write, going by what its row says: a send not yet requested is deleted and its
    /// draft given back; one that may be out is marked for the outbox to cancel; one the server accepted is
    /// marked too, and its cancel begun and returned for the caller to request at once.
    func cancelOrMarkSubmissionForCancel(
        mutationId: String, hold: OutcomeHold? = nil
    ) async throws -> SubmissionCancelPreparation {
        let date = configuration.now()
        let now = date.timeIntervalSince1970
        let attemptId = Self.registerLiveAttemptId()
        var isAttemptUsed = false
        defer { if !isAttemptUsed { Self.unregisterLiveAttemptId(attemptId) } }
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let (outcome, restored) = try await database.writer.write {
            [accountId] db -> (SubmissionCancelPreparation, String?) in
            guard let row = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND mutationType = ?",
                arguments: [accountId, mutationId, MutationType.submitEmail.rawValue]
            ), var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
                return (.notFoundOrFinal, nil)
            }

            let isUnsent: Bool
            switch row.parsedState {
            case .queued:
                isUnsent = true
            case .inFlight:
                isUnsent = payload.requestStarted != true && !payload.mustNotBeSent
            case .needsReconcile:
                isUnsent = false
            case .acked:
                guard payload.serverSubmissionId != nil else { return (.notFoundOrFinal, nil) }
                isUnsent = false
            case .failed:
                // Not canceled and not known to be unsent: say so again rather than give it back as canceled.
                if payload.isUnconfirmed == true {
                    try db.execute(
                        sql: "UPDATE pending_mutations SET attemptId = ?, updatedAt = ? WHERE accountId = ? AND id = ?",
                        arguments: [Self.unconfirmedSendMarker, now, accountId, mutationId]
                    )
                    return (.unconfirmed, nil)
                }
                if let undone = row.attemptId.flatMap(OutboxFailure.UndoOutcome.init), undone != .canceled {
                    hold?.cover(mutationId)
                    return (.notFoundOrFinal, nil)
                }
                isUnsent = true
            }

            if isUnsent {
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mutationId]
                )
                let restored = try Self.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: payload.existingServerEmailId,
                    idleDelay: idleDelay, now: now, in: db
                )
                return (.canceledQueued, restored)
            }

            payload.cancelRequested = true
            let isAccepted = row.parsedState == .acked
            if isAccepted { hold?.cover(mutationId) }
            // Due at once: the sooner it is looked up, the likelier it can still be stopped.
            try db.execute(
                sql: """
                    UPDATE pending_mutations SET state = ?, payloadJson = ?, nextAttemptAt = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    isAccepted ? PendingMutationState.needsReconcile.rawValue : row.state,
                    StorageJSON.encode(payload), now, accountId, mutationId,
                ]
            )
            // In the same write, so that no flush settles the send behind the caller's back.
            guard let submissionId = payload.serverSubmissionId else { return (.markedCancelRequested, nil) }
            guard isAccepted else {
                try Self.oweCancel(of: submissionId, for: payload, accountId: accountId, now: date, in: db)
                return (.markedCancelRequested, nil)
            }
            return (.accepted(cancel: try Self.beginCancel(
                of: submissionId, send: payload, attemptId: attemptId, accountId: accountId, now: date, in: db
            )), nil)
        }
        if case .accepted = outcome { isAttemptUsed = true }
        if let restored {
            setRetired(false, draft: restored)
        }
        return outcome
    }

    enum SubmitStart {
        case begun
        /// The send has been undone, or its row is gone.
        case undone
        /// It turned out to have been submitted already, and is left to be looked up.
        case submitted
    }

    /// The write every sender makes just before its request, which must not be made unless this says `begun`.
    func beginSubmitRequest(_ row: PendingMutationRecord) async throws -> SubmitStart {
        let now = configuration.now().timeIntervalSince1970
        return try await database.writer.write { db in
            guard var current = try Self.current(row, in: db),
                  var payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
            else { return .undone }
            if payload.mustNotBeSent {
                try Self.leaveToLookup(&current, now: now, in: db)
                return .submitted
            }
            guard !payload.isCancelRequested else { return .undone }
            payload.requestStarted = true
            current.payloadJson = StorageJSON.encode(payload)
            current.updatedAt = now
            try current.update(db)
            return .begun
        }
    }

    private static func leaveToLookup(_ row: inout PendingMutationRecord, now: Double, in db: Database) throws {
        row.state = PendingMutationState.needsReconcile.rawValue
        row.inFlightSince = nil
        row.updatedAt = now
        try row.update(db)
    }

    /// For an undo made before the send had a row: keeps the draft as the user left it.
    func restoreUnsentDraft(_ draft: LocalDraftRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        setWithdrawn(false, draft: draft.clientId)
        try await database.writer.write { [self, accountId] db in
            var restored = draft
            restored.updatedAt = now
            // Whatever was made before the Undo is behind it.
            restored.revision = nil
            _ = try storeDraft(restored, in: db)
            try Self.oweDraftUpload(
                accountId: accountId, localDraftId: draft.clientId, notBefore: now + idleDelay, now: now, in: db
            )
        }
    }

    /// Gives back the draft of an undone send, complete and editable, and has it uploaded unless the server
    /// holds it as `serverEmailId`. Returns its ID, for the caller to lift its retirement.
    static func restoreUndoneDraft(
        accountId: String,
        payload: SubmitEmailPayload,
        serverEmailId: String?,
        onlyThatCopy: Bool = false,
        idleDelay: TimeInterval,
        now: Double,
        in db: Database
    ) throws -> String? {
        guard let draftId = payload.localDraftId else { return nil }
        let stored = try LocalDraftRecord.fetchOne(
            db,
            sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
            arguments: [accountId, draftId]
        )
        // Sends queued by earlier versions carry only the email.
        guard var draft = stored ?? payload.draft ?? payload.emailCreate.map({
            localDraft(from: $0, payload: payload, clientId: draftId, accountId: accountId)
        }) else { return nil }
        draft.identityId = payload.identityId
        draft.fromEmail = payload.identityEmail
        draft.scheduledSendAt = nil
        draft.updatedAt = now
        if let serverEmailId {
            try queueRemovalOfReplacedDrafts(
                of: draftId, alsoAt: draft.serverEmailId ?? payload.previousDraftServerEmailId,
                replacedBy: serverEmailId, accountId: accountId, now: now, in: db
            )
        }
        // `onlyThatCopy` lets the next upload replace nothing else: whether an older copy is this draft
        // is no longer known.
        draft.serverEmailId = onlyThatCopy
            ? serverEmailId
            : serverEmailId ?? draft.serverEmailId ?? payload.previousDraftServerEmailId
        try draft.save(db)
        // A copy made to be sent has no Bcc header.
        if serverEmailId == nil || (onlyThatCopy && !StorageJSON.parseAddresses(from: draft.bccJson).isEmpty) {
            try oweDraftUpload(
                accountId: accountId,
                localDraftId: draftId,
                threading: ComposeThreadingContext(
                    inReplyTo: payload.emailCreate?.inReplyTo ?? [],
                    references: payload.emailCreate?.references ?? []
                ),
                notBefore: now + idleDelay,
                now: now,
                in: db
            )
        } else {
            try forgetUploadedFiles(of: draft, in: db)
        }
        return draftId
    }

    /// An undone send whose request has had no answer: looks for it on the server and cancels it there,
    /// rather than waiting while the hold runs down. Leaves the request alone, and does nothing more once
    /// the row is no longer in flight.
    func chaseUndoneSend(mutationId: String) async {
        for _ in 0..<30 {
            // First, time for the request to arrive and be answered as usual.
            try? await Task.sleep(for: .seconds(1))
            do {
                guard let row = try await database.reader.read({ [accountId] db in
                    try PendingMutationRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND state = ?",
                        arguments: [accountId, mutationId, PendingMutationState.inFlight.rawValue]
                    )
                }), let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
                    payload.isCancelRequested
                else { return }

                var emailId = payload.existingServerEmailId
                if emailId == nil {
                    let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .email)
                    emailId = try await findServerEmail(
                        messageId: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                        sinceEmailState: snapshot.state(for: .email)
                    )?.email.id
                }
                guard let emailId else { continue }
                let submissionIds = try await client.listSubmissionIds(
                    accountId: accountId,
                    filter: .condition(EmailSubmissionFilterCondition(emailIds: [emailId]))
                )
                guard !submissionIds.isEmpty else { continue }
                let found = try await fetchSubmissionsChunked(ids: submissionIds)
                // A canceled one says nothing while another is there.
                guard let submission = found.list.first(where: { $0.undoStatus != .canceled }) ?? found.list.first
                else { continue }
                try await recordReconciledSubmission(
                    row, payload: payload, submission: submission, newState: found.state
                )
                return
            } catch {
                continue
            }
        }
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
        guard let now = try PendingMutationRecord.fetchOne(
            db,
            sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
            arguments: [row.accountId, row.id]
        ), now.state == row.state || states.contains(where: { $0.rawValue == now.state }),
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
        let tStart = SyncPerfLogger.now()
        // 0. Recover any stale `inFlight` rows from prior crashes or expired BGTasks.
        let tRecover = SyncPerfLogger.now()
        _ = try? await recoverFromCrash()
        let recoverMs = SyncPerfLogger.elapsedMs(since: tRecover)

        var processedCount = 0
        var ackedCount = 0
        var reconciledCount = 0
        var retriedCount = 0
        var failedCount = 0

        // 1. Reconcile eligible `needsReconcile` rows before dequeuing new work (isolated per row; never throws).
        let tReconcile = SyncPerfLogger.now()
        var footprints: OutboxOrder.Cache = [:]
        let reconcileOutcome = await reconcileAllPending(footprints: &footprints)
        let reconcileMs = SyncPerfLogger.elapsedMs(since: tReconcile)
        reconciledCount += reconcileOutcome.reconciled
        failedCount += reconcileOutcome.failed

        // Failed mutations whose refetch did not get through still show a change that never happened.
        await restoreFailedMutations()

        // 2. Drain eligible `queued` mutations one by one. A lookup that timed out above does not stop
        // this: if the server really is unreachable, the first send here says so.
        let tDrain = SyncPerfLogger.now()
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
        let drainMs = SyncPerfLogger.elapsedMs(since: tDrain)
        let totalMs = SyncPerfLogger.elapsedMs(since: tStart)
        if processedCount > 0 || reconciledCount > 0 {
            SyncPerfLogger.log(
                "[ThreadPerf] MutationOutbox.flush processed=\(processedCount) acked=\(ackedCount) reconciled=\(reconciledCount) retrying=\(retriedCount) failed=\(failedCount) recoverMs=\(SyncPerfLogger.formatMs(recoverMs)) reconcileMs=\(SyncPerfLogger.formatMs(reconcileMs)) drainMs=\(SyncPerfLogger.formatMs(drainMs)) totalMs=\(SyncPerfLogger.formatMs(totalMs))"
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

    private func recordReconcileTransientFailure(
        row: PendingMutationRecord,
        message: String,
        retryAfter: TimeInterval?,
        countsTowardLimit: Bool
    ) async -> Bool {
        let now = configuration.now().timeIntervalSince1970
        let nextRetryCount = row.retryCount + (countsTowardLimit ? 1 : 0)

        // A send is only given up once a lookup shows it never went out (see `resendOrGiveUp`), and a cancel never.
        let isLookedUpForever = [MutationType.submitEmail, .cancelSubmission].map(\.rawValue).contains(row.mutationType)
        if countsTowardLimit, isOutOfRetries(retryCount: nextRetryCount, createdAt: row.createdAt),
           !isLookedUpForever, await !mayOweRemoval(row) {
            await markFailedShielded(row, error: "Reconcile exceeded max retries: \(message)")
            return true
        }

        let delay = retryDelay(retryCount: nextRetryCount, retryAfter: retryAfter, countsTowardLimit: countsTowardLimit)

        try? await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db) else { return }
                current.retryCount = nextRetryCount
                current.nextAttemptAt = now + delay
                current.lastError = message
                current.updatedAt = now
                try current.update(db)
            }
        }
        return false
    }

    private static let giveUpAge: TimeInterval = 24 * 60 * 60
    private static let giveUpBackoff: TimeInterval = 60 * 60

    /// Whether to stop retrying server trouble. A short outage must never revert the user's change, so
    /// besides using up its retries it must be a day old and have sat out an hour of backoff. The latter
    /// covers a change that was already old when the trouble began, after a day offline for instance.
    private func isOutOfRetries(retryCount: Int, createdAt: Double) -> Bool {
        guard retryCount > configuration.outboxMaxRetryCount,
              configuration.now().timeIntervalSince1970 - createdAt >= Self.giveUpAge
        else { return false }
        var served: TimeInterval = 0
        for attempt in 1...retryCount where served < Self.giveUpBackoff {
            served += retryDelay(retryCount: attempt, retryAfter: nil, countsTowardLimit: true)
        }
        return served >= Self.giveUpBackoff
    }

    /// Exponential for server errors. An unreachable server gets a short fixed delay, so changes go out
    /// as soon as the connection is back.
    private func retryDelay(retryCount: Int, retryAfter: TimeInterval?, countsTowardLimit: Bool) -> TimeInterval {
        let backoff = countsTowardLimit
            ? min(
                configuration.outboxMaxRetryDelay,
                configuration.outboxBaseRetryDelay * pow(2.0, Double(max(0, retryCount - 1)))
            )
            : configuration.outboxBaseRetryDelay
        return max(retryAfter ?? 0, backoff)
    }

    private static func retryAfter(of error: any Error) -> TimeInterval? {
        if case .rateLimited(let after) = error as? JMAPError { return after }
        return nil
    }

    private func maxObjectsInGet() async -> Int {
        if let session = await client.currentSession() {
            return max(1, session.maxObjectsInGet)
        }
        return 100
    }

    private func fetchEmailsChunked(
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

    private func fetchMailboxesChunked(ids: [String]) async throws -> (list: [Mailbox], state: String) {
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

    private func fetchSubmissionsChunked(ids: [String]) async throws -> (list: [EmailSubmission], notFound: [String], state: String) {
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

    private func reconcileMailboxCreate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else {
            await markFailedShielded(row, error: "Corrupt MailboxCreatePayload")
            return
        }

        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .mailbox)
        let resolvedParentId = try await database.reader.read { db in
            try payload.parentId.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: $0, in: db)
            }
        }

        var candidateMailboxes: [Mailbox] = []
        var latestState: String?
        var candidateState: String?
        let stateBefore = try await database.reader.read { [accountId] db in
            try FetchGuard.stateToken(.mailbox, accountId: accountId, in: db)
        }

        if let sinceState = snapshot.state(for: .mailbox), !sinceState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .mailbox, sinceState: sinceState)
                latestState = changes.finalState
                if !changes.created.isEmpty {
                    let fetched = try await fetchMailboxesChunked(ids: changes.created)
                    candidateMailboxes = fetched.list
                    if !fetched.state.isEmpty { latestState = fetched.state }
                    // Only a single request's `state` speaks for the whole list.
                    if await changes.created.count <= maxObjectsInGet() { candidateState = fetched.state }
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let all = try await client.getMailboxes(accountId: accountId)
                candidateMailboxes = all.list
                latestState = all.state
                candidateState = all.state
            }
        } else {
            let all = try await client.getMailboxes(accountId: accountId)
            candidateMailboxes = all.list
            latestState = all.state
            candidateState = all.state
        }

        if let matched = candidateMailboxes.first(where: {
            $0.name == payload.name && $0.parentId == resolvedParentId
        }) {
            try await finalizeCreatedMailbox(
                row,
                clientId: payload.clientId,
                serverMailbox: matched,
                localColor: payload.localColor,
                sidebarVisibility: payload.sidebarVisibility,
                newState: latestState,
                stateBefore: stateBefore,
                responseState: candidateState
            )
        } else {
            try await requeueDirectly(row)
        }
    }

    private func reconcileDraftSync(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson) else {
            await markFailedShielded(row, error: "Corrupt DraftSyncPayload")
            return
        }

        let normalizedMsgId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader ?? "")
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .email)

        // With no Message-ID nothing was sent: the app stopped before the request was built.
        var found: (email: Email, state: String?)?
        if !normalizedMsgId.isEmpty {
            found = try await findServerEmail(messageId: normalizedMsgId, sinceEmailState: snapshot.state(for: .email))
        }

        // Read only now: the draft may have been sent, discarded or replaced while the lookup was out.
        let (row, localDraftId, draftStillExists, isBeingSent) = try await database.reader.read {
            [accountId, row] db -> (PendingMutationRecord, String, Bool, Bool) in
            var row = row
            row.targetId = try String.fetchOne(
                db,
                sql: "SELECT targetId FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            ) ?? row.targetId
            let localDraftId = row.targetId ?? payload.localDraftId
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, localDraftId]
            ) != nil
            return (row, localDraftId, exists, try Self.hasUnresolvedSend(accountId: accountId, localDraftId: localDraftId, in: db))
        }

        if let found {
            if !isWithdrawn(localDraftId), try await finalizeDraftSync(
                row,
                localDraftId: localDraftId,
                creationId: payload.creationId,
                serverEmailId: found.email.id,
                newState: found.state
            ) {
                return
            }
            // Discarded: the row goes only once the removal is queued.
            _ = try await deletePermanently(emailIds: [found.email.id], from: .drafts)
            try await deleteMutationRow(row)
        } else if isWithdrawn(localDraftId) || !draftStillExists || isBeingSent {
            // A send creates its own email.
            try await deleteMutationRow(row)
        } else {
            try await requeueDirectly(row)
        }
    }

    /// Reconciles an uncertain `submitEmail` mutation using `EmailSubmission/changes` and `Email/changes`
    /// from `preRequestState` (falling back to `Email/query` ONLY if `preRequestState` is absent or
    /// the server returns `cannotCalculateChanges`), honoring `cancelRequested`. It ends as sent only on
    /// proof, is sent again only if the send evidently never happened, and is otherwise left to the user.
    private func reconcileSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            await markFailedShielded(row, error: "Corrupt SubmitEmailPayload")
            return
        }

        // The server is known to hold it; all that is left is to cancel it there, which settles this too.
        if payload.isCancelRequested, let submissionId = payload.serverSubmissionId {
            try await oweCancel(of: submissionId, for: row)
            return
        }

        let found = try await gatherSendEvidence(row, payload: payload)
        // The app asked for that, and is still to finish it. That settles this too.
        if let canceled = found.canceled, found.live == nil,
           try await isLeftToCancel(row, submissionId: canceled.id) {
            return
        }
        switch found.evidence.verdict {
        case .sent:
            if let live = found.live {
                try await recordReconciledSubmission(
                    row, payload: payload, submission: live, newState: found.submissionState
                )
            } else {
                try await recordReconciledEmailAlreadySubmitted(
                    row,
                    payload: payload,
                    serverEmailId: found.email?.id ?? payload.existingServerEmailId,
                    newState: found.emailState
                )
            }
        case .notSent:
            try await requeueUnsentSubmit(row, serverEmailId: found.email?.id)
        case .unknown:
            try await keepUnsettledDraft(row, outcome: nil, plainDraftId: found.plainDraftId)
        case .canceled:
            let undone = found.evidence.undoRequested
            if undone, let canceled = found.canceled,
               found.evidence.place == .plainDraft || found.evidence.place == .sentOrScheduled {
                // Our own cancel: finish it, moving the email back to Drafts.
                try await recordReconciledSubmission(
                    row, payload: payload, submission: canceled, newState: found.submissionState
                )
            } else if !undone, found.email == nil || found.isTrashed {
                try await discardCanceledSend(row)
            } else {
                try await keepUnsettledDraft(row, outcome: .canceled, plainDraftId: found.plainDraftId)
            }
        }
    }

    private struct GatheredSend {
        var evidence: SendEvidence
        var email: Email?
        var emailState: String?
        var isTrashed = false
        var live: EmailSubmission?
        var canceled: EmailSubmission?
        var submissionState: String?

        var plainDraftId: String? { evidence.place == .plainDraft ? email?.id : nil }
    }

    private func gatherSendEvidence(_ row: PendingMutationRecord, payload: SubmitEmailPayload) async throws -> GatheredSend {
        let messageId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader)
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .emailSubmission)
        var gathered = GatheredSend(evidence: SendEvidence(
            historyIsComplete: false,
            hadServerEmail: payload.existingServerEmailId != nil,
            successMovesEmail: !payload.sendMode.isScheduled || payload.scheduledMailboxId != nil,
            undoRequested: payload.isCancelRequested
        ))
        var destroyedIds: Set<String> = []
        var newSubmissions: [EmailSubmission] = []
        var matched: [EmailSubmission] = []
        var submissionsAreUnchanged = false

        // 1. `EmailSubmission/changes` since the attempt.
        if let sinceSubState = snapshot.state(for: .emailSubmission), !sinceSubState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .emailSubmission, sinceState: sinceSubState)
                destroyedIds.formUnion(changes.destroyed)
                gathered.evidence.historyIsComplete = true
                submissionsAreUnchanged = changes.finalState == sinceSubState
                let candidateIds = Array(Set(changes.created + changes.updated))
                if !candidateIds.isEmpty {
                    let fetched = try await fetchSubmissionsChunked(ids: candidateIds)
                    // One destroyed since `/changes` answered.
                    destroyedIds.formUnion(fetched.notFound)
                    newSubmissions = fetched.list.filter { changes.created.contains($0.id) }
                    matched = try await matchSubmissions(
                        fetched.list,
                        expectedEmailId: payload.existingServerEmailId,
                        normalizedMessageId: messageId
                    )
                    gathered.submissionState = changes.finalState ?? fetched.state
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                // The history stays incomplete.
            }
        }

        // 2. The email, and whatever submissions the server still has for it.
        let mailboxes = (sent: payload.sentMailboxId, scheduled: payload.scheduledMailboxId)
        if let existingId = payload.existingServerEmailId {
            let response = try await fetchEmailsChunked(ids: [existingId], properties: Self.emailProofProperties)
            gathered.email = response.list.first
            gathered.emailState = response.state
        } else if let found = try await findServerEmail(
            messageId: messageId,
            sinceEmailState: snapshot.state(for: .email),
            preferring: [mailboxes.sent] + [mailboxes.scheduled].compactMap { $0 }
        ) {
            gathered.email = found.email
            gathered.emailState = found.state
        }
        if let email = gathered.email {
            let submissionIds = try await client.listSubmissionIds(
                accountId: accountId,
                filter: .condition(EmailSubmissionFilterCondition(emailIds: [email.id]))
            )
            if !submissionIds.isEmpty {
                let fetched = try await fetchSubmissionsChunked(ids: submissionIds)
                destroyedIds.formUnion(fetched.notFound)
                matched += fetched.list
                gathered.submissionState = fetched.state
            }
            gathered.evidence.place = Self.place(of: email, payload: payload)
            let trashId = try await database.reader.read { [accountId] db in
                try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.trash, in: db)
            }
            gathered.isTrashed = trashId.map { email.mailboxIds?[$0] == true } ?? false
        }
        gathered.live = matched.first { $0.undoStatus != .canceled }
        gathered.canceled = matched.first { $0.undoStatus == .canceled }
        gathered.evidence.hasLiveSubmission = gathered.live != nil
        gathered.evidence.hasCanceledSubmission = gathered.canceled != nil

        // 3. What the destroyed ones were.
        let ourEmailIds = Set([gathered.email?.id, payload.existingServerEmailId].compactMap { $0 })
        let known = try await knownSubmissions(
            ids: destroyedIds.union(newSubmissions.map(\.id)),
            row: row,
            creationId: payload.emailCreationId,
            messageId: messageId,
            emailIds: ourEmailIds
        )
        let destroyedOurs = destroyedIds.filter { known.ours[$0] != nil || $0 == payload.serverSubmissionId }
        // The server's ID on the row means it accepted the send.
        if payload.serverSubmissionId != nil || !destroyedOurs.isEmpty {
            let isFinal = payload.sendMode == .immediate || destroyedOurs.contains { known.ours[$0] == .final }
            gathered.evidence.gone = isFinal ? .final : .held
        }
        if destroyedOurs.contains(where: { known.ours[$0] == .canceled }) {
            gathered.evidence.hasCanceledSubmission = true
        }
        var mayHaveHadSubmission = payload.mayHaveHadSubmission == true
            || destroyedIds.contains { !known.others.contains($0) && !destroyedOurs.contains($0) }
        if !mayHaveHadSubmission, gathered.email == nil {
            mayHaveHadSubmission = try await hasOrphanedSubmission(
                among: newSubmissions.filter { !known.others.contains($0.id) }, recipients: payload.rcptTo
            )
        }
        // `/changes` need not mention a submission made and destroyed since. A held one may have been canceled by
        // another client, which leaves the email a draft again. If undone it isn't sent again anyway.
        if gathered.evidence.place == .plainDraft, payload.sendMode != .immediate, !payload.isCancelRequested,
           !submissionsAreUnchanged {
            mayHaveHadSubmission = true
        }
        gathered.evidence.mayHaveHadSubmission = mayHaveHadSubmission
        return gathered
    }

    private static let emailProofProperties = [
        EmailProperty.id,
        EmailProperty.messageId,
        EmailProperty.threadId,
        EmailProperty.mailboxIds,
        EmailProperty.keywords,
    ]

    private static func place(of email: Email, payload: SubmitEmailPayload) -> SendEvidence.Place {
        let inMailbox = { (id: String) in email.mailboxIds?[id] == true }
        let isDraft = email.keywords?[EmailKeyword.draft] == true
        if inMailbox(payload.sentMailboxId) || payload.scheduledMailboxId.map(inMailbox) == true {
            return .sentOrScheduled
        }
        if inMailbox(payload.draftsMailboxId) { return isDraft ? .plainDraft : .elsewhere }
        return isDraft ? .elsewhere : .leftDrafts
    }

    /// Submissions whose owner is known. "Others" are only those positively tied to another send or email;
    /// ours come with the last status seen, `.pending` if none was.
    private func knownSubmissions(
        ids: Set<String>,
        row: PendingMutationRecord,
        creationId: String,
        messageId: String,
        emailIds: Set<String>
    ) async throws -> (others: Set<String>, ours: [String: SubmissionUndoStatus]) {
        try await database.reader.read { [accountId] db in
            var others = try Set(String.fetchAll(
                db,
                sql: """
                    SELECT json_extract(payloadJson, '$.serverSubmissionId') FROM pending_mutations
                    WHERE accountId = ? AND mutationType = ? AND id != ?
                        AND json_extract(payloadJson, '$.serverSubmissionId') IS NOT NULL
                """,
                arguments: [accountId, MutationType.submitEmail.rawValue, row.id]
            ))
            var ours: [String: SubmissionUndoStatus] = [:]
            let idsJson = StorageJSON.encode(Array(ids))
            // Remembered for every send of this phone, long after the submission and its row are gone.
            for mapping in try Row.fetchAll(
                db,
                sql: """
                    SELECT clientId, serverId FROM id_mappings
                    WHERE accountId = ? AND entityType = ? AND serverId IN (SELECT value FROM json_each(?))
                """,
                arguments: [accountId, IDMappingEntityType.emailSubmission.rawValue, idsJson]
            ) {
                if mapping["clientId"] == creationId {
                    ours[mapping["serverId"]] = .pending
                } else {
                    others.insert(mapping["serverId"])
                }
            }
            let records = try EmailSubmissionRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM email_submissions
                    WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
                """,
                arguments: [accountId, idsJson]
            )
            for record in records where !record.emailId.isEmpty {
                if emailIds.contains(record.emailId) {
                    ours[record.id] = record.parsedUndoStatus
                } else if !emailIds.isEmpty {
                    others.insert(record.id)
                } else if let header = try String.fetchOne(
                    db,
                    sql: "SELECT messageIdHeader FROM emails WHERE accountId = ? AND id = ?",
                    arguments: [accountId, record.emailId]
                ),
                          header.caseInsensitiveCompare(messageId) != .orderedSame {
                    others.insert(record.id)
                }
            }
            return (others, ours)
        }
    }

    static func rememberSubmission(
        _ submissionId: String, of creationId: String, accountId: String, now: Double, in db: Database
    ) throws {
        try IDMappingRecord(
            accountId: accountId,
            entityType: IDMappingEntityType.emailSubmission.rawValue,
            clientId: creationId,
            serverId: submissionId,
            createdAt: now
        ).save(db)
    }

    /// Whether one of `submissions`, to these recipients, is for an email since deleted: it may have been
    /// this send, delivered and its copy removed.
    private func hasOrphanedSubmission(among submissions: [EmailSubmission], recipients: [String]) async throws -> Bool {
        let recipients = Set(recipients.map(MailAddress.key))
        let emailIds = submissions.filter { submission in
            submission.envelope.map { Set($0.rcptTo.map { MailAddress.key($0.email) }) == recipients } != false
        }.compactMap(\.emailId)
        guard !emailIds.isEmpty else { return false }
        let found = try await fetchEmailsChunked(ids: emailIds, properties: [EmailProperty.id])
        return !Set(emailIds).isSubset(of: found.list.map(\.id))
    }

    /// Ends a send that is not to be repeated and may not have gone out, keeping its draft.
    /// - Parameters:
    ///   - outcome: `nil` if it can't be told whether it was sent.
    ///   - plainDraftId: The server's copy, if it is still a draft in Drafts. Any other is left alone.
    private func keepUnsettledDraft(
        _ row: PendingMutationRecord,
        outcome: OutboxFailure.UndoOutcome?,
        plainDraftId: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let restored = try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db -> String? in
                guard var current = try Self.current(row, in: db),
                      var payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return nil }
                // Outlasts the marker, so that a later Undo can't call it canceled.
                payload.isUnconfirmed = outcome == nil ? true : nil
                current.payloadJson = StorageJSON.encode(payload)
                current.state = PendingMutationState.failed.rawValue
                current.attemptId = outcome?.rawValue ?? Self.unconfirmedSendMarker
                current.inFlightSince = nil
                current.nextAttemptAt = nil
                current.updatedAt = now
                try current.update(db)
                return try Self.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: plainDraftId,
                    onlyThatCopy: true, idleDelay: 0, now: now, in: db
                )
            }
        }
        if let restored {
            setRetired(false, draft: restored)
        }
    }

    /// Canceled and deleted elsewhere: nothing to give back.
    private func discardCanceledSend(_ row: PendingMutationRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      let payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return }
                current.state = PendingMutationState.failed.rawValue
                current.attemptId = nil
                current.inFlightSince = nil
                current.nextAttemptAt = nil
                current.updatedAt = now
                try current.update(db)
                if let draftId = payload.localDraftId {
                    // The draft is gone, so no older copy of it should stay.
                    try Self.queueRemovalOfReplacedDrafts(
                        of: draftId, alsoAt: payload.previousDraftServerEmailId,
                        replacedBy: payload.existingServerEmailId,
                        accountId: accountId, now: now, in: db
                    )
                    try db.execute(
                        sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                        arguments: [accountId, draftId]
                    )
                    try Self.supersedeDraftUploads(accountId: accountId, localDraftId: draftId, in: db)
                }
            }
        }
    }

    /// An undone send whose accepted submission has gone without confirming a cancel. Usually it was
    /// released, but another client may have canceled it, so the email is looked at.
    private func settleVanishedSubmission(mutationId: String) async throws -> CancelSubmissionResult? {
        guard let row = try await database.reader.read({ [accountId] db in
            try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, mutationId]
            )
        }), let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson)
        else { return nil }
        let found = try await gatherSendEvidence(row, payload: payload)
        switch found.evidence.verdict {
        case .canceled:
            try await keepUnsettledDraft(row, outcome: .canceled, plainDraftId: found.plainDraftId)
            return .canceledOffline
        case .unknown:
            try await keepUnsettledDraft(row, outcome: nil, plainDraftId: found.plainDraftId)
            return .unconfirmed
        case .sent, .notSent:
            // The row has the server's ID for it, so it was at least accepted.
            try await recordUndoRefused(mutationId: mutationId, outcome: .alreadySent)
            return .alreadySent
        }
    }

    /// A lookup showed the send never happened: queue it again, or drop it if the user has undone it.
    private func requeueUnsentSubmit(
        _ row: PendingMutationRecord,
        serverEmailId: String?,
        notBefore: Date? = nil,
        change: @escaping @Sendable (inout SubmitEmailPayload) -> Void = { _ in }
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let requeued = try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db -> (row: PendingMutationRecord, isUndone: Bool)? in
                guard var current = try Self.current(row, in: db),
                      var payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return nil }
                // Learned since the lookup began: the server did accept it, or may have. The next lookup starts from that.
                guard !payload.mustNotBeSent else {
                    try Self.leaveToLookup(&current, now: now, in: db)
                    return nil
                }
                payload.requestStarted = nil
                change(&payload)
                // Reuse the email the server already has, so there is no second copy of it.
                if let serverEmailId {
                    try Self.queueRemovalOfReplacedDrafts(
                        of: payload.localDraftId, alsoAt: payload.previousDraftServerEmailId,
                        replacedBy: serverEmailId,
                        accountId: accountId, now: now, in: db
                    )
                    payload = payload.reusingServerEmail(serverEmailId)
                    try db.execute(
                        sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                        arguments: [serverEmailId, now, accountId, payload.localDraftId]
                    )
                }
                current.payloadJson = StorageJSON.encode(payload)
                current.state = (payload.isCancelRequested ? PendingMutationState.needsReconcile : .queued).rawValue
                // Keeps the `nextAttemptAt` backoff unless the send is being held.
                current.nextAttemptAt = notBefore?.timeIntervalSince1970 ?? current.nextAttemptAt
                current.inFlightSince = nil
                current.updatedAt = now
                try current.update(db)
                return (current, payload.isCancelRequested)
            }
        }
        guard let requeued else { return }
        if requeued.isUndone {
            await dropUndoneSend(requeued.row)
        } else {
            await giveUpIfOutOfRetries(requeued.row)
        }
    }

    /// For a send the server refused because of its identity. If that has been replaced by another which sends
    /// as exactly the same address, the send is queued again with that one, but only once.
    func handleRefusedSender(_ row: PendingMutationRecord, createdEmailId: String? = nil) async -> SenderIdentity.Refusal {
        do {
            // Not `row` itself: it may have been given another identity since that was read.
            guard let payload = try await database.reader.read({ db in
                try Self.current(row, in: db).flatMap {
                    StorageJSON.decode(SubmitEmailPayload.self, from: $0.payloadJson)
                }
            }), payload.isIdentityReplaced != true else { return .unavailable }
            do {
                try await SenderIdentity.refresh(
                    accountId: accountId, client: client, database: database, now: configuration.now()
                )
            } catch {
                let verdict = Self.verdict(on: error)
                guard verdict != .refused else { return .unverified }
                let delay = retryDelay(
                    retryCount: row.retryCount + 1, retryAfter: Self.retryAfter(of: error),
                    countsTowardLimit: verdict == .serverTrouble
                )
                try await requeueUnsentSubmit(
                    row, serverEmailId: createdEmailId, notBefore: configuration.now().addingTimeInterval(delay)
                ) { $0.refusedIdentityId = $0.identityId }
                return .requeued
            }
            guard let other = try await identity(for: payload), other.id != payload.identityId else {
                return .unavailable
            }
            try await requeueUnsentSubmit(row, serverEmailId: createdEmailId) {
                $0.identityId = other.id
                $0.isIdentityReplaced = true
            }
            return .requeued
        } catch {
            return .unverified
        }
    }

    private func identity(for payload: SubmitEmailPayload) async throws -> IdentityRecord? {
        try await database.reader.read { [accountId] db in
            try SenderIdentity.find(
                accountId: accountId, chosenId: payload.identityId, address: payload.identityEmail, in: db
            )
        }
    }

    /// `payload` with an identity that is there and sends as its address. The one it was queued with may
    /// have been deleted since, or made again. Throws if there is none.
    private func withCurrentIdentity(
        _ payload: SubmitEmailPayload, row: PendingMutationRecord
    ) async throws -> SubmitEmailPayload {
        let refusedId = payload.refusedIdentityId
        var found = try await identity(for: payload)
        if found == nil || refusedId != nil {
            try await SenderIdentity.refresh(
                accountId: accountId, client: client, database: database, now: configuration.now()
            )
            found = try await identity(for: payload)
        }
        guard let identityId = found?.id, identityId != refusedId else {
            throw SyncEngineError.senderUnavailable(payload.identityEmail)
        }
        guard identityId != payload.identityId else { return payload }
        try await database.writer.write { db in
            guard var current = try Self.current(row, in: db),
                  var stored = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
            else { return }
            stored.identityId = identityId
            if refusedId != nil {
                stored.refusedIdentityId = nil
                stored.isIdentityReplaced = true
            }
            current.payloadJson = StorageJSON.encode(stored)
            try current.update(db)
        }
        var payload = payload
        payload.identityId = identityId
        return payload
    }

    /// Failing an undone send keeps its draft, uploading it if need be, and reports it as canceled.
    private func dropUndoneSend(_ row: PendingMutationRecord) async {
        await markFailedShielded(row, error: "Undone before it was sent")
    }

    private func recordUndoRefused(mutationId: String, outcome: OutboxFailure.UndoOutcome) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try Self.refuseUndo(accountId: accountId, mutationId: mutationId, outcome: outcome, now: now, in: db)
            }
        }
    }

    private static func refuseUndo(
        accountId: String, mutationId: String, outcome: OutboxFailure.UndoOutcome, now: Double, in db: Database
    ) throws {
        // A confirmed cancel may have finished the send, and given its draft back, meanwhile.
        guard try isUnresolved(accountId: accountId, mutationId: mutationId, in: db),
              let payload = try submitPayload(accountId: accountId, mutationId: mutationId, in: db),
              payload.isCancelRequested
        else { return }
        // The server has the email, so the local draft goes as it would for any send.
        if let draftId = payload.localDraftId {
            try db.execute(
                sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, draftId]
            )
        }
        try finishUndoneSend(accountId: accountId, mutationId: mutationId, outcome: outcome, now: now, in: db)
    }

    static func finishUndoneSend(
        accountId: String,
        mutationId: String,
        outcome: OutboxFailure.UndoOutcome,
        now: Double,
        in db: Database
    ) throws {
        try db.execute(
            sql: """
                UPDATE pending_mutations
                SET state = ?, attemptId = ?, inFlightSince = NULL, nextAttemptAt = NULL, lastError = NULL, updatedAt = ?
                WHERE accountId = ? AND id = ?
            """,
            arguments: [PendingMutationState.failed.rawValue, outcome.rawValue, now, accountId, mutationId]
        )
    }

    /// The server has confirmed a cancel. In one write, so that the confirmation can't be lost once the
    /// submission is destroyed: records it, finishes a send waiting on it, undone or not (which then no longer
    /// holds back the restore), and queues the move back to Drafts. `unsent` is recorded as a send that failed,
    /// for one that is to go out again: it is dropped once that is stored (`makeWayForSend`). It is for `hold`
    /// to tell, and follows the email when an upload replaces it.
    /// - Parameters:
    ///   - cancel: Its row. Does nothing if a newer attempt has taken that over.
    ///   - restorePatch: `nil` if the email is in Drafts already.
    ///   - isReported: The caller tells the user. Otherwise a send waiting on it that is not to go out again ends as
    ///     undone, so that the user hears of it.
    ///   - moved: The answer to the move, if it has been made.
    private func recordConfirmedCancel(
        _ cancel: PendingMutationRecord,
        submissionId: String,
        emailId: String,
        restorePatch: PatchObject?,
        unsent: SubmitEmailPayload?,
        isReported: Bool,
        hold: OutcomeHold?,
        moved: (newState: String?, sentAfter: Int64)? = nil
    ) async throws -> (isCurrent: Bool, restore: PendingMutationRecord?) {
        let now = configuration.now()
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let (isCurrent, record, restored, removesOldCopy) = try await database.writer.write {
            [accountId, projector] db -> (Bool, PendingMutationRecord?, [String], Bool) in
            var restored: [String] = []
            var removesOldCopy = false
            guard let cancel = try Self.current(cancel, in: db) else { return (false, nil, [], false) }
            try cancel.delete(db)
            try db.execute(
                sql: "UPDATE email_submissions SET undoStatus = ?, updatedAt = ? WHERE accountId = ? AND id = ?",
                arguments: [SubmissionUndoStatus.canceled.rawValue, now.timeIntervalSince1970, accountId, submissionId]
            )
            let waiting = try PendingMutationRecord.fetchAll(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state IN (?, ?)",
                arguments: [
                    accountId,
                    MutationType.submitEmail.rawValue,
                    PendingMutationState.inFlight.rawValue,
                    PendingMutationState.needsReconcile.rawValue,
                ]
            )
            for var row in waiting {
                guard var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
                      payload.serverSubmissionId == submissionId
                else { continue }
                if !isReported, unsent == nil, !payload.isCancelRequested {
                    payload.cancelRequested = true
                    row.payloadJson = StorageJSON.encode(payload)
                    try row.update(db)
                }
                guard payload.isCancelRequested else {
                    // It did go through, and its email is what is canceled.
                    removesOldCopy = try Self.finishAcceptedSend(
                        &row, payload: payload, submissionId: submissionId, emailId: emailId, state: .acked,
                        newState: nil, now: now, in: db
                    ) || removesOldCopy
                    continue
                }
                try Self.finishUndoneSend(
                    accountId: accountId, mutationId: row.id, outcome: .canceled, now: now.timeIntervalSince1970, in: db
                )
                // The server has it, about to be moved back to Drafts.
                if let draftId = try Self.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: emailId,
                    idleDelay: idleDelay, now: now.timeIntervalSince1970, in: db
                ) {
                    restored.append(draftId)
                }
            }
            if let unsent {
                let id = "unsent-\(submissionId)"
                hold?.cover(id)
                try PendingMutationRecord(
                    accountId: accountId,
                    id: id,
                    mutationType: MutationType.submitEmail.rawValue,
                    targetId: emailId,
                    payloadJson: StorageJSON.encode(unsent),
                    state: .failed,
                    attemptId: Self.unreportedFailureMarker,
                    createdAt: now.timeIntervalSince1970,
                    updatedAt: now.timeIntervalSince1970
                ).save(db)
            }
            guard let restorePatch else { return (true, nil, restored, removesOldCopy) }
            var (record, affectedThreads) = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: [emailId],
                patch: restorePatch,
                dependsOnClientId: nil,
                now: now,
                in: db
            )
            if let moved {
                try Self.ack(&record, newState: moved.newState, now: now.timeIntervalSince1970, in: db)
                record.sentAfter = moved.sentAfter
            } else {
                // The caller sends it itself, right after this.
                record.sentAfter = try Self.lastAckedOrder(accountId: accountId, in: db)
            }
            try record.update(db)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return (true, record, restored, removesOldCopy)
        }
        restored.forEach { setRetired(false, draft: $0) }
        if removesOldCopy {
            isFlushRequested = true
        }
        return (isCurrent, record)
    }

    // MARK: - Canceling a Submission

    private static func cancelId(_ submissionId: String) -> String { "cancel-\(submissionId)" }

    private static func makeCancel(
        of submissionId: String, isToBeSentAgain: Bool = false, hasBeenAsked: Bool = false,
        send: SubmitEmailPayload? = nil, accountId: String, now: Date, in db: Database
    ) throws -> PendingMutationRecord {
        let stored = try EmailSubmissionRecord.fetchOne(
            db,
            sql: "SELECT * FROM email_submissions WHERE accountId = ? AND id = ?",
            arguments: [accountId, submissionId]
        )
        let isUndoSend = if case .undoSend = send?.sendMode { true } else { stored?.isUndoSendHold == true }
        return PendingMutationRecord(
            accountId: accountId,
            id: cancelId(submissionId),
            mutationType: MutationType.cancelSubmission.rawValue,
            targetId: submissionId,
            payloadJson: StorageJSON.encode(CancelSubmissionPayload(
                submissionId: submissionId, isToBeSentAgain: isToBeSentAgain, isUndoSend: isUndoSend,
                hasBeenAsked: hasBeenAsked
            )),
            state: .needsReconcile,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
    }

    private static func unresolvedCancel(
        of submissionId: String, accountId: String, in db: Database
    ) throws -> PendingMutationRecord? {
        try PendingMutationRecord.fetchOne(
            db,
            sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND state IN (?, ?)",
            arguments: [
                accountId, cancelId(submissionId), PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        )
    }

    /// Takes over from any earlier attempt, which then does nothing more.
    private static func beginCancel(
        of submissionId: String, isToBeSentAgain: Bool = false, send: SubmitEmailPayload? = nil, attemptId: String,
        accountId: String, now: Date, in db: Database
    ) throws -> PendingMutationRecord {
        let earlier = try unresolvedCancel(of: submissionId, accountId: accountId, in: db)
            .flatMap { StorageJSON.decode(CancelSubmissionPayload.self, from: $0.payloadJson) }
        var row = try makeCancel(
            of: submissionId, isToBeSentAgain: isToBeSentAgain, hasBeenAsked: earlier?.hasBeenAsked ?? false, send: send,
            accountId: accountId, now: now, in: db
        )
        row.state = PendingMutationState.inFlight.rawValue
        row.inFlightSince = now.timeIntervalSince1970
        row.attemptId = attemptId
        try row.save(db)
        return row
    }

    /// Has the outbox cancel the submission of `send`, which the user has undone, unless that is under way.
    private static func oweCancel(
        of submissionId: String, for send: SubmitEmailPayload, accountId: String, now: Date, in db: Database
    ) throws {
        guard try unresolvedCancel(of: submissionId, accountId: accountId, in: db) == nil else { return }
        try makeCancel(of: submissionId, send: send, accountId: accountId, now: now, in: db).save(db)
    }

    private func oweCancel(of submissionId: String, for row: PendingMutationRecord) async throws {
        let now = configuration.now()
        try await database.writer.write { [accountId] db in
            guard let current = try Self.current(row, in: db),
                  let send = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
            else { return }
            try Self.oweCancel(of: submissionId, for: send, accountId: accountId, now: now, in: db)
        }
        isCancelNew = true
        isFlushRequested = true
    }

    /// Whether the app's own cancel of `submissionId`, the submission of `send`, is still to be finished. Notes that
    /// on `send`, which then waits for it.
    private func isLeftToCancel(_ send: PendingMutationRecord, submissionId: String) async throws -> Bool {
        let now = configuration.now()
        return try await database.writer.write { [accountId] db in
            guard try Self.unresolvedCancel(of: submissionId, accountId: accountId, in: db) != nil,
                  let send = try Self.current(send, in: db),
                  let payload = StorageJSON.decode(SubmitEmailPayload.self, from: send.payloadJson)
            else { return false }
            if payload.serverSubmissionId != submissionId {
                try Self.note(on: send, payload, now: now, in: db) { $0.serverSubmissionId = submissionId }
            }
            return true
        }
    }

    /// Asks the server to cancel, while the caller waits. If it can't be told what came of it, the next flush looks
    /// that up.
    /// - Returns: `nil` if that has been left to the outbox, or to a newer attempt.
    func requestCancel(_ cancel: PendingMutationRecord, hold: OutcomeHold? = nil) async throws -> CancelSubmissionResult? {
        defer { cancel.attemptId.map(Self.unregisterLiveAttemptId) }
        do {
            return try await carryOut(cancel, isAsked: true, hold: hold)
        } catch {
            let now = configuration.now().timeIntervalSince1970
            try? await Self.runUninterruptible { [database] in
                try await database.writer.write { db in
                    guard var current = try Self.current(cancel, in: db) else { return }
                    current.state = PendingMutationState.needsReconcile.rawValue
                    current.inFlightSince = nil
                    current.updatedAt = now
                    try current.update(db)
                }
            }
            throw error
        }
    }

    private enum Standing {
        case pending, final, gone
        case canceled(emailId: String)
        /// It was pending right before.
        case canceledNow(emailId: String)

        init(_ submission: EmailSubmission?) {
            switch submission?.undoStatus {
            case nil where submission == nil: self = .gone
            case .canceled: self = .canceled(emailId: submission?.emailId ?? "")
            case .final: self = .final
            default: self = .pending
            }
        }
    }

    /// Everything a cancel does, from the request to the email back in Drafts and the sends waiting on it settled.
    /// Asks the server only if a caller waits, or the user has undone the send; a plain cancel that failed has been
    /// told as failed. The email is moved without a look at it only if the submission was still pending a moment
    /// ago, and this is the first attempt. Does nothing more once a newer attempt has taken `cancel` over.
    private func carryOut(
        _ cancel: PendingMutationRecord, isAsked: Bool = false, hold: OutcomeHold? = nil
    ) async throws -> CancelSubmissionResult? {
        guard let payload = StorageJSON.decode(CancelSubmissionPayload.self, from: cancel.payloadJson) else {
            try await deleteMutationRow(cancel)
            return nil
        }
        let submissionId = payload.submissionId
        let now = configuration.now().timeIntervalSince1970
        let (isCurrent, undone, drafts, sent, scheduled) = try await database.writer.write { [accountId] db in
            func mailbox(_ role: String) throws -> String? {
                try Self.mailboxId(accountId: accountId, role: role, in: db)
            }
            var current = try Self.current(cancel, in: db)
            let undone = try Self.undoneSends(of: submissionId, accountId: accountId, in: db)
            if isAsked || !undone.isEmpty, !payload.hasBeenAsked {
                var asked = payload
                asked.hasBeenAsked = true
                current?.payloadJson = StorageJSON.encode(asked)
                current?.updatedAt = now
                try current?.update(db)
            }
            return (
                current != nil,
                undone,
                try mailbox(StorageConstants.MailboxRole.drafts),
                try mailbox(StorageConstants.MailboxRole.sent),
                try mailbox(StorageConstants.MailboxRole.scheduled)
            )
        }
        guard isCurrent else { return nil }
        guard let drafts else {
            try await endCancel(cancel, undoOutcome: .cancelFailed)
            throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.drafts)
        }

        let standing: Standing
        if isAsked || !undone.isEmpty {
            do {
                standing = try await askToCancel(submissionId)
            } catch where !undone.isEmpty && Self.verdict(on: error) == .refused {
                // Asking again would get the same answer.
                try await endCancel(cancel, undoOutcome: .cancelFailed)
                return nil
            }
        } else {
            standing = Standing(try await submission(submissionId))
        }

        let emailId: String
        switch standing {
        case .pending:
            try await endCancel(cancel)
            return nil
        case .final:
            try await endCancel(cancel, undoOutcome: .alreadySent)
            return .alreadySent
        case .gone:
            return try await settleOvertakenCancel(cancel, submissionId: submissionId, undone: undone)
        case .canceled(let id), .canceledNow(let id):
            emailId = id
        }

        let patch = Self.restorePatch(drafts: drafts, sent: sent, scheduled: scheduled)
        // If it doesn't get as far as being sent again, the user has to hear that it won't go out.
        let unsent = payload.isToBeSentAgain ? Self.unsentAgain(emailId: emailId, drafts: drafts, sent: sent) : nil

        if case .canceledNow = standing, !payload.hasBeenAsked {
            // Durable before the submission, the only other proof of the cancel, is destroyed.
            let recorded = try await recordConfirmedCancel(
                cancel, submissionId: submissionId, emailId: emailId, restorePatch: patch, unsent: unsent,
                isReported: isAsked, hold: hold
            )
            guard recorded.isCurrent else { return nil }
            if let restore = recorded.restore {
                // Failing that, the outbox sends it.
                try? await moveAndDestroy(restore, patch: patch, emailId: emailId, submissionId: submissionId)
            }
            return .canceled(restoredEmailId: emailId)
        }

        // What is stored may be from the middle of a sync, so this goes by what the server says now.
        for _ in 0..<5 {
            let (isCurrent, sentAfter) = try await database.reader.read { [accountId] db in
                (try Self.current(cancel, in: db) != nil, try Self.lastAckedOrder(accountId: accountId, in: db))
            }
            guard isCurrent else { return nil }

            // The email first: sending it again changes it, which `ifInState` then notices.
            let check = try await client.getEmails(accountId: accountId, ids: [emailId], properties: Self.emailProofProperties)
            let submissionIds = try await client.listSubmissionIds(
                accountId: accountId,
                filter: .condition(EmailSubmissionFilterCondition(emailIds: [emailId]))
            )
            let submissions = try await fetchSubmissionsChunked(ids: Array(Set(submissionIds).union([submissionId]))).list
            guard let email = check.list.first,
                  submissions.contains(where: { $0.id == submissionId }),
                  submissions.allSatisfy({ $0.undoStatus == .canceled })
            else { return try await settleOvertakenCancel(cancel, submissionId: submissionId, undone: undone) }
            let isDraft = email.keywords?[EmailKeyword.draft] == true
            func isIn(_ mailboxId: String?) -> Bool { mailboxId.map { email.mailboxIds?[$0] == true } ?? false }
            let isLeft = isDraft ? isIn(scheduled) : isIn(sent) && payload.isUndoSend
            // Moved, by an earlier try whose answer was lost, or by another client.
            let isMoved = isDraft && isIn(drafts) && !isIn(scheduled)
            guard isLeft || isMoved else {
                return try await settleOvertakenCancel(cancel, submissionId: submissionId, undone: undone)
            }

            var newState: String?
            if !isMoved {
                do {
                    let response = try await client.setEmails(
                        accountId: accountId, ifInState: check.state, update: [emailId: patch]
                    )
                    try response.throwIfAnyErrors()
                    newState = response.newState
                } catch JMAPError.methodError(let error) where error.type == .stateMismatch {
                    continue
                }
            }
            let recorded = try await Self.runUninterruptible { [self, newState] in
                try await recordConfirmedCancel(
                    cancel, submissionId: submissionId, emailId: emailId, restorePatch: isMoved ? nil : patch,
                    unsent: unsent, isReported: isAsked, hold: hold, moved: (newState, sentAfter)
                )
            }
            guard recorded.isCurrent else { return nil }
            // Nobody needs it any more, and the server forgets it by itself in time.
            _ = try? await client.setEmailSubmissions(accountId: accountId, destroy: [submissionId])
            return .canceled(restoredEmailId: emailId)
        }
        throw LocalDeferralSignal.overtaken
    }

    private func submission(_ id: String) async throws -> EmailSubmission? {
        try await client.getEmailSubmissions(accountId: accountId, ids: [id]).list.first
    }

    /// Asks the server to cancel, and what the submission was right before. Without a proper answer, asks how it
    /// stands; throws if that can't be told either, or it is still pending.
    private func askToCancel(_ submissionId: String) async throws -> Standing {
        let refusal: any Error
        do {
            var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.submission])
            let getId = try builder.add(
                method: "EmailSubmission/get", arguments: GetRequest(accountId: accountId, ids: [submissionId])
            )
            let setId = try builder.add(
                method: "EmailSubmission/set",
                arguments: EmailSubmissionSetRequest(
                    accountId: accountId, update: [submissionId: .cancelEmailSubmission()]
                )
            )
            let response = try await client.execute(builder.build())
            let answer: SetResponse<EmailSubmission> = try response.decodeResponse(
                SetResponse<EmailSubmission>.self, forCallId: setId, expectedMethod: "EmailSubmission/set"
            )
            let before: GetResponse<EmailSubmission> = try response.decodeResponse(
                GetResponse<EmailSubmission>.self, forCallId: getId, expectedMethod: "EmailSubmission/get"
            )
            if let error = answer.notUpdated?[submissionId] {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [submissionId: error], notDestroyed: [:])
            }
            switch Standing(before.list.first) {
            case .pending: return .canceledNow(emailId: before.list.first?.emailId ?? "")
            case .final: return .final
            default: break
            }
            refusal = JMAPError.codingError("The submission was not pending")
        } catch {
            if Self.isCannotUnsend(error) { return .final }
            refusal = error
        }
        guard let standing = try? Standing(await submission(submissionId)) else { throw refusal }
        if case .pending = standing { throw refusal }
        return standing
    }

    private static func isCannotUnsend(_ error: any Error) -> Bool {
        switch error as? JMAPError {
        case .methodError(let error): error.type == .cannotUnsend
        case .setErrors(_, let notUpdated, _): notUpdated.values.contains { $0.type == .cannotUnsend }
        default: false
        }
    }

    /// Moves the email to Drafts and destroys the canceled submission.
    private func moveAndDestroy(
        _ restore: PendingMutationRecord, patch: PatchObject, emailId: String, submissionId: String
    ) async throws {
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        _ = try builder.add(
            method: "EmailSubmission/set",
            arguments: EmailSubmissionSetRequest(accountId: accountId, destroy: [submissionId])
        )
        // Not ahead of an earlier queued change to the same email: the outbox sends both in order.
        var moveId: String?
        if try await !isBlocked(restore.id) {
            moveId = try builder.add(
                method: "Email/set",
                arguments: SetRequest<EmailCreate>(accountId: accountId, update: [emailId: patch])
            )
        }
        let response = try await client.execute(builder.build())
        var newState: String?
        if let moveId {
            let answer: SetResponse<Email> = try response.decodeResponse(
                SetResponse<Email>.self, forCallId: moveId, expectedMethod: "Email/set"
            )
            try answer.throwIfAnyErrors()
            newState = answer.newState
        }
        let now = configuration.now().timeIntervalSince1970
        let isMoved = moveId != nil
        try await database.writer.write { [accountId, newState] db in
            try Self.deleteSubmission(submissionId, accountId: accountId, in: db)
            // The outbox may have taken it up meanwhile; a failed one stays failed.
            guard isMoved, var current = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND state IN (?, ?, ?)",
                arguments: [
                    accountId, restore.id, PendingMutationState.queued.rawValue, PendingMutationState.inFlight.rawValue,
                    PendingMutationState.needsReconcile.rawValue,
                ]
            ) else { return }
            try Self.ack(&current, newState: newState, now: now, in: db)
            current.sentAfter = restore.sentAfter
            try current.update(db)
        }
    }

    private static func deleteSubmission(_ id: String, accountId: String, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?", arguments: [accountId, id]
        )
    }

    /// The unresolved sends the user has undone whose submission is `submissionId`.
    private static func undoneSends(of submissionId: String, accountId: String, in db: Database) throws -> [String] {
        try unresolvedSends(accountId: accountId, in: db)
            .filter { $0.payload.isCancelRequested && $0.payload.serverSubmissionId == submissionId }.map(\.row.id)
    }

    /// Nothing is left to cancel, or it can't be. Undone sends waiting on it end with `undoOutcome`.
    private func endCancel(_ cancel: PendingMutationRecord, undoOutcome: OutboxFailure.UndoOutcome? = nil) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard let current = try Self.current(cancel, in: db) else { return }
                if let undoOutcome, let submissionId = current.targetId {
                    for id in try Self.undoneSends(of: submissionId, accountId: accountId, in: db) {
                        try Self.refuseUndo(
                            accountId: accountId, mutationId: id, outcome: undoOutcome, now: now, in: db
                        )
                    }
                }
                try current.delete(db)
            }
        }
    }

    /// The submission is gone, or something has become of its email since it was canceled, which is left as it is.
    private func settleOvertakenCancel(
        _ cancel: PendingMutationRecord, submissionId: String, undone: [String]
    ) async throws -> CancelSubmissionResult? {
        var result: CancelSubmissionResult?
        for mutationId in undone {
            guard try await database.reader.read({ try Self.current(cancel, in: $0) }) != nil else { return nil }
            result = try await settleVanishedSubmission(mutationId: mutationId)
        }
        let isCurrent = try await database.writer.write { [accountId] db in
            guard let current = try Self.current(cancel, in: db) else { return false }
            try Self.deleteSubmission(submissionId, accountId: accountId, in: db)
            return try current.delete(db)
        }
        return isCurrent ? result ?? .noLongerScheduled : nil
    }

    /// Moves a canceled send back to Drafts.
    static func restorePatch(drafts: String, sent: String?, scheduled: String?) -> PatchObject {
        var patch = PatchObject()
        for mailboxId in [sent, scheduled].compactMap(\.self) {
            patch.setMailbox(mailboxId, included: false)
        }
        patch.setMailbox(drafts, included: true)
        patch.setKeyword(EmailKeyword.draft, present: true)
        return patch
    }

    /// Records a send canceled to go out again, should it get no further.
    static func unsentAgain(emailId: String, drafts: String, sent: String?) -> SubmitEmailPayload {
        SubmitEmailPayload(
            emailCreationId: makeClientId(prefix: "send"), existingServerEmailId: emailId,
            identityId: "", identityEmail: "", rcptTo: [], messageIdHeader: "", sendMode: .immediate,
            draftsMailboxId: drafts, sentMailboxId: sent ?? ""
        )
    }

    /// Call before `requestCancel`. Also notes which send of this app made the submission, if that still waits to
    /// hear how it went: once the submission is gone, a lookup would find only a draft, as if it had never been
    /// sent, and send it again.
    func noteCancel(of submissionId: String, emailId: String, isToBeSentAgain: Bool) async throws -> PendingMutationRecord {
        let (hasSends, header, envelopeJson) = try await database.reader.read { [accountId] db in
            (
                try !Self.unresolvedSends(accountId: accountId, in: db).isEmpty,
                try String.fetchOne(
                    db,
                    sql: "SELECT messageIdHeader FROM emails WHERE accountId = ? AND id = ?",
                    arguments: [accountId, emailId]
                ),
                try String.fetchOne(
                    db,
                    sql: "SELECT envelopeJson FROM email_submissions WHERE accountId = ? AND id = ?",
                    arguments: [accountId, submissionId]
                )
            )
        }
        var messageId = header.flatMap { $0.isEmpty ? nil : $0 }
        if hasSends, messageId == nil {
            messageId = try await fetchEmailsChunked(
                ids: [emailId], properties: [EmailProperty.id, EmailProperty.messageId]
            ).list.first?.messageId?.first.map(SyncRecordMapper.normalizeMessageID)
        }
        var recipients: Set<String>?
        if hasSends, messageId == nil {
            var envelope = envelopeJson.flatMap {
                try? JMAPCoding.makeDecoder().decode(Envelope.self, from: Data($0.utf8))
            }
            if envelope == nil {
                envelope = try await fetchSubmissionsChunked(ids: [submissionId]).list.first?.envelope
            }
            recipients = envelope.map { Set($0.rcptTo.map { MailAddress.key($0.email) }) }
        }

        let now = configuration.now()
        let attemptId = Self.registerLiveAttemptId()
        return try await database.writer.write { [accountId, messageId, recipients] db in
            let cancel = try Self.beginCancel(
                of: submissionId, isToBeSentAgain: isToBeSentAgain, attemptId: attemptId, accountId: accountId, now: now,
                in: db
            )
            let sends = try Self.unresolvedSends(accountId: accountId, in: db)
            // Every send makes an email of its own, with its own Message-ID.
            let its = sends.filter { _, payload in
                payload.serverSubmissionId == submissionId || payload.existingServerEmailId == emailId
                    || messageId.map {
                        SyncRecordMapper.normalizeMessageID(payload.messageIdHeader).caseInsensitiveCompare($0) == .orderedSame
                    } == true
            }
            for (row, payload) in its where payload.serverSubmissionId == nil {
                try Self.note(on: row, payload, now: now, in: db) { $0.serverSubmissionId = submissionId }
            }
            // With the email gone, only the recipients say whose it may be. That is no proof.
            guard its.isEmpty, messageId == nil else { return cancel }
            for (row, payload) in sends where payload.serverSubmissionId == nil && payload.requestStarted == true
                && payload.sendMode != .immediate
                && (recipients == nil || recipients == Set(payload.rcptTo.map(MailAddress.key))) {
                try Self.note(on: row, payload, now: now, in: db) { $0.mayHaveHadSubmission = true }
            }
            return cancel
        }
    }

    /// Call once a lookup has shown the email was not submitted: only then may a send that used up its
    /// retries be reported as not sent.
    private func giveUpIfOutOfRetries(_ row: PendingMutationRecord) async {
        guard isOutOfRetries(retryCount: row.retryCount, createdAt: row.createdAt) else { return }
        await markFailedShielded(row, error: row.lastError ?? "Exceeded max retries")
    }

    private func recordReconciledEmailAlreadySubmitted(
        _ row: PendingMutationRecord,
        payload: SubmitEmailPayload,
        serverEmailId: String?,
        newState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db) else { return }
                if let serverEmailId {
                    try IDMappingRecord(
                        accountId: accountId,
                        entityType: IDMappingEntityType.email.rawValue,
                        clientId: payload.emailCreationId,
                        serverId: serverEmailId,
                        createdAt: now
                    ).save(db)
                }

                try Self.queueRemovalOfReplacedDrafts(
                    of: payload.localDraftId, alsoAt: payload.previousDraftServerEmailId,
                    replacedBy: serverEmailId, accountId: accountId, now: now, in: db
                )
                if let localDraftId = payload.localDraftId {
                    try db.execute(
                        sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                        arguments: [accountId, localDraftId]
                    )
                }

                let isUndone = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)?
                    .isCancelRequested == true
                try Self.ack(&current, newState: newState, now: now, in: db)
                if isUndone {
                    current.state = PendingMutationState.failed.rawValue
                    current.attemptId = OutboxFailure.UndoOutcome.alreadySent.rawValue
                }
                try current.update(db)
            }
        }
    }

    private func deleteMutationRow(_ row: PendingMutationRecord) async throws {
        try await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                _ = try Self.current(row, in: db)?.delete(db)
            }
        }
    }

    private func findServerEmail(
        messageId normalizedMessageId: String,
        sinceEmailState: String?,
        preferring mailboxIds: [String] = []
    ) async throws -> (email: Email, state: String?)? {
        let properties = Self.emailProofProperties

        // Primary: Email/changes from preRequestState.
        if let sinceEmailState, !sinceEmailState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .email, sinceState: sinceEmailState)
                let candidateIds = Array(Set(changes.created + changes.updated))
                if !candidateIds.isEmpty {
                    let fetched = try await fetchEmailsChunked(ids: candidateIds, properties: properties)
                    if let matched = copy(of: normalizedMessageId, preferring: mailboxIds, in: fetched.list) {
                        return (matched, changes.finalState ?? fetched.state)
                    }
                }
                return nil
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                // Fall through to secondary fallback Email/query below.
            }
        }

        // Secondary fallback ONLY when preRequestState is absent or server returned cannotCalculateChanges.
        let bracketed = SyncRecordMapper.bracketedMessageID(normalizedMessageId)
        let queryResp = try await client.queryEmails(
            accountId: accountId,
            filter: .or([
                .condition(EmailFilterCondition(header: ["Message-ID", bracketed])),
                .condition(EmailFilterCondition(header: ["Message-ID", normalizedMessageId])),
            ]),
            limit: 10
        )
        guard !queryResp.ids.isEmpty else { return nil }
        let fetched = try await fetchEmailsChunked(ids: queryResp.ids, properties: properties)
        if let matched = copy(of: normalizedMessageId, preferring: mailboxIds, in: fetched.list) {
            return (matched, fetched.state)
        }
        return nil
    }

    /// The email with this Message-ID. A copy that shows the send went out comes first: one in
    /// `mailboxIds`, else one that isn't a draft.
    private func copy(of normalizedMessageId: String, preferring mailboxIds: [String], in emails: [Email]) -> Email? {
        let copies = emails.filter { emailMatchesMessageId($0, normalizedMessageId) }
        return copies.first { email in mailboxIds.contains { email.mailboxIds?[$0] == true } }
            ?? copies.first { $0.keywords?[EmailKeyword.draft] != true }
            ?? copies.first
    }

    /// Those of `submissions` that are for the email sought.
    private func matchSubmissions(
        _ submissions: [EmailSubmission],
        expectedEmailId: String?,
        normalizedMessageId: String
    ) async throws -> [EmailSubmission] {
        if let expectedEmailId {
            let direct = submissions.filter { $0.emailId == expectedEmailId }
            if !direct.isEmpty { return direct }
        }
        let emailIds = Array(Set(submissions.compactMap(\.emailId)))
        guard !emailIds.isEmpty else { return [] }
        let emailsResp = try await fetchEmailsChunked(
            ids: emailIds,
            properties: [EmailProperty.id, EmailProperty.messageId]
        )
        let matchingEmailIds = Set(
            emailsResp.list
                .filter { emailMatchesMessageId($0, normalizedMessageId) }
                .map(\.id)
        )
        return submissions.filter { $0.emailId.map(matchingEmailIds.contains) == true }
    }

    private func emailMatchesMessageId(_ email: Email, _ normalizedTarget: String) -> Bool {
        guard let ids = email.messageId else { return false }
        return ids.contains { SyncRecordMapper.normalizeMessageID($0).caseInsensitiveCompare(normalizedTarget) == .orderedSame }
    }

    private func collectAllChanges(
        for dataType: SyncDataType,
        sinceState: String
    ) async throws -> (created: [String], updated: [String], destroyed: [String], finalState: String?) {
        var cursor = sinceState
        var created: [String] = []
        var updated: [String] = []
        var destroyed: [String] = []
        var finalState: String?

        while true {
            let resp: ChangesResponse
            switch dataType {
            case .mailbox:
                resp = try await client.getMailboxChanges(accountId: accountId, sinceState: cursor)
            case .email:
                resp = try await client.getEmailChanges(accountId: accountId, sinceState: cursor)
            case .emailSubmission:
                resp = try await client.getEmailSubmissionChanges(accountId: accountId, sinceState: cursor)
            case .thread:
                resp = try await client.getThreadChanges(accountId: accountId, sinceState: cursor)
            case .identity:
                resp = try await client.getIdentityChanges(accountId: accountId, sinceState: cursor)
            case .contactCard:
                let result = try await client.getContactCardChanges(accountId: accountId, sinceState: cursor)
                guard case .available(let available) = result else {
                    return (created, updated, destroyed, finalState)
                }
                resp = available
            case .olderEmail, .threadSweep:
                return (created, updated, destroyed, finalState)
            }

            created.append(contentsOf: resp.created)
            updated.append(contentsOf: resp.updated)
            destroyed.append(contentsOf: resp.destroyed)
            finalState = resp.newState

            if !resp.hasMoreChanges || resp.newState == cursor {
                break
            }
            cursor = resp.newState
        }

        return (created, updated, destroyed, finalState)
    }

    // MARK: - Atomic Dequeue & Execution

    private enum ExecutionOutcome {
        case acked
        case retrying(serverAnswered: Bool)
        case deferredLocally
        case failed
    }

    private enum LocalDeferralSignal: Error {
        case holdUntil(Date)
        /// Mail changed under every attempt of a destroy.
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
                guard let next, var chosen = try PendingMutationRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, next.id]
                ) else {
                    return (nil, footprints)
                }

                // Snapshot current sync_states tokens BEFORE any network await.
                let stateRows = try SyncStateRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM sync_states WHERE accountId = ?",
                    arguments: [accountId]
                )
                var stateDict: [String: String] = [:]
                for s in stateRows {
                    if let token = s.stateToken, !token.isEmpty {
                        stateDict[s.dataType] = token
                    }
                }

                let preSnapshot: String?
                if let mutType = MutationType(rawValue: chosen.mutationType) {
                    switch mutType {
                    case .submitEmail:
                        var subDict: [String: String] = [:]
                        if let emailState = stateDict[SyncDataType.email.rawValue] {
                            subDict[SyncDataType.email.rawValue] = emailState
                        }
                        if let subState = stateDict[SyncDataType.emailSubmission.rawValue] {
                            subDict[SyncDataType.emailSubmission.rawValue] = subState
                        }
                        preSnapshot = PreRequestStateSnapshot(subDict).encodeToString()
                    default:
                        preSnapshot = stateDict[mutType.syncDataType.rawValue]
                    }
                } else {
                    preSnapshot = nil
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

    private func executeEmailPatch(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt EmailPatchPayload")
        }

        let (resolvedIds, resolvedPatch) = try await database.reader.read { db -> ([String], PatchObject) in
            let ids = try payload.emailIds.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
            }
            let patch = try Self.resolvePatchObjectMailboxIds(
                accountId: accountId,
                patches: payload.patches,
                in: db
            )
            return (ids, patch)
        }

        var updateMap: [String: PatchObject] = [:]
        for id in resolvedIds {
            updateMap[id] = resolvedPatch
        }

        let response = try await client.setEmails(accountId: accountId, update: updateMap)
        if let notUpdated = response.notUpdated, !notUpdated.isEmpty {
            let nonNotFound = notUpdated.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: nonNotFound, notDestroyed: [:])
            }
        }

        try await markAcked(row, newState: response.newState)
    }

    private func executeEmailDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt EmailDestroyPayload")
        }

        let session = try await client.discoverSession()
        let limit = min(session.maxObjectsInGet, session.maxObjectsInSet)
        let (ids, sources) = try await database.reader.read { [accountId] db in
            (
                try Self.resolveMappedIds(accountId: accountId, entityType: .email, ids: payload.emailIds, in: db),
                try Self.destroySources(payload, targetId: row.targetId, accountId: accountId, in: db)
            )
        }
        let destroyed = Set(payload.destroyedIds ?? [])
        var newState: String?
        var refused: [String: JMAPSetError] = [:]
        // A refusal in one chunk doesn't hold back the others.
        for chunk in JMAPRequestChunker.chunkIDs(ids.filter { !destroyed.contains($0) }, maxObjectsInGet: limit)
        where !chunk.isEmpty {
            let outcome = try await destroyIfStillThere(chunk, from: sources)
            // What the server has done is noted at once, whatever happens next.
            try await record(outcome, of: row)
            newState = outcome.newState ?? newState
            refused.merge(outcome.refused) { $1 }
        }
        try await restoreSpared(of: row, limit: limit)
        if !refused.isEmpty {
            throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: refused)
        }

        try await markAcked(row, newState: newState)
    }

    private struct DestroyOutcome {
        var newState: String?
        var destroyed: [String] = []
        /// Kept, each as the server has it after the change.
        var spared: [(email: Email, mailboxIds: Set<String>)] = []
        var refused: [String: JMAPSetError] = [:]
    }

    /// Destroys those of `ids` still only where they were deleted from. One also filed elsewhere is only
    /// taken out of there, and one moved away is left alone. `ifInState` closes the gap between check and
    /// change. Safe to repeat.
    private func destroyIfStillThere(_ ids: [String], from sources: Set<String>) async throws -> DestroyOutcome {
        for _ in 0..<5 {
            let check = try await client.getEmails(
                accountId: accountId,
                ids: ids,
                properties: [EmailProperty.id, EmailProperty.mailboxIds, EmailProperty.keywords, EmailProperty.receivedAt]
            )

            var outcome = DestroyOutcome()
            var destroy: [String] = []
            var unfile: [String: PatchObject] = [:]
            for email in check.list {
                let mailboxIds = Set((email.mailboxIds ?? [:]).filter(\.value).keys)
                if !mailboxIds.isEmpty, mailboxIds.isSubset(of: sources) {
                    destroy.append(email.id)
                    continue
                }
                let leaving = mailboxIds.intersection(sources)
                if !leaving.isEmpty {
                    var patch = PatchObject()
                    for mailboxId in leaving {
                        patch.setMailbox(mailboxId, included: false)
                    }
                    unfile[email.id] = patch
                }
                outcome.spared.append((email, mailboxIds.subtracting(leaving)))
            }

            if !destroy.isEmpty || !unfile.isEmpty {
                do {
                    let response = try await client.setEmails(
                        accountId: accountId,
                        ifInState: check.state,
                        update: unfile.isEmpty ? nil : unfile,
                        destroy: destroy.isEmpty ? nil : destroy
                    )
                    outcome.newState = response.newState
                    outcome.refused = (response.notDestroyed ?? [:])
                        .merging(response.notUpdated ?? [:]) { $1 }
                        .filter { $0.value.type != .notFound }
                } catch JMAPError.methodError(let error) where error.type == .stateMismatch {
                    continue
                }
            }

            // A refused one is still to be done.
            outcome.destroyed = destroy.filter { outcome.refused[$0] == nil } + check.notFound
            outcome.spared.removeAll { outcome.refused[$0.email.id] != nil }
            return outcome
        }
        throw LocalDeferralSignal.overtaken
    }

    /// Writes down what was destroyed, and drops the spared from what the row deletes locally, noting
    /// which of them have to be stored again.
    private func record(_ outcome: DestroyOutcome, of row: PendingMutationRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        let window = configuration.rollingWindowSeconds
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      var payload = StorageJSON.decode(EmailDestroyPayload.self, from: current.payloadJson)
                else { return }
                let spared = Set(outcome.spared.map(\.email.id))
                let resolved = try Self.resolveMappedIds(
                    accountId: accountId, entityType: .email, ids: payload.emailIds, in: db
                )
                payload.emailIds = zip(payload.emailIds, resolved).filter { !spared.contains($0.1) }.map(\.0)
                payload.destroyedIds = (payload.destroyedIds ?? []) + outcome.destroyed
                payload.sparedIds = Array(Set(payload.sparedIds ?? []).union(spared))

                if !spared.isEmpty {
                    let stored = Dictionary(uniqueKeysWithValues: try EmailFlags.fetch(
                        accountId: accountId, ids: Array(spared), in: db
                    ).map { ($0.id, StorageJSON.parseMailboxIDs(from: $0.mailboxIdsJson)) })
                    // Mail that was never here is only stored if it would have been anyway.
                    var policy: EagerSyncPolicy?
                    if payload.isServerOnly == true {
                        let cutoff = try Double.fetchOne(
                            db,
                            sql: "SELECT oldestEagerSyncDate FROM sync_states WHERE accountId = ? AND dataType = ?",
                            arguments: [accountId, SyncDataType.email.rawValue]
                        ) ?? now - window
                        policy = try EagerSyncPolicy(accountId: accountId, cutoff: cutoff, in: db)
                    }
                    var restoreIds = payload.restoreIds ?? []
                    for (email, mailboxIds) in outcome.spared {
                        let isWanted: Bool
                        if let storedIds = stored[email.id] {
                            isWanted = storedIds != mailboxIds
                        } else if let policy {
                            let keywords = email.keywords ?? [:]
                            isWanted = policy.includes(
                                receivedAt: email.receivedAt?.timeIntervalSince1970 ?? 0,
                                mailboxIds: mailboxIds,
                                isPinned: keywords[EmailKeyword.flagged] == true || keywords["$pinned"] == true
                            )
                        } else {
                            isWanted = true
                        }
                        if isWanted {
                            restoreIds.append(email.id)
                        }
                    }
                    payload.restoreIds = restoreIds
                }
                current.payloadJson = StorageJSON.encode(payload)
                current.updatedAt = now
                try current.update(db)
            }
        }
    }

    /// Stores the spared mail that isn't stored as it now is. A sync overtaking the response only has it
    /// asked for again: what was destroyed stays done.
    private func restoreSpared(of row: PendingMutationRecord, limit: Int) async throws {
        let ids = try await database.reader.read { [accountId] db in
            try String.fetchOne(
                db,
                sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            ).flatMap { StorageJSON.decode(EmailDestroyPayload.self, from: $0)?.restoreIds }
        } ?? []

        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            var isStored = false
            for _ in 0..<5 where !isStored {
                let syncedState = try await database.reader.read { [accountId] db in
                    try FetchGuard.stateToken(accountId: accountId, in: db)
                }
                let fetched = try await client.getEmails(
                    accountId: accountId, ids: chunk, properties: SyncEmailProperties.metadata
                )
                let records = fetched.list.map {
                    SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false)
                }
                isStored = try await database.writer.write { [accountId, projector] db in
                    guard try FetchGuard.isCurrent(
                        since: syncedState, responseState: fetched.state, accountId: accountId, in: db
                    ) else { return false }
                    var affectedThreads = Set<String>()
                    for record in records {
                        try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                        affectedThreads.insert(record.threadId)
                    }
                    try MailboxCounts.serverHas(records, in: db)
                    if var current = try Self.current(row, in: db),
                       var payload = StorageJSON.decode(EmailDestroyPayload.self, from: current.payloadJson) {
                        let done = Set(chunk)
                        payload.restoreIds?.removeAll(where: done.contains)
                        current.payloadJson = StorageJSON.encode(payload)
                        try current.update(db)
                    }
                    if !affectedThreads.isEmpty {
                        affectedThreads.formUnion(try Self.rebasePendingMutations(
                            onto: .emails(records.map(\.id)), accountId: accountId, in: db
                        ))
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }
                    return true
                }
            }
            guard isStored else { throw LocalDeferralSignal.overtaken }
        }
    }

    private func postponeOvertaken(_ row: PendingMutationRecord) async {
        let now = configuration.now().timeIntervalSince1970
        try? await Self.runUninterruptible { [database, configuration] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      var payload = StorageJSON.decode(EmailDestroyPayload.self, from: current.payloadJson)
                else { return }
                let times = (payload.timesOvertaken ?? 0) + 1
                payload.timesOvertaken = times
                current.payloadJson = StorageJSON.encode(payload)
                current.state = PendingMutationState.queued.rawValue
                current.inFlightSince = nil
                current.nextAttemptAt = now + min(
                    configuration.outboxMaxRetryDelay,
                    configuration.outboxBaseRetryDelay * pow(2.0, Double(times - 1))
                )
                current.lastError = "Mail kept changing"
                current.updatedAt = now
                try current.update(db)
            }
        }
    }

    private func executeMailboxCreate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxCreatePayload")
        }

        let resolvedParentId = try await database.reader.read { db in
            try payload.parentId.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: $0, in: db)
            }
        }

        let createObj = MailboxCreate(
            name: payload.name,
            parentId: resolvedParentId,
            role: nil,
            sortOrder: payload.sortOrder,
            isSubscribed: payload.isSubscribed
        )

        let stateBefore = try await database.reader.read { [accountId] db in
            try FetchGuard.stateToken(.mailbox, accountId: accountId, in: db)
        }
        let response = try await client.setMailboxes(
            accountId: accountId,
            create: [payload.clientId: createObj]
        )
        try response.throwIfAnyErrors()

        guard let created = response.created?[payload.clientId] else {
            throw JMAPError.invalidRequest("Mailbox/set create succeeded without returning created mailbox")
        }

        try await finalizeCreatedMailbox(
            row,
            clientId: payload.clientId,
            serverMailbox: created,
            localColor: payload.localColor,
            sidebarVisibility: payload.sidebarVisibility,
            newState: response.newState,
            stateBefore: stateBefore,
            responseState: response.newState
        )
    }

    private func executeMailboxUpdate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxUpdatePayload")
        }

        let (resolvedId, resolvedPatch) = try await database.reader.read { db -> (String, PatchObject) in
            let id = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
            var patches = payload.patches
            if case .string(let parentRef) = patches["parentId"] {
                let mappedParent = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: parentRef, in: db)
                patches["parentId"] = .string(mappedParent)
            }
            return (id, PatchObject(patches))
        }

        let response = try await client.setMailboxes(accountId: accountId, update: [resolvedId: resolvedPatch])
        if let notUpdated = response.notUpdated, !notUpdated.isEmpty {
            let nonNotFound = notUpdated.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: nonNotFound, notDestroyed: [:])
            }
        }

        try await markAcked(row, newState: response.newState)
    }

    private func executeMailboxDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxDestroyPayload")
        }

        let resolvedId = try await database.reader.read { db in
            try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
        }

        let response = try await client.setMailboxes(
            accountId: accountId,
            destroy: [resolvedId],
            onDestroyRemoveEmails: payload.onDestroyRemoveEmails
        )
        if let notDestroyed = response.notDestroyed, !notDestroyed.isEmpty {
            let nonNotFound = notDestroyed.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: nonNotFound)
            }
        }

        try await markAcked(row, newState: response.newState)
    }

    /// The one way a draft is uploaded. Builds it from `local_drafts` as it is now, and records the
    /// attempt before making it so that reconciliation can look it up.
    private func executeDraftSync(_ row: PendingMutationRecord) async throws {
        guard let localDraftId = row.targetId ?? StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson)?.localDraftId else {
            throw SyncEngineError.invalidOperation("Corrupt DraftSyncPayload")
        }
        guard !isWithdrawn(localDraftId) else {
            try await deleteMutationRow(row)
            return
        }

        let creationId = Self.makeClientId(prefix: "draft")
        let now = configuration.now().timeIntervalSince1970
        let attempt = try await database.writer.write {
            [accountId] db -> (LocalDraftRecord, String, IdentityRecord?, ComposeThreadingContext, String)? in
            guard let draft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, localDraftId]
            ), var current = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            ), try !Self.hasUnresolvedSend(accountId: accountId, localDraftId: localDraftId, in: db) else {
                return nil
            }
            guard let draftsId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.drafts, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.drafts)
            }
            // Whoever it is from by now, the draft keeps the address it says. With none, it has no From.
            var sender = try SenderIdentity.find(
                accountId: accountId, chosenId: draft.identityId,
                address: SenderIdentity.address(draft.fromEmail), in: db
            )
            if let address = SenderIdentity.address(draft.fromEmail) {
                sender = sender ?? IdentityRecord(accountId: accountId, id: draft.identityId ?? "", email: address)
                sender?.email = address
            } else if sender?.isWildcard == true {
                sender = nil
            }
            var payload = Self.draftPayload(of: current, localDraftId: localDraftId)
            let threading = try payload.threading ?? DraftSyncManager.resolveThreadingContext(
                accountId: accountId,
                inReplyToEmailId: draft.inReplyToEmailId,
                in: db
            )
            let messageId = DraftSyncManager.generateMessageID(senderEmail: sender?.email)
            payload.sentRevision = payload.revision
            payload.creationId = creationId
            payload.messageIdHeader = messageId
            current.payloadJson = StorageJSON.encode(payload)
            current.messageIdHeader = SyncRecordMapper.normalizeMessageID(messageId)
            current.updatedAt = now
            try current.update(db)
            return (draft, draftsId, sender, threading, messageId)
        }
        guard let (draft, draftsMailboxId, sender, threading, messageId) = attempt else {
            // Being sent, or sent or discarded while this was waiting.
            try await deleteMutationRow(row)
            return
        }

        let messageBuilder = DraftSyncManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: self,
            configuration: configuration
        )
        let emailCreate = await messageBuilder.buildEmailCreate(
            from: draft,
            identity: sender,
            mailboxId: draftsMailboxId,
            includeBccHeader: true,
            includeDraftKeyword: true,
            messageId: messageId,
            threading: threading
        )

        let setArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([
                creationId: try DraftSyncManager.encodeEmailCreateWithMessageId(emailCreate, messageId: messageId),
            ]),
        ]

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let callId = builder.addRaw(method: "Email/set", arguments: setArgs)
        let batchResp = try await client.execute(builder.build())
        let response: SetResponse<Email> = try batchResp.decodeResponse(
            SetResponse<Email>.self,
            forCallId: callId,
            expectedMethod: "Email/set"
        )
        if let notCreated = response.notCreated, !notCreated.isEmpty {
            throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
        }
        guard let created = response.created?[creationId] else {
            throw JMAPError.invalidRequest("Email/set draft create did not return created email")
        }

        // Discarded while the request was out?
        var isKept = false
        if !isWithdrawn(localDraftId) {
            isKept = try await finalizeDraftSync(
                row,
                localDraftId: localDraftId,
                creationId: creationId,
                serverEmailId: created.id,
                newState: response.newState
            )
        }
        if !isKept {
            try await destroyOrphanedDraft(created.id)
            try await deleteMutationRow(row)
        }
    }

    /// Destroys at once, so that it can't be synced back, falling back to the outbox. Throws if neither is
    /// done, so that the row stays and the copy is looked up again.
    private func destroyOrphanedDraft(_ emailId: String) async throws {
        try? await database.writer.write { [accountId, projector] db in
            let threads = try EmailRecord.deleteEmails(accountId: accountId, ids: [emailId], in: db)
            if !threads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: threads, in: db)
            }
        }
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let callId = builder.addRaw(
            method: "Email/set",
            arguments: ["accountId": .string(accountId), "destroy": .array([.string(emailId)])]
        )
        let response: SetResponse<Email>? = try? await client.execute(builder.build()).decodeResponse(
            SetResponse<Email>.self,
            forCallId: callId,
            expectedMethod: "Email/set"
        )
        if response?.destroyed?.contains(emailId) != true {
            _ = try await deletePermanently(emailIds: [emailId], from: .drafts)
        }
    }

    private func executeSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt SubmitEmailPayload")
        }

        if payload.isCancelRequested {
            // Cancel intent arrived before sending -> drop cleanly without sending!
            await dropUndoneSend(row)
            return
        }
        payload = try await withCurrentIdentity(payload, row: row)

        let now = configuration.now()
        let session = try await client.discoverSession()
        let maxDelayedSend = session.maxDelayedSend(for: accountId)

        let envelope: Envelope
        let isScheduled: Bool
        var isHeld = false
        switch payload.sendMode {
        case .immediate:
            envelope = try Envelope.validated(
                mailFrom: EnvelopeAddress(email: payload.identityEmail),
                rcptTo: payload.rcptTo.map { .rcptTo($0) }
            )
            isScheduled = false

        case .undoSend(let undoDeadline, _):
            let releaseAt = payload.sendMode.releaseAt ?? undoDeadline
            let remaining = Int(ceil(releaseAt.timeIntervalSince(now)))
            if remaining > 0 {
                if maxDelayedSend > 0 {
                    let clamped = min(remaining, maxDelayedSend)
                    isHeld = true
                    envelope = try Envelope.holdFor(
                        seconds: clamped,
                        mailFrom: payload.identityEmail,
                        rcptTo: payload.rcptTo
                    )
                } else {
                    // Server does not support FUTURERELEASE: hold locally until the release time.
                    throw LocalDeferralSignal.holdUntil(releaseAt)
                }
            } else {
                // Undo window already elapsed while offline/held and was not canceled -> send immediately.
                envelope = try Envelope.validated(
                    mailFrom: EnvelopeAddress(email: payload.identityEmail),
                    rcptTo: payload.rcptTo.map { .rcptTo($0) }
                )
            }
            isScheduled = false

        case .scheduled(let targetDate):
            if targetDate > now {
                guard maxDelayedSend > 0 else {
                    throw SyncEngineError.delayedSendNotSupported
                }
                let maxDate = now.addingTimeInterval(TimeInterval(maxDelayedSend))
                let clampedDate = min(targetDate, maxDate)
                envelope = try Envelope.holdUntil(
                    date: clampedDate,
                    mailFrom: payload.identityEmail,
                    rcptTo: payload.rcptTo
                )
                isScheduled = true
                isHeld = true
            } else {
                envelope = try Envelope.validated(
                    mailFrom: EnvelopeAddress(email: payload.identityEmail),
                    rcptTo: payload.rcptTo.map { .rcptTo($0) }
                )
                isScheduled = false
            }
        }

        let subCreationId = "sub-\(row.id.prefix(8))"
        let onSuccessPatch: PatchObject
        if isScheduled {
            var patch = PatchObject()
            if let scheduledMb = payload.scheduledMailboxId {
                patch.setMailbox(payload.draftsMailboxId, included: false)
                patch.setMailbox(scheduledMb, included: true)
            }
            onSuccessPatch = patch
        } else {
            var patch = PatchObject()
            patch.setMailbox(payload.draftsMailboxId, included: false)
            patch.setMailbox(payload.sentMailboxId, included: true)
            patch.setKeyword(EmailKeyword.draft, present: false)
            onSuccessPatch = patch
        }

        let submissionCreate: EmailSubmissionCreate
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        var emailCallId: String?

        if let existingEmailId = payload.existingServerEmailId {
            submissionCreate = EmailSubmissionCreate(
                identityId: payload.identityId,
                emailId: existingEmailId,
                envelope: envelope
            )
        } else if let emailCreate = payload.emailCreate {
            let createJSON = try DraftSyncManager.encodeEmailCreateWithMessageId(
                emailCreate,
                messageId: payload.messageIdHeader
            )
            let emailSetArgs: [String: JSONValue] = [
                "accountId": .string(accountId),
                "create": .object([payload.emailCreationId: createJSON]),
            ]
            emailCallId = builder.addRaw(method: "Email/set", arguments: emailSetArgs)
            submissionCreate = EmailSubmissionCreate(
                identityId: payload.identityId,
                emailId: JMAPCreationId.reference(payload.emailCreationId),
                envelope: envelope
            )
        } else {
            throw SyncEngineError.invalidOperation("SubmitEmailPayload missing both existingServerEmailId and emailCreate")
        }

        let subSetReq = EmailSubmissionSetRequest(
            accountId: accountId,
            create: [subCreationId: submissionCreate],
            onSuccessUpdateEmail: onSuccessPatch.isEmpty
                ? nil
                : [JMAPCreationId.reference(subCreationId): onSuccessPatch]
        )
        let subCallId = try builder.add(method: "EmailSubmission/set", arguments: subSetReq)

        // The last chance to honor an undo: nothing is sent once one has reached the row.
        switch try await beginSubmitRequest(row) {
        case .begun: break
        case .submitted: return
        case .undone:
            await dropUndoneSend(row)
            return
        }

        let batchResponse = try await client.execute(builder.build())

        var createdServerEmailId = payload.existingServerEmailId
        if let emailCallId {
            let emailResp: SetResponse<Email> = try batchResponse.decodeResponse(
                SetResponse<Email>.self,
                forCallId: emailCallId,
                expectedMethod: "Email/set"
            )
            if let notCreated = emailResp.notCreated, !notCreated.isEmpty {
                throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
            }
            createdServerEmailId = emailResp.created?[payload.emailCreationId]?.id ?? createdServerEmailId
        }

        let subResp: SetResponse<EmailSubmission>
        let createdSub: EmailSubmission
        do {
            subResp = try batchResponse.decodeResponse(
                SetResponse<EmailSubmission>.self,
                forCallId: subCallId,
                expectedMethod: "EmailSubmission/set"
            )
            if let notCreated = subResp.notCreated, !notCreated.isEmpty {
                throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
            }
            try subResp.throwIfAnyErrors()
            guard let created = subResp.created?[subCreationId] else {
                // An answer that says neither way, so reconcile rather than call it refused.
                throw JMAPError.codingError("EmailSubmission/set create returned no created object")
            }
            createdSub = created
        } catch {
            // The email exists on the server but was not submitted: reuse it instead of creating another.
            if emailCallId != nil, let createdServerEmailId {
                try await recordCreatedDraft(row: row, serverEmailId: createdServerEmailId)
            }
            throw error
        }

        let resolvedSub = EmailSubmission(
            id: createdSub.id,
            identityId: createdSub.identityId ?? payload.identityId,
            emailId: createdSub.emailId ?? createdServerEmailId,
            threadId: createdSub.threadId,
            envelope: createdSub.envelope ?? envelope,
            sendAt: createdSub.sendAt ?? now,
            undoStatus: createdSub.undoStatus ?? (isHeld ? .pending : .final),
            deliveryStatus: createdSub.deliveryStatus,
            dsnBlobIds: createdSub.dsnBlobIds,
            mdnBlobIds: createdSub.mdnBlobIds
        )

        try await recordReconciledSubmission(
            row,
            payload: payload,
            submission: resolvedSub,
            newState: subResp.newState
        )
    }

    private func recordCreatedDraft(row: PendingMutationRecord, serverEmailId: String) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      let payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return }
                current.payloadJson = StorageJSON.encode(payload.reusingServerEmail(serverEmailId))
                current.updatedAt = now
                try current.update(db)
                try Self.queueRemovalOfReplacedDrafts(
                    of: payload.localDraftId, alsoAt: payload.previousDraftServerEmailId,
                    replacedBy: serverEmailId, accountId: accountId, now: now, in: db
                )
                if let localDraftId = payload.localDraftId {
                    try db.execute(
                        sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                        arguments: [serverEmailId, now, accountId, localDraftId]
                    )
                }
            }
        }
    }

    // MARK: - Error Classification & State Updates

    private func handleExecutionError(
        _ error: any Error,
        row: PendingMutationRecord,
        type: MutationType
    ) async -> ExecutionOutcome {
        let verdict = Self.verdict(on: error)
        guard verdict != .refused else {
            let refusal = type == .submitEmail && SenderIdentity.isRefused(by: error)
                ? await handleRefusedSender(row) : nil
            if refusal == .requeued { return .deferredLocally }
            var rejectedCreationIds: Set<String> = []
            if case .setErrors(let notCreated, _, _) = error as? JMAPError {
                rejectedCreationIds = Set(notCreated.keys)
            }
            await markFailedShielded(
                row,
                error: String(describing: error),
                rejectedCreationIds: rejectedCreationIds,
                lostBlobs: Self.lostBlobs(in: error),
                isSenderUnavailable: refusal == .unavailable
            )
            return .failed
        }
        return await handleTransientOrUncertainError(
            message: String(describing: error),
            retryAfter: Self.retryAfter(of: error),
            countsTowardLimit: verdict == .serverTrouble,
            row: row,
            type: type
        )
    }

    private func handleTransientOrUncertainError(
        message: String,
        retryAfter: TimeInterval?,
        countsTowardLimit: Bool,
        row: PendingMutationRecord,
        type: MutationType
    ) async -> ExecutionOutcome {
        let now = configuration.now().timeIntervalSince1970
        let nextRetryCount = row.retryCount + (countsTowardLimit ? 1 : 0)

        // Enforce retry cap on ALL mutation types (idempotent AND non-idempotent) so no poison pill
        // can retry forever and block the outbox!
        // Except for `submitEmail`: the server may have taken it, so reconciliation decides.
        if countsTowardLimit, isOutOfRetries(retryCount: nextRetryCount, createdAt: row.createdAt), type != .submitEmail,
           await !mayOweRemoval(row) {
            await markFailedShielded(row, error: message)
            return .failed
        }

        let delay = retryDelay(retryCount: nextRetryCount, retryAfter: retryAfter, countsTowardLimit: countsTowardLimit)

        // CRITICAL: For non-idempotent creates & submitEmail, a transport/5xx error may have occurred
        // AFTER the server committed (e.g. commitThenDrop). Transition to `needsReconcile` so the
        // next flush checks server state before ever retrying!
        let nextState: PendingMutationState = type.isIdempotentPatchOrDestroy ? .queued : .needsReconcile

        let unsent = try? await Self.runUninterruptible { [database] in
            try await database.writer.write { db -> PendingMutationRecord? in
                guard var current = try Self.current(row, in: db) else { return nil }
                // A send that failed before its request has nothing to look up, which could even leave it
                // unconfirmed.
                let isUnsent = type == .submitEmail
                    && StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                        .map { $0.requestStarted != true && !$0.isCancelRequested && !$0.mustNotBeSent } == true
                current.state = (isUnsent ? .queued : nextState).rawValue
                current.inFlightSince = nil
                current.retryCount = nextRetryCount
                current.nextAttemptAt = now + delay
                current.lastError = message
                current.updatedAt = now
                try current.update(db)
                return isUnsent ? current : nil
            }
        }
        if let unsent = unsent ?? nil { await giveUpIfOutOfRetries(unsent) }
        return .retrying(serverAnswered: countsTowardLimit)
    }

    private func markAcked(_ row: PendingMutationRecord, newState: String?) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db) else { return }
                try Self.ack(&current, newState: newState, now: now, in: db)
                try current.update(db)
            }
        }
    }

    /// The highest number given so far to an acknowledgement. `sentAfter` counts too: the acknowledgement it
    /// is from may be pruned already, and its number must not be given again.
    static func lastAckedOrder(accountId: String, in db: Database) throws -> Int64 {
        try Int64.fetchOne(
            db,
            sql: "SELECT MAX(MAX(ifnull(ackedOrder, 0), ifnull(sentAfter, 0))) FROM pending_mutations WHERE accountId = ?",
            arguments: [accountId]
        ) ?? 0
    }

    private static func ack(
        _ row: inout PendingMutationRecord, newState: String?, now: Double, in db: Database
    ) throws {
        row.state = PendingMutationState.acked.rawValue
        row.ackedNewState = newState
        row.ackedOrder = try lastAckedOrder(accountId: row.accountId, in: db) + 1
        row.inFlightSince = nil
        row.lastError = nil
        row.updatedAt = now
    }

    private func markFailedShielded(
        _ row: PendingMutationRecord,
        error: String,
        rejectedCreationIds: Set<String> = [],
        lostBlobs: Set<String> = [],
        isSenderUnavailable: Bool = false
    ) async {
        try? await markFailed(
            row, error: error, rejectedCreationIds: rejectedCreationIds, lostBlobs: lostBlobs,
            isSenderUnavailable: isSenderUnavailable
        )
    }

    /// Marks `row`, if still in that attempt, as `.failed` (shielded from cancellation), cascades failure to any
    /// dependents of a failed `mailboxCreate` (removing the optimistic mailbox row), and reverts
    /// stale optimistic local state.
    ///
    /// On `failed` rows, `nextAttemptAt` means the local state is not yet restored, and an
    /// `attemptId` of one of the unreported markers that the user has not been told.
    private func markFailed(
        _ row: PendingMutationRecord,
        error: String,
        rejectedCreationIds: Set<String>,
        lostBlobs: Set<String>,
        isSenderUnavailable: Bool
    ) async throws {
        let mutationId = row.id
        let now = configuration.now().timeIntervalSince1970
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let restored = try await Self.runUninterruptible { [database, accountId, projector] in
            try await database.writer.write { db -> String? in
                guard var existing = try Self.current(row, in: db) else { return nil }
                // Whatever this attempt met with, the send was submitted by then.
                if existing.parsedState == .inFlight, existing.mutationType == MutationType.submitEmail.rawValue,
                   StorageJSON.decode(SubmitEmailPayload.self, from: existing.payloadJson)?.mustNotBeSent == true {
                    try Self.leaveToLookup(&existing, now: now, in: db)
                    return nil
                }
                let recovery = try Self.planSendRecovery(
                    existing, rejectedCreationIds: rejectedCreationIds, now: now, in: db
                )

                // An undone send that did not go out is what the user asked for, not a failure.
                let undone = try Self.submitPayload(accountId: accountId, mutationId: mutationId, in: db)
                let isUndone = undone?.isCancelRequested == true

                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?,
                            nextAttemptAt = ?, attemptId = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.failed.rawValue,
                        error,
                        now,
                        now,
                        isUndone ? OutboxFailure.UndoOutcome.canceled.rawValue : Self.unreportedFailureMarker,
                        accountId,
                        mutationId,
                    ]
                )

                if isSenderUnavailable, var payload = undone {
                    payload.isSenderUnavailable = true
                    try db.execute(
                        sql: "UPDATE pending_mutations SET payloadJson = ? WHERE accountId = ? AND id = ?",
                        arguments: [StorageJSON.encode(payload), accountId, mutationId]
                    )
                }

                // Cascade-fail dependents of a failed `mailboxCreate` and remove its optimistic mailbox
                // row. A dependent can itself create a mailbox with dependents of its own.
                var failedCreates = [existing]
                while let failed = failedCreates.popLast() {
                    guard failed.mutationType == MutationType.mailboxCreate.rawValue,
                          let payload = StorageJSON.decode(MailboxCreatePayload.self, from: failed.payloadJson)
                    else { continue }
                    try db.execute(
                        sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                        arguments: [accountId, payload.clientId]
                    )

                    // Remove references to the non-existent optimistic client mailbox ID from local emails.
                    let affectedEmailIds = try String.fetchAll(
                        db,
                        sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                        arguments: [accountId, payload.clientId]
                    )
                    var affectedThreads = Set<String>()
                    for var email in try EmailFlags.fetch(accountId: accountId, ids: affectedEmailIds, in: db) {
                        if try email.update(
                            keywords: email.keywords,
                            mailboxIds: email.mailboxIds.subtracting([payload.clientId]),
                            accountId: accountId,
                            in: db
                        ) {
                            affectedThreads.insert(email.threadId)
                        }
                    }
                    if !affectedThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }

                    // Cascade-fail all mutations depending on this failed clientId.
                    let dependents = try PendingMutationRecord.fetchAll(
                        db,
                        sql: """
                            SELECT * FROM pending_mutations
                            WHERE accountId = ? AND dependsOnClientId = ? AND state IN (?, ?, ?)
                        """,
                        arguments: [
                            accountId,
                            payload.clientId,
                            PendingMutationState.queued.rawValue,
                            PendingMutationState.inFlight.rawValue,
                            PendingMutationState.needsReconcile.rawValue,
                        ]
                    )
                    for dependent in dependents {
                        try db.execute(
                            sql: """
                                UPDATE pending_mutations
                                SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?,
                                    nextAttemptAt = ?, attemptId = ?
                                WHERE accountId = ? AND id = ?
                            """,
                            arguments: [
                                PendingMutationState.failed.rawValue,
                                "Parent mailbox creation failed: \(error)",
                                now,
                                now,
                                Self.unreportedFailureMarker,
                                accountId,
                                dependent.id,
                            ]
                        )
                    }
                    failedCreates += dependents
                }

                // What was saved since a refused upload read the draft is still owed.
                if existing.mutationType == MutationType.draftSync.rawValue,
                   let payload = StorageJSON.decode(DraftSyncPayload.self, from: existing.payloadJson),
                   payload.messageIdHeader != nil, payload.isOutdated {
                    try Self.oweDraftUpload(
                        accountId: accountId, localDraftId: payload.localDraftId,
                        threading: payload.threading, notBefore: nil, now: now, in: db
                    )
                }

                if let undone, isUndone {
                    let draftId = try Self.restoreUndoneDraft(
                        accountId: accountId, payload: undone, serverEmailId: undone.existingServerEmailId,
                        idleDelay: idleDelay, now: now, in: db
                    )
                    if let draftId {
                        try Self.handleLostBlobs(lostBlobs, ofDraft: draftId, accountId: accountId, now: now, in: db)
                    }
                    return draftId
                }
                try recovery.localDraft?.save(db)
                // After that: it is the stored draft that is uploaded again.
                if let draftId = existing.targetId {
                    try Self.handleLostBlobs(lostBlobs, ofDraft: draftId, accountId: accountId, now: now, in: db)
                }
                if let upload = recovery.upload {
                    try Self.oweDraftUpload(
                        accountId: accountId, localDraftId: upload.localDraftId,
                        threading: upload.threading, notBefore: nil, now: now, in: db
                    )
                }
                return nil
            }
        }
        if let restored {
            setRetired(false, draft: restored)
        }

        await restoreFailedMutations()
    }

    private struct SendRecovery {
        var localDraft: LocalDraftRecord?
        var upload: DraftSyncPayload?
    }

    /// A failed send must leave the email where the user can get at it: the local draft, plus a copy
    /// in Drafts unless the server already has one or has refused the content.
    private static func planSendRecovery(
        _ row: PendingMutationRecord,
        rejectedCreationIds: Set<String>,
        now: Double,
        in db: Database
    ) throws -> SendRecovery {
        var recovery = SendRecovery()
        let accountId = row.accountId
        guard row.mutationType == MutationType.submitEmail.rawValue,
              let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
              let localDraftId = payload.localDraftId
        else { return recovery }
        let storedDraft = try LocalDraftRecord.fetchOne(
            db,
            sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
            arguments: [accountId, localDraftId]
        )
        // Sends queued by earlier versions have no local draft any more: rebuild it from the payload.
        var draft = storedDraft ?? payload.draft ?? payload.emailCreate.map {
            Self.localDraft(from: $0, payload: payload, clientId: localDraftId, accountId: accountId)
        }
        if let serverEmailId = payload.existingServerEmailId {
            draft?.serverEmailId = serverEmailId
        }
        draft?.updatedAt = now
        recovery.localDraft = draft
        guard payload.existingServerEmailId == nil, let draft else { return recovery }

        // Refused content would only be refused again.
        if rejectedCreationIds.contains(payload.emailCreationId) { return recovery }

        // The upload is built from the local draft, which unlike the send payload still has Bcc. It goes
        // from the address the send used.
        recovery.localDraft?.identityId = payload.identityId
        recovery.localDraft?.fromEmail = payload.identityEmail
        if draft.serverEmailId?.isEmpty != false {
            recovery.localDraft?.serverEmailId = payload.previousDraftServerEmailId
        }
        recovery.upload = DraftSyncPayload(
            localDraftId: localDraftId,
            threading: ComposeThreadingContext(
                inReplyTo: payload.emailCreate?.inReplyTo ?? [],
                references: payload.emailCreate?.references ?? []
            )
        )
        return recovery
    }

    private static func localDraft(
        from email: EmailCreate,
        payload: SubmitEmailPayload,
        clientId: String,
        accountId: String
    ) -> LocalDraftRecord {
        func values(_ addresses: [EmailAddress]?) -> [EmailAddressValue] {
            (addresses ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        }
        let visible = Set(((email.to ?? []) + (email.cc ?? [])).map { MailAddress.key($0.email) })
        let attachments = (email.attachments ?? []).compactMap { part in
            part.blobId.map {
                EmailAttachmentValue(
                    blobId: $0,
                    name: part.name,
                    type: part.type ?? "application/octet-stream",
                    size: part.size ?? 0,
                    cid: part.cid,
                    disposition: part.disposition
                )
            }
        }
        return LocalDraftRecord(
            accountId: accountId,
            clientId: clientId,
            serverEmailId: payload.previousDraftServerEmailId,
            identityId: payload.identityId,
            subject: email.subject ?? "",
            toJson: StorageJSON.encode(values(email.to)),
            ccJson: StorageJSON.encode(values(email.cc)),
            // Bcc is only on the envelope.
            bccJson: StorageJSON.encode(
                payload.rcptTo.filter { !visible.contains(MailAddress.key($0)) }.map { EmailAddressValue(email: $0) }
            ),
            bodyMarkdown: email.bodyValues?["text"]?.value ?? "",
            bodyHtml: email.bodyValues?["html"]?.value,
            attachmentsJson: StorageJSON.encode(attachments),
            fromEmail: payload.identityEmail
        )
    }

    /// Failed mutations the user has not been told about. Derived from the database each time: an
    /// email with only a local draft stays listed until it gets a server copy, is sent or is discarded.
    /// Emails still uploading or sending are left for later.
    public func unreportedFailures() async throws -> [OutboxFailure] {
        try await database.writer.write { [self, accountId] db in
            let held = heldRows.withLock { Set($0.values.joined()) }
            let untold = try Self.untoldOutcomes(accountId: accountId, except: held, in: db)
            try Self.markReported(ids: untold.settledIds, accountId: accountId, in: db)
            return untold.failures
        }
    }

    /// What can be told now. It also changes without its rows, e.g. when an upload finishes or an email arrives,
    /// so whoever wants to know when to ask observes this. Only reads, and next to nothing without untold rows.
    public static func untoldOutcomes(
        accountId: String, except held: Set<String> = [], in db: Database
    ) throws -> UntoldOutcomes {
        let untold = "accountId = ? AND state = ? AND attemptId IN (SELECT value FROM json_each(?))"
        let arguments: StatementArguments = [
            accountId, PendingMutationState.failed.rawValue, StorageJSON.encode(untoldMarkers),
        ]
        var result = UntoldOutcomes()
        // Selects little, so that an observer isn't woken by every change of a row.
        guard try Int.fetchOne(
            db, sql: "SELECT 1 FROM pending_mutations WHERE \(untold) LIMIT 1", arguments: arguments
        ) != nil else { return result }
        let rows = try PendingMutationRecord.fetchAll(
            db,
            sql: "SELECT * FROM pending_mutations WHERE \(untold) ORDER BY createdAt ASC, rowid ASC",
            arguments: arguments
        )
        let emailTypes = [MutationType.submitEmail.rawValue, MutationType.draftSync.rawValue]
        let unreported = rows.filter { $0.attemptId == unreportedFailureMarker }
        result.failures = unreported
            .filter { !emailTypes.contains($0.mutationType) }
            .map { OutboxFailure(ids: [$0.id], isUnsentEmail: false, draftId: nil, isLocalOnly: false) }

        for row in rows where row.attemptId == unconfirmedSendMarker && !held.contains(row.id) {
            let target = row.targetId ?? row.id
            // Not in Drafts until it has been uploaded.
            if try isSendOrUploadPending(target: target, accountId: accountId, in: db) { continue }
            guard let draft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, target]
            ) else {
                // Sent or discarded since.
                result.settledIds.append(row.id)
                continue
            }
            result.failures.append(OutboxFailure(
                ids: [row.id],
                isUnsentEmail: false,
                draftId: target,
                isLocalOnly: draft.serverEmailId?.isEmpty != false,
                unconfirmedSubject: draft.subject
            ))
        }

        let emailRows = Dictionary(grouping: unreported.filter { emailTypes.contains($0.mutationType) }) {
            $0.targetId ?? $0.id
        }
        // In a fixed order, so that the same outcomes compare equal.
        for (target, group) in emailRows.sorted(by: { $0.key < $1.key }) where held.isDisjoint(with: group.map(\.id)) {
            if try isSendOrUploadPending(target: target, accountId: accountId, in: db) { continue }

            let ids = group.map(\.id)
            // The draft may have been changed and sent again since the first.
            let send = group.last { $0.mutationType == MutationType.submitEmail.rawValue }
            let draft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, target]
            )
            let sent = send.flatMap { StorageJSON.decode(SubmitEmailPayload.self, from: $0.payloadJson) }
            let isLocalOnly = draft.map { $0.serverEmailId?.isEmpty != false } ?? false
            var isUnsent = draft != nil
            if !isUnsent, sent?.existingServerEmailId != nil {
                // Gone from here, it may have been sent, edited or deleted elsewhere: nothing to say, unless
                // it turns up.
                guard let isDraft = try isStillDraft(target, accountId: accountId, in: db) else { continue }
                isUnsent = isDraft
            }
            if isUnsent {
                result.failures.append(OutboxFailure(
                    ids: ids, isUnsentEmail: send != nil, draftId: target, isLocalOnly: isLocalOnly,
                    unavailableSender: sent?.isSenderUnavailable == true ? sent?.identityEmail : nil
                ))
            } else {
                // Sent or discarded since: nothing left to say.
                result.settledIds += ids
            }
        }
        for row in rows where !held.contains(row.id) {
            guard let outcome = row.attemptId.flatMap(OutboxFailure.UndoOutcome.init) else { continue }
            // A draft still uploading is not in Drafts yet, and editing it now would be overwritten.
            if outcome == .canceled, let target = row.targetId,
               try isSendOrUploadPending(target: target, accountId: accountId, in: db) {
                continue
            }
            result.failures.append(OutboxFailure(
                ids: [row.id],
                isUnsentEmail: false,
                draftId: outcome == .canceled ? row.targetId : nil,
                isLocalOnly: false,
                undo: outcome
            ))
        }
        return result
    }

    /// Whether an email on the server is still a draft: not deleted, and neither sent nor scheduled, here or by
    /// another client. `nil` if that can't be told from what is stored.
    private static func isStillDraft(_ emailId: String, accountId: String, in db: Database) throws -> Bool? {
        if try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM email_submissions WHERE accountId = ? AND emailId = ? AND undoStatus != ? LIMIT 1",
            arguments: [accountId, emailId, SubmissionUndoStatus.canceled.rawValue]
        ) != nil { return false }
        guard let email = try EmailFlags.fetch(accountId: accountId, ids: [emailId], in: db).first else {
            // Just uploaded, and not synced yet.
            return try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND serverEmailId = ?",
                arguments: [accountId, emailId]
            ) != nil ? true : nil
        }
        func isIn(_ roles: [String]) throws -> Bool {
            try !discardMailboxIds(accountId: accountId, roles: roles, in: db).isDisjoint(with: email.mailboxIds)
        }
        guard email.keywords[EmailKeyword.draft] == true, try !isIn(binRoles) else { return false }
        if try isIn([draftsRole]) { return true }
        if try isIn([StorageConstants.MailboxRole.sent]) { return false }
        // Its submission is still to be synced, or it is still to be moved back to Drafts.
        return try isIn([StorageConstants.MailboxRole.scheduled]) ? nil : true
    }

    private static func isSendOrUploadPending(target: String, accountId: String, in db: Database) throws -> Bool {
        try Int.fetchOne(
            db,
            sql: """
                SELECT 1 FROM pending_mutations
                WHERE accountId = ? AND targetId = ? AND mutationType IN (?, ?) AND state IN (?, ?, ?)
            """,
            arguments: [
                accountId, target, MutationType.submitEmail.rawValue, MutationType.draftSync.rawValue,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        ) != nil
    }

    private static func markReported(ids: [String], accountId: String, in db: Database) throws {
        for id in ids {
            // An undo's outcome has no other use once told.
            try db.execute(
                sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ? AND attemptId IN (?, ?, ?)",
                arguments: [
                    accountId,
                    id,
                    OutboxFailure.UndoOutcome.canceled.rawValue,
                    OutboxFailure.UndoOutcome.alreadySent.rawValue,
                    OutboxFailure.UndoOutcome.cancelFailed.rawValue,
                ]
            )
            try db.execute(
                sql: "UPDATE pending_mutations SET attemptId = NULL WHERE accountId = ? AND id = ? AND state = 'failed'",
                arguments: [accountId, id]
            )
        }
    }

    func isAnyUntold(_ ids: Set<String>) async throws -> Bool {
        try await database.reader.read { [accountId] db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM pending_mutations
                    WHERE accountId = ? AND state = ? AND id IN (SELECT value FROM json_each(?))
                        AND attemptId IN (SELECT value FROM json_each(?))
                """,
                arguments: [
                    accountId, PendingMutationState.failed.rawValue,
                    StorageJSON.encode(ids.sorted()), StorageJSON.encode(Self.untoldMarkers),
                ]
            ) != nil
        }
    }

    public func acknowledgeFailures(ids: [String]) async throws {
        try await database.writer.write { [accountId] db in
            try Self.markReported(ids: ids, accountId: accountId, in: db)
        }
    }

    /// Restores server truth for failed mutations, so optimistic local changes never linger.
    /// Rows stay pending until their refetch succeeds.
    private func restoreFailedMutations() async {
        let rows = (try? await database.reader.read { [accountId] db in
            try PendingMutationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ? AND state = ? AND nextAttemptAt IS NOT NULL
                    ORDER BY rowid
                """,
                arguments: [accountId, PendingMutationState.failed.rawValue]
            )
        }) ?? []

        for row in rows {
            guard !Task.isCancelled, !isHaltRequested else { return }
            do {
                try await restoreServerState(for: row)
            } catch {
                switch Self.verdict(on: error) {
                case .unjudged:
                    isHeldUp = true
                    return
                case .serverTrouble:
                    await postponeRestore(of: row)
                    continue
                case .refused: break // Asking again would get the same answer.
                }
            }
            didRestore = true
            try? await database.writer.write { [accountId] db in
                try db.execute(
                    sql: "UPDATE pending_mutations SET nextAttemptAt = NULL WHERE accountId = ? AND id = ? AND state = ?",
                    arguments: [accountId, row.id, PendingMutationState.failed.rawValue]
                )
            }
        }
    }

    /// Only the retry timer reads the time: any flush tries the restore.
    private func postponeRestore(of row: PendingMutationRecord) async {
        let attempt = row.retryCount + 1
        let next = configuration.now().timeIntervalSince1970
            + retryDelay(retryCount: attempt, retryAfter: nil, countsTowardLimit: true)
        try? await database.writer.write { [accountId] db in
            try db.execute(
                sql: "UPDATE pending_mutations SET retryCount = ?, nextAttemptAt = ? WHERE accountId = ? AND id = ? AND state = ?",
                arguments: [attempt, next, accountId, row.id, PendingMutationState.failed.rawValue]
            )
        }
    }

    private func restoreServerState(for row: PendingMutationRecord) async throws {
        guard let type = MutationType(rawValue: row.mutationType) else { return }
        switch type {
        case .emailPatch:
            guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreEmails(rawIds: payload.emailIds)

        case .emailDestroy:
            guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else { return }
            try await database.writer.write { [accountId] db in
                try StaleEmails.queue(accountId: accountId, ids: Set(payload.sparedIds ?? []), in: db)
            }
            let destroyed = Set(payload.destroyedIds ?? [])
            try await refetchAndRestoreEmails(
                rawIds: payload.emailIds.filter { !destroyed.contains($0) } + (payload.restoreIds ?? [])
            )

        case .mailboxUpdate:
            guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreMailbox(rawId: payload.mailboxId)

        case .mailboxDestroy:
            guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreMailbox(rawId: payload.mailboxId)

        case .mailboxCreate, .draftSync, .submitEmail, .cancelSubmission:
            break
        }
    }

    private func refetchAndRestoreEmails(rawIds: [String]) async throws {
        let resolvedIds = try await database.reader.read { db in
            try rawIds.map { try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db) }
        }
        let limit = await maxObjectsInGet()
        try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
            let fetched = try await fetchEmailsChunked(ids: resolvedIds, properties: SyncEmailProperties.metadata)

            let records = fetched.list.map { SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false) }
            let goneIds = fetched.notFound.filter { !Self.isClientGeneratedId($0) }
            // Only a single request's `state` speaks for the whole list.
            let responseState = resolvedIds.count <= limit ? fetched.state : nil
            return try await database.writer.write { [accountId, projector] db in
                guard try isCurrent(db, responseState) else { return false }
                var affectedThreads = Set<String>()
                for record in records {
                    if let threadId = try String.fetchOne(
                        db,
                        sql: "SELECT threadId FROM emails WHERE accountId = ? AND id = ?",
                        arguments: [accountId, record.id]
                    ) {
                        affectedThreads.insert(threadId)
                    }
                    try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                    affectedThreads.insert(record.threadId)
                }
                affectedThreads.formUnion(try EmailRecord.deleteEmails(accountId: accountId, ids: goneIds, in: db))
                try MailboxCounts.serverHas(records, in: db)
                try MailboxCounts.serverDestroyed(accountId: accountId, emailIds: goneIds, in: db)
                let rebased = try Self.rebasePendingMutations(
                    onto: .emails(records.map(\.id)), accountId: accountId, in: db
                )
                affectedThreads.formUnion(rebased)
                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
                return true
            }
        }
    }

    private func refetchAndRestoreMailbox(rawId: String) async throws {
        let resolvedId = try await database.reader.read { db in
            try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: rawId, in: db)
        }
        guard !Self.isClientGeneratedId(resolvedId) else { return }

        try await FetchGuard.retryingWhileOvertaken(.mailbox, accountId: accountId, database: database) { isCurrent in
            let fetched = try await client.getMailboxes(accountId: accountId, ids: [resolvedId])

            return try await database.writer.write { [accountId, projector] db in
                guard try isCurrent(db, fetched.state) else { return false }
                let binsBefore = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
                for serverMb in fetched.list {
                    let existing = try MailboxRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                        arguments: [accountId, serverMb.id]
                    )
                    let record = SyncRecordMapper.mailboxRecord(from: serverMb, accountId: accountId, existing: existing)
                    try record.save(db)
                }
                for goneId in fetched.notFound {
                    try db.execute(
                        sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?", arguments: [accountId, goneId]
                    )
                }
                try Self.rebasePendingMutations(onto: .mailboxes([resolvedId]), accountId: accountId, in: db)
                // `/changes` brings the same mailbox again, but its role is then no longer news.
                try projector.recompute(
                    accountId: accountId,
                    threadIds: ThreadSummaryProjector.threadIds(
                        inBinsChangedSince: binsBefore, accountId: accountId, in: db
                    ),
                    in: db
                )
                return true
            }
        }
    }

    private func requeueDirectly(_ row: PendingMutationRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        // Keep existing `nextAttemptAt` backoff rather than clearing it to NULL.
        try await Self.runUninterruptible { [self, database] in
            try await database.writer.write { [self] db in
                guard !isHaltRequested, var row = try Self.current(row, in: db) else { return }
                if row.mutationType == MutationType.draftSync.rawValue, let localDraftId = row.targetId {
                    Self.resetForRequeue(&row, localDraftId: localDraftId, now: now)
                } else {
                    row.state = PendingMutationState.queued.rawValue
                    row.inFlightSince = nil
                    row.updatedAt = now
                }
                try row.update(db)
            }
        }
    }

    private func finalizeCreatedMailbox(
        _ row: PendingMutationRecord,
        clientId: String,
        serverMailbox: Mailbox,
        localColor: String?,
        sidebarVisibility: SidebarVisibility? = nil,
        newState: String?,
        stateBefore: String?,
        responseState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let serverId = serverMailbox.id

        try await database.writer.write { db in
            // 1. Persist clientId -> serverId mapping.
            let mapping = IDMappingRecord(
                accountId: accountId,
                entityType: IDMappingEntityType.mailbox.rawValue,
                clientId: clientId,
                serverId: serverId,
                createdAt: now
            )
            try mapping.save(db)

            // 2. Replace the optimistic row, keeping its local preferences. A sync may have stored the server's
            // row meanwhile, which is newer than this response, or seen it deleted. If neither the row nor
            // the deletion has been synced yet, `/changes` from the current token still lists the creation.
            let optimistic = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, clientId]
            )
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, clientId]
            )
            let synced = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, serverId]
            )
            var record = synced
                ?? SyncRecordMapper.mailboxRecord(from: serverMailbox, accountId: accountId, existing: optimistic)
            record.localColor = optimistic?.localColor ?? record.localColor ?? localColor
            if let visibility = optimistic?.sidebarVisibility ?? sidebarVisibility {
                record.sidebarVisibility = visibility
            }
            let isCurrent = try FetchGuard.isCurrent(
                .mailbox, since: stateBefore, responseState: responseState, accountId: accountId, in: db
            )
            if synced != nil || isCurrent {
                try record.save(db)
            }

            // 3. Rewrite any local emails referencing the temporary client mailbox ID.
            let affectedEmailIds = try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, clientId]
            )
            var affectedThreads = Set<String>()
            for var email in try EmailFlags.fetch(accountId: accountId, ids: affectedEmailIds, in: db) {
                var mailboxIds = email.mailboxIds
                guard mailboxIds.remove(clientId) != nil else { continue }
                mailboxIds.insert(serverId)
                if try email.update(keywords: email.keywords, mailboxIds: mailboxIds, accountId: accountId, in: db) {
                    affectedThreads.insert(email.threadId)
                }
            }
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            // 4. Mark mutation acked.
            if var current = try Self.current(row, in: db) {
                try Self.ack(&current, newState: newState, now: now, in: db)
                try current.update(db)
            }

            // 5. Put changes still waiting to be sent back on top, all of them: any may name the mailbox by the
            // ID it had until now.
            let rebasedThreads = try Self.rebasePendingMutations(onto: .everything, accountId: accountId, in: db)
            if !rebasedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: rebasedThreads, in: db)
            }
        }
    }

    /// Records the server's copy of the draft. The row is done, unless the draft was saved since the
    /// attempt read it and is not being sent: then it is owed again.
    /// - Returns: `false`, having recorded nothing, if the draft is gone.
    private func finalizeDraftSync(
        _ attempted: PendingMutationRecord,
        localDraftId: String,
        creationId: String?,
        serverEmailId: String,
        newState: String?
    ) async throws -> Bool {
        let now = configuration.now().timeIntervalSince1970
        let (isRecorded, removesOldCopy) = try await database.writer.write { [accountId] db -> (Bool, Bool) in
            guard let draft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, localDraftId]
            ) else {
                return (false, false)
            }
            let removes = try Self.queueRemovalOfReplacedDrafts(
                of: localDraftId, replacedBy: serverEmailId, accountId: accountId, now: now, in: db
            )
            if let creationId {
                try IDMappingRecord(
                    accountId: accountId,
                    entityType: IDMappingEntityType.email.rawValue,
                    clientId: creationId,
                    serverId: serverEmailId,
                    createdAt: now
                ).save(db)
            }
            // `updatedAt` is left alone: it says when the content last changed.
            try db.execute(
                sql: "UPDATE local_drafts SET serverEmailId = ? WHERE accountId = ? AND clientId = ?",
                arguments: [serverEmailId, accountId, localDraftId]
            )

            guard var row = try Self.current(attempted, in: db) else { return (true, removes) }
            try Self.dismissUploadFailures(accountId: accountId, localDraftId: localDraftId, in: db)
            let isOutdated = Self.draftPayload(of: row, localDraftId: localDraftId).isOutdated
            if !isOutdated {
                try Self.forgetUploadedFiles(of: draft, in: db)
            }
            if try isOutdated
                && !Self.hasUnresolvedSend(accountId: accountId, localDraftId: localDraftId, in: db) {
                Self.resetForRequeue(&row, localDraftId: localDraftId, now: now)
                row.retryCount = 0
            } else {
                try Self.ack(&row, newState: newState, now: now, in: db)
            }
            row.lastError = nil
            try row.update(db)
            return (true, removes)
        }
        // For the flush under way to take it too.
        if removesOldCopy {
            isFlushRequested = true
        }
        return isRecorded
    }

    private func recordReconciledSubmission(
        _ row: PendingMutationRecord,
        payload: SubmitEmailPayload,
        submission: EmailSubmission,
        newState: String?
    ) async throws {
        let now = configuration.now()
        let submissionId = submission.id

        let (mustCancel, removesOldCopy) = try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db -> (Bool, Bool) in
                // That the server has it holds for this attempt whether or not a lookup got here first. Not
                // so once an undo has finished the row.
                guard var current = try Self.current(row, orIn: [.needsReconcile], in: db),
                      let stored = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return (false, false) }
                try SyncRecordMapper.submissionRecord(from: submission, accountId: accountId, now: now).save(db)
                let isUndone = stored.isCancelRequested
                // Also when already canceled: the email may still need moving back to Drafts.
                let mustCancel = isUndone && submission.undoStatus != .final
                let removes = try Self.finishAcceptedSend(
                    &current, payload: stored, submissionId: submissionId,
                    emailId: submission.emailId.flatMap { $0.isEmpty ? nil : $0 } ?? payload.existingServerEmailId,
                    state: mustCancel ? .needsReconcile : isUndone ? .failed : .acked,
                    newState: newState, now: now, in: db
                )
                if mustCancel {
                    try Self.oweCancel(of: submissionId, for: stored, accountId: accountId, now: now, in: db)
                }
                return (mustCancel, removes)
            }
        }
        if removesOldCopy || mustCancel {
            isFlushRequested = true
        }
        if mustCancel {
            isCancelNew = true
        }
    }

    /// The server has accepted the send of `current` as `submissionId`.
    /// - Parameter state: What that makes of it: sent, too late to undo, or still to be canceled.
    /// - Returns: whether the removal of an old copy of the draft was queued.
    private static func finishAcceptedSend(
        _ current: inout PendingMutationRecord,
        payload: SubmitEmailPayload,
        submissionId: String,
        emailId: String?,
        state: PendingMutationState,
        newState: String?,
        now: Date,
        in db: Database
    ) throws -> Bool {
        let accountId = current.accountId
        let now = now.timeIntervalSince1970
        var payload = payload
        payload.serverSubmissionId = submissionId
        try rememberSubmission(submissionId, of: payload.emailCreationId, accountId: accountId, now: now, in: db)
        if let emailId {
            try IDMappingRecord(
                accountId: accountId,
                entityType: IDMappingEntityType.email.rawValue,
                clientId: payload.emailCreationId,
                serverId: emailId,
                createdAt: now
            ).save(db)
        }

        let removes = try queueRemovalOfReplacedDrafts(
            of: payload.localDraftId, alsoAt: payload.previousDraftServerEmailId, replacedBy: emailId,
            accountId: accountId, now: now, in: db
        )
        if let localDraftId = payload.localDraftId {
            if state == .needsReconcile {
                try db.execute(
                    sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                    arguments: [emailId, now, accountId, localDraftId]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, localDraftId]
                )
            }
            try supersedeDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db)
        }

        try ack(&current, newState: newState, now: now, in: db)
        current.state = state.rawValue
        if state == .failed {
            current.attemptId = OutboxFailure.UndoOutcome.alreadySent.rawValue
        }
        current.payloadJson = StorageJSON.encode(payload)
        current.nextAttemptAt = nil
        try current.update(db)
        return removes
    }

    /// Notes on each send that still waits to hear how it went the submission a sync has brought of it. If that is
    /// canceled and destroyed before the send is looked up, `/changes` need not say that there ever was one.
    /// Every send makes an email of its own, so a submission of it can't be left from an earlier send.
    static func noteSubmissionsOfUnresolvedSends(accountId: String, now: Date, in db: Database) throws {
        for (row, payload) in try unresolvedSends(accountId: accountId, in: db) where payload.serverSubmissionId == nil {
            guard let submissionId = try String.fetchOne(
                db,
                sql: """
                    SELECT s.id FROM emails AS e
                    JOIN email_submissions AS s ON s.accountId = e.accountId AND s.emailId = e.id
                    WHERE e.accountId = ? AND (e.id = ? OR e.messageIdHeader = ?)
                    ORDER BY s.undoStatus = ? LIMIT 1
                """,
                arguments: [
                    accountId, payload.existingServerEmailId,
                    SyncRecordMapper.normalizeMessageID(payload.messageIdHeader), SubmissionUndoStatus.canceled.rawValue,
                ]
            ) else { continue }
            try note(on: row, payload, now: now, in: db) { $0.serverSubmissionId = submissionId }
        }
    }

    /// Notes that the send has been submitted, or may have been. From here on it is not made again unless a lookup
    /// begun after this shows that it can be.
    private static func note(
        on row: PendingMutationRecord, _ payload: SubmitEmailPayload, now: Date, in db: Database,
        _ change: (inout SubmitEmailPayload) -> Void
    ) throws {
        var row = row
        var payload = payload
        change(&payload)
        row.payloadJson = StorageJSON.encode(payload)
        if row.parsedState == .queued {
            row.state = PendingMutationState.needsReconcile.rawValue
        }
        row.updatedAt = now.timeIntervalSince1970
        try row.update(db)
    }

    private static func unresolvedSends(
        accountId: String, in db: Database
    ) throws -> [(row: PendingMutationRecord, payload: SubmitEmailPayload)] {
        try PendingMutationRecord.fetchAll(
            db,
            sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state IN (?, ?, ?) ORDER BY rowid",
            arguments: [
                accountId, MutationType.submitEmail.rawValue, PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue, PendingMutationState.needsReconcile.rawValue,
            ]
        ).compactMap { row in
            StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson).map { (row, $0) }
        }
    }

    private static func isUnresolved(accountId: String, mutationId: String, in db: Database) throws -> Bool {
        try String.fetchOne(
            db,
            sql: "SELECT state FROM pending_mutations WHERE accountId = ? AND id = ?",
            arguments: [accountId, mutationId]
        ).map { $0 != PendingMutationState.failed.rawValue && $0 != PendingMutationState.acked.rawValue } ?? false
    }

    // MARK: - Rebase & Acked Mutation Pruning (Called Inside DeltaSync Write Transactions)

    /// Prunes `acked` mutations for `dataType` whose server state has now been observed in `sync_states`,
    /// keeping un-caught-up `acked` mutations alive so rebase prevents optimistic UI flicker.
    /// Time-based pruning only runs when `isFinalPage == true` (`!changes.hasMoreChanges`) so mid-pagination
    /// pages never prematurely prune an acked row and cause UI flicker.
    ///
    /// A state that has a change also has every change acknowledged before that one was sent (`ackedOrder`,
    /// `sentAfter`), so those go with it. Left behind, one of them would be put back on top of its successor:
    /// read, then unread, both sent during one sync, would end as read, for good once `/changes` has nothing
    /// more to say about the email.
    ///
    /// Returns the stored emails (for `.mailbox`, the mailboxes) that rows of any type touched and that may be out
    /// of date, as those rows went without the state being known to be the one right after them. If another client
    /// undid such a change before an earlier sync heard of either, it was put back on top of what that sync brought.
    /// So one that this sync doesn't bring has to be asked for again.
    @discardableResult
    public static func pruneCaughtUpAckedMutations(
        accountId: String,
        dataType: SyncDataType,
        previousSyncState: String?,
        currentSyncState: String?,
        deltaRequestStartedAt: Double?,
        isFullReconcile: Bool = false,
        isFinalPage: Bool = true,
        now: Date = Date(),
        in db: Database
    ) throws -> Set<String> {
        let ackedRows = try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ? AND state = ?
            """,
            arguments: [accountId, PendingMutationState.acked.rawValue]
        ).filter { MutationType(rawValue: $0.mutationType)?.syncDataType == dataType }
        var caughtUp = Set<String>()
        /// The state has everything acknowledged up to here.
        var reached: Int64 = 0

        for row in ackedRows {
            // A send's row is what Undo goes by, so it stays until the mail is really released.
            if row.mutationType == MutationType.submitEmail.rawValue, try isStillHeld(row, now: now, in: db) {
                continue
            }

            let isCaughtUp: Bool
            if isFullReconcile {
                if let startedAt = deltaRequestStartedAt {
                    isCaughtUp = startedAt >= row.updatedAt
                } else {
                    isCaughtUp = true
                }
            } else if let acked = row.ackedNewState, !acked.isEmpty {
                if currentSyncState == acked || previousSyncState == acked {
                    // Exact state token match is safe to prune on any page.
                    isCaughtUp = true
                } else if isFinalPage,
                          let startedAt = deltaRequestStartedAt,
                          startedAt >= row.updatedAt,
                          let currentSyncState,
                          !currentSyncState.isEmpty,
                          currentSyncState != row.preRequestState
                {
                    // Delta sync started AFTER this mutation was acked, reached the final page,
                    // and advanced past preRequestState.
                    isCaughtUp = true
                } else {
                    isCaughtUp = false
                }
            } else if isFinalPage {
                // No ackedNewState recorded; prune once the final page of a delta sync started after ack finishes.
                if let startedAt = deltaRequestStartedAt {
                    isCaughtUp = startedAt >= row.updatedAt
                } else {
                    isCaughtUp = true
                }
            } else {
                isCaughtUp = false
            }

            guard isCaughtUp else { continue }
            caughtUp.insert(row.id)
            // One acknowledged without a state changed nothing, and proves nothing about the others.
            if row.ackedNewState?.isEmpty == false, let sentAfter = row.sentAfter {
                reached = max(reached, sentAfter)
            }
        }

        var unsure = Set<String>()
        for row in ackedRows {
            // Sends aren't put back on top of anything, and stay while they can be undone.
            let isReached = dataType != .emailSubmission && row.ackedOrder.map { $0 <= reached } ?? false
            guard isReached || caughtUp.contains(row.id) else { continue }
            try db.execute(
                sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            )
            let isExact = row.ackedNewState.map { $0 == currentSyncState || $0 == previousSyncState } ?? false
            let footprint = MutationFootprint(type: MutationType(rawValue: row.mutationType), payloadJson: row.payloadJson)
            // A deletion may take several requests, and the state is that of the last.
            for object in (isExact ? [] : footprint.changes) + footprint.spared {
                switch object {
                case .email(let id) where dataType == .email:
                    unsure.insert(try resolveMappedId(accountId: accountId, entityType: .email, id: id, in: db))
                case .mailbox(let id) where dataType == .mailbox:
                    unsure.insert(try resolveMappedId(accountId: accountId, entityType: .mailbox, id: id, in: db))
                default:
                    // Nothing is put on top of the server's copy of a draft.
                    break
                }
            }
        }
        guard !unsure.isEmpty else { return [] }
        return try String.fetchSet(
            db,
            sql: """
                SELECT id FROM \(dataType == .mailbox ? "mailboxes" : "emails")
                WHERE accountId = ? AND id NOT GLOB 'c-*' AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(Array(unsure))]
        )
    }

    private static func isStillHeld(_ row: PendingMutationRecord, now: Date, in db: Database) throws -> Bool {
        guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
              let releaseAt = payload.sendMode.releaseAt, releaseAt > now,
              let submissionId = payload.serverSubmissionId
        else { return false }
        let status = try String.fetchOne(
            db,
            sql: "SELECT undoStatus FROM email_submissions WHERE accountId = ? AND id = ?",
            arguments: [row.accountId, submissionId]
        )
        return status == nil || status == SubmissionUndoStatus.pending.rawValue
    }

    /// The rows a write has just replaced with the server's, and so need the pending changes put back on top.
    public enum RebaseScope: Sendable {
        case everything
        case emails([String])
        case mailboxes([String])
    }

    /// Puts the pending changes (`queued`, `inFlight`, `needsReconcile`, and un-caught-up `acked`) back on top of
    /// what the caller's write transaction has stored, and returns the `threadId`s of the emails concerned, for
    /// `ThreadSummaryProjector.recompute(...)`. Only what comes out different is written.
    ///
    /// A pending change is applied in the write that queues it, and again in every write that replaces a row it
    /// touches. So at each commit all stored rows have all pending changes on them, and only the rows just
    /// written can lack any: `scope` need name no others. That holds for mail that arrives late, whose first row
    /// is such a write, but not once an ID in the pending changes means something else, as when a new mailbox
    /// gets its server ID: that takes `.everything`.
    @discardableResult
    public static func rebasePendingMutations(
        onto scope: RebaseScope,
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        switch scope {
        case .everything:
            let threads = try rebaseEmails(nil, accountId: accountId, in: db)
            try rebaseMailboxes(nil, accountId: accountId, in: db)
            return threads
        case .emails(let ids):
            return try rebaseEmails(ids, accountId: accountId, in: db)
        case .mailboxes(let ids):
            try rebaseMailboxes(Set(ids), accountId: accountId, in: db)
            return []
        }
    }

    private static let activeStatesSQL = [PendingMutationState.queued, .inFlight, .needsReconcile, .acked]
        .map { "'\($0.rawValue)'" }.joined(separator: ", ")

    /// `written`: `nil` for all stored mail.
    private static func rebaseEmails(_ written: [String]?, accountId: String, in db: Database) throws -> Set<String> {
        var arguments: StatementArguments = [
            accountId, MutationType.emailPatch.rawValue, MutationType.emailDestroy.rawValue,
        ]
        var namesWritten = ""
        if let written {
            guard !written.isEmpty else { return [] }
            // A row may name an email by the ID it had before the server gave it one.
            let clientIds = try String.fetchAll(
                db,
                sql: """
                    SELECT clientId FROM id_mappings
                    WHERE accountId = ? AND entityType = ? AND serverId IN (SELECT value FROM json_each(?))
                """,
                arguments: [accountId, IDMappingEntityType.email.rawValue, StorageJSON.encode(written)]
            )
            // Looked for by SQLite, as decoding hundreds of payloads for each page of a sync takes longer.
            namesWritten = """
                AND CASE WHEN json_valid(payloadJson) THEN EXISTS (
                    SELECT value FROM json_each(payloadJson, '$.emailIds') WHERE value IN (SELECT value FROM json_each(?))
                    UNION ALL
                    SELECT value FROM json_each(payloadJson, '$.sparedIds') WHERE value IN (SELECT value FROM json_each(?))
                ) END
            """
            let names = StorageJSON.encode(written + clientIds)
            arguments += [names, names]
        }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT mutationType, targetId, payloadJson FROM pending_mutations
                WHERE accountId = ? AND state IN (\(activeStatesSQL)) AND mutationType IN (?, ?)
                \(namesWritten)
                ORDER BY rowid
            """,
            arguments: arguments
        )

        let writtenIds = written.map(Set.init)
        var changes: [(change: FlagChange, emailIds: [String])] = []
        func add(_ change: FlagChange, to rawIds: [String]) throws {
            let ids = try resolveMappedIds(accountId: accountId, entityType: .email, ids: rawIds, in: db)
            changes.append((change, writtenIds.map { ids.filter($0.contains) } ?? ids))
        }
        for row in rows {
            switch MutationType(rawValue: row["mutationType"]) {
            case .emailPatch:
                guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row["payloadJson"]) else { continue }
                let patch = try resolvePatchObjectMailboxIds(accountId: accountId, patches: payload.patches, in: db)
                try add(FlagChange(patch), to: payload.emailIds)
            case .emailDestroy:
                guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row["payloadJson"]) else { continue }
                let sources = try destroySources(payload, targetId: row["targetId"], accountId: accountId, in: db)
                try add(.leave(sources), to: payload.emailIds)
                // For these it has come down to an ordinary change of mailboxes.
                let left = Dictionary(uniqueKeysWithValues: sources.map { ($0, false) })
                try add(.patch(keywords: [:], mailboxIds: left), to: payload.sparedIds ?? [])
            default:
                continue
            }
        }
        return try applyLocally(changes, accountId: accountId, in: db)
    }

    /// `written`: `nil` for all stored mailboxes.
    private static func rebaseMailboxes(_ written: Set<String>?, accountId: String, in db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT mutationType, payloadJson FROM pending_mutations
                WHERE accountId = ? AND state IN (\(activeStatesSQL)) AND mutationType IN (?, ?, ?)
                ORDER BY rowid
            """,
            arguments: [
                accountId, MutationType.mailboxCreate.rawValue, MutationType.mailboxUpdate.rawValue,
                MutationType.mailboxDestroy.rawValue,
            ]
        )
        var created: [MailboxCreatePayload] = []
        // The last change to each wins.
        var names: [String: String] = [:]
        var parents: [String: String?] = [:]
        var destroyed = Set<String>()
        func resolve(_ id: String) throws -> String {
            try resolveMappedId(accountId: accountId, entityType: .mailbox, id: id, in: db)
        }

        for row in rows {
            switch MutationType(rawValue: row["mutationType"]) {
            case .mailboxCreate:
                guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row["payloadJson"]) else { continue }
                // Once it has a server ID, the server's row takes its place.
                if try resolve(payload.clientId) == payload.clientId {
                    created.append(payload)
                }
            case .mailboxUpdate:
                guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row["payloadJson"]) else { continue }
                let id = try resolve(payload.mailboxId)
                guard written?.contains(id) ?? true else { continue }
                if case .string(let name) = payload.patches["name"] {
                    names[id] = name
                }
                if let parent = payload.patches["parentId"] {
                    if case .string(let parentId) = parent {
                        parents[id] = .some(try resolve(parentId))
                    } else {
                        parents[id] = .some(nil)
                    }
                }
            case .mailboxDestroy:
                guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row["payloadJson"]) else { continue }
                destroyed.insert(try resolve(payload.mailboxId))
            default:
                continue
            }
        }

        for payload in created where !destroyed.contains(payload.clientId) {
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT 1 FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, payload.clientId]
            ) != nil
            guard !exists else { continue }
            try MailboxRecord(
                accountId: accountId,
                id: payload.clientId,
                name: payload.name,
                parentId: payload.parentId,
                role: nil,
                sortOrder: payload.sortOrder ?? 0,
                localColor: payload.localColor,
                isSubscribed: payload.isSubscribed,
                sidebarVisibility: payload.sidebarVisibility ?? .alwaysShow
            ).insert(db)
        }
        for (id, name) in names {
            try db.execute(
                sql: "UPDATE mailboxes SET name = ?1 WHERE accountId = ?2 AND id = ?3 AND name IS NOT ?1",
                arguments: [name, accountId, id]
            )
        }
        for (id, parentId) in parents {
            try db.execute(
                sql: "UPDATE mailboxes SET parentId = ?1 WHERE accountId = ?2 AND id = ?3 AND parentId IS NOT ?1",
                arguments: [parentId, accountId, id]
            )
        }
        for id in destroyed {
            try db.execute(sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?", arguments: [accountId, id])
        }
    }

    // MARK: - Shared Internal SQLite Patch Helpers

    /// Returns the threads of the emails it changes here too, for their summaries.
    static func applyAndInsertEmailPatch(
        accountId: String,
        emailIds: [String],
        patch: PatchObject,
        dependsOnClientId: String?,
        now: Date,
        in db: Database
    ) throws -> (record: PendingMutationRecord, affectedThreads: Set<String>) {
        let resolvedPatch = try resolvePatchObjectMailboxIds(
            accountId: accountId,
            patches: patch.patches,
            in: db
        )
        let payload = EmailPatchPayload(emailIds: emailIds, patches: patch.patches)
        let record = PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.emailPatch.rawValue,
            targetId: emailIds.count == 1 ? emailIds[0] : nil,
            payloadJson: StorageJSON.encode(payload),
            dependsOnClientId: dependsOnClientId,
            state: .queued,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
        try record.insert(db)
        let resolvedIds = try resolveMappedIds(accountId: accountId, entityType: .email, ids: emailIds, in: db)
        try MailboxCounts.remember(accountId: accountId, mutationId: record.id, emailIds: resolvedIds, in: db)
        let threads = try applyPatchLocally(
            accountId: accountId, emailIds: resolvedIds, patch: resolvedPatch, in: db
        )
        return (record, threads)
    }

    /// What a pending change does to a stored email.
    enum FlagChange {
        case patch(keywords: [String: Bool], mailboxIds: [String: Bool])
        /// A destroy: an email that is nowhere else goes, one also filed elsewhere only leaves these
        /// mailboxes, and one no longer in any of them stays as it is.
        case leave(Set<String>)

        /// From RFC 6901 JSON Pointer patch paths (`keywords/<k>`, `mailboxIds/<id>`).
        init(_ patch: PatchObject) {
            var keywords: [String: Bool] = [:]
            var mailboxIds: [String: Bool] = [:]
            for (rawPath, value) in patch.patches {
                let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                    unescapeJSONPointer(String($0))
                }
                guard segments.count == 2 else { continue }
                if segments[0] == "keywords" {
                    keywords[segments[1]] = value == .bool(true)
                } else if segments[0] == "mailboxIds" {
                    mailboxIds[segments[1]] = value == .bool(true)
                }
            }
            self = .patch(keywords: keywords, mailboxIds: mailboxIds)
        }

        /// Returns whether the email is still there.
        func apply(to keywords: inout [String: Bool], _ mailboxIds: inout Set<String>) -> Bool {
            switch self {
            case .patch(let keywordChanges, let mailboxChanges):
                for (keyword, isSet) in keywordChanges {
                    keywords[keyword] = isSet ? true : nil
                }
                for (mailboxId, isSet) in mailboxChanges {
                    if isSet { mailboxIds.insert(mailboxId) } else { mailboxIds.remove(mailboxId) }
                }
                return true
            case .leave(let sources):
                // In none at all, a later change has taken it out of the rest: see `destroyIfStillThere`.
                if !mailboxIds.isEmpty, mailboxIds.isSubset(of: sources) { return false }
                mailboxIds.subtract(sources)
                return true
            }
        }
    }

    /// Applies `patch` to those of `emailIds` that are stored, returning their thread ids.
    @discardableResult
    static func applyPatchLocally(
        accountId: String,
        emailIds: [String],
        patch: PatchObject,
        in db: Database
    ) throws -> Set<String> {
        try applyLocally([(FlagChange(patch), emailIds)], accountId: accountId, in: db)
    }

    /// Applies `changes` in order to those emails that are stored, returning their thread ids. Only their flags
    /// are read, and each email is written once, if it ends up different.
    private static func applyLocally(
        _ changes: [(change: FlagChange, emailIds: [String])],
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        let ids = Array(Set(changes.flatMap(\.emailIds)))
        guard !ids.isEmpty else { return [] }
        let stored = try EmailFlags.fetch(accountId: accountId, ids: ids, in: db)
        var changed = Dictionary(uniqueKeysWithValues: stored.map {
            ($0.id, (keywords: $0.keywords, mailboxIds: $0.mailboxIds))
        })
        for (change, emailIds) in changes {
            for id in emailIds {
                guard var email = changed[id] else { continue }
                changed[id] = change.apply(to: &email.keywords, &email.mailboxIds) ? email : nil
            }
        }

        var gone: [String] = []
        for var email in stored {
            guard let (keywords, mailboxIds) = changed[email.id] else {
                gone.append(email.id)
                continue
            }
            _ = try email.update(keywords: keywords, mailboxIds: mailboxIds, accountId: accountId, in: db)
        }
        try EmailRecord.deleteEmails(accountId: accountId, ids: gone, in: db)
        return Set(stored.map(\.threadId))
    }

    /// The flags of those of `ids` that are stored, in the order of `ids`.
    private static func storedFlags(accountId: String, ids: [String], in db: Database) throws -> [EmailFlags] {
        let stored = try EmailFlags.fetch(accountId: accountId, ids: ids, in: db)
        let byId = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        return ids.compactMap { byId[$0] }
    }

    static func resolvePatchObjectMailboxIds(
        accountId: String,
        patches: [String: JSONValue],
        in db: Database
    ) throws -> PatchObject {
        var resolved: [String: JSONValue] = [:]
        for (rawPath, value) in patches {
            let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                unescapeJSONPointer(String($0))
            }
            if segments.count == 2, segments[0] == "mailboxIds" {
                let mappedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: segments[1], in: db)
                let newPath = JSONPointer.patchPath("mailboxIds", mappedId)
                resolved[newPath] = value
            } else {
                resolved[rawPath] = value
            }
        }
        return PatchObject(resolved)
    }

    static func resolveMappedId(
        accountId: String,
        entityType: IDMappingEntityType,
        id: String,
        in db: Database
    ) throws -> String {
        if let mapped = try String.fetchOne(
            db,
            sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = ? AND clientId = ?",
            arguments: [accountId, entityType.rawValue, id]
        ) {
            return mapped
        }
        return id
    }

    /// `resolveMappedId` for many IDs in one query, in the same order.
    static func resolveMappedIds(
        accountId: String,
        entityType: IDMappingEntityType,
        ids: [String],
        in db: Database
    ) throws -> [String] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT clientId, serverId FROM id_mappings
                WHERE accountId = ? AND entityType = ? AND clientId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, entityType.rawValue, StorageJSON.encode(ids)]
        )
        guard !rows.isEmpty else { return ids }
        let mapped = Dictionary(rows.map { ($0["clientId"] as String, $0["serverId"] as String) }) { $1 }
        return ids.map { mapped[$0] ?? $0 }
    }

    static func mailboxId(accountId: String, role: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(COALESCE(role, '')) = LOWER(?) LIMIT 1",
            arguments: [accountId, role]
        )
    }

    private func fetchThreadEmailIds(threadId: String) throws -> [String] {
        try database.reader.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT id FROM emails WHERE accountId = ? AND threadId = ?",
                arguments: [accountId, threadId]
            )
        }
    }

    /// Lightweight 2-column query (`id`, `keywordsJson`) returning only the emails in `threadId`
    /// whose current `$seen` keyword differs from `isRead` (avoiding reading large body columns or
    /// re-upserting already-read rows on multi-message thread open).
    private func fetchThreadEmailIdsNeedingReadState(
        threadId: String,
        isRead: Bool
    ) throws -> (targetIds: [String], totalCount: Int) {
        try database.reader.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, keywordsJson FROM emails WHERE accountId = ? AND threadId = ?",
                arguments: [accountId, threadId]
            )
            var targets: [String] = []
            targets.reserveCapacity(rows.count)
            for row in rows {
                let id: String = row["id"]
                let keywordsJson: String = row["keywordsJson"]
                let currentlyRead = StorageJSON.parseKeywords(from: keywordsJson)[EmailKeyword.seen] == true
                if currentlyRead != isRead {
                    targets.append(id)
                }
            }
            return (targets, rows.count)
        }
    }

    static func makeClientId(prefix: String) -> String {
        "c-\(prefix)-\(UUID().uuidString.lowercased())"
    }

    static func isClientGeneratedId(_ id: String) -> Bool {
        id.hasPrefix("c-")
    }

    static func unescapeJSONPointer(_ token: String) -> String {
        token
            .replacingOccurrences(of: "~1", with: "/")
            .replacingOccurrences(of: "~0", with: "~")
    }

    private func isCannotCalculateChanges(_ error: JMAPError) -> Bool {
        if case .methodError(let methodError) = error {
            return methodError.type == .cannotCalculateChanges
        }
        return false
    }
}
