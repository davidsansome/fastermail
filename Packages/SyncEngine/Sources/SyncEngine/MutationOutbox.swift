import Foundation
import JMAPClient
import Storage
import Synchronization

/// Outcome of attempting to cancel a `submitEmail` mutation in the outbox.
enum SubmissionCancelPreparation: Sendable, Equatable {
    case canceledQueued
    case markedCancelRequested
    case alreadyAcked(serverSubmissionId: String?)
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
    /// Whether flushes are to take no more rows, and how often that has been lifted. One lock, so that
    /// a halt decided before a resume can't land after it.
    private let halt = Mutex((isHalted: false, resumptions: 0))
    private var isHaltRequested: Bool { halt.withLock { $0.isHalted } }
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set when a flush stops short because trying again at once would be no use.
    private var isHeldUp = false
    private var didRestore = false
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
            var affectedThreads = Set<String>()

            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                let remaining = email.parsedMailboxIds.subtracting([inboxId])
                if remaining.isEmpty {
                    guard archiveId != nil else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    needsArchiveIds.append(emailId)
                } else {
                    removeInboxOnlyIds.append(emailId)
                }
                affectedThreads.insert(email.threadId)
            }

            var records: [PendingMutationRecord] = []

            if !needsArchiveIds.isEmpty, let archiveId {
                var patch = PatchObject()
                patch.setMailbox(inboxId, included: false)
                patch.setMailbox(archiveId, included: true)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: needsArchiveIds,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(rec)
            }

            if !removeInboxOnlyIds.isEmpty {
                var patch = PatchObject()
                patch.setMailbox(inboxId, included: false)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: removeInboxOnlyIds,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(rec)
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
    public func deletePermanently(emailIds: [String]) async throws -> PendingMutationRecord? {
        let uniqueIds = Array(Set(emailIds)).sorted()
        guard !uniqueIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { db in
            let affectedThreads = try EmailRecord.deleteEmails(accountId: accountId, ids: uniqueIds, in: db)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            let payload = EmailDestroyPayload(emailIds: uniqueIds)
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.emailDestroy.rawValue,
                targetId: uniqueIds.count == 1 ? uniqueIds[0] : nil,
                payloadJson: StorageJSON.encode(payload),
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            return record
        }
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
            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                var patch = PatchObject()
                for existingMb in email.parsedMailboxIds where existingMb != junkId {
                    patch.setMailbox(existingMb, included: false)
                }
                patch.setMailbox(junkId, included: true)
                patch.setKeyword(EmailKeyword.junk, present: true)
                patch.setKeyword(EmailKeyword.notJunk, present: false)
                grouped[patch, default: []].append(emailId)
                affectedThreads.insert(email.threadId)
            }

            for (patch, ids) in grouped {
                let record = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: ids,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(record)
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

            let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: emailIds, in: db)
            let record = try Self.applyAndInsertEmailPatch(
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
            var affectedThreads = Set<String>()

            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                let remaining = email.parsedMailboxIds.subtracting([mailboxId])
                if remaining.isEmpty {
                    guard let archiveId, archiveId != mailboxId else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    needsArchiveIds.append(emailId)
                } else {
                    simpleRemoveIds.append(emailId)
                }
                affectedThreads.insert(email.threadId)
            }

            let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil
            var records: [PendingMutationRecord] = []

            if !needsArchiveIds.isEmpty, let archiveId {
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                patch.setMailbox(archiveId, included: true)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: needsArchiveIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(rec)
            }

            if !simpleRemoveIds.isEmpty {
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: simpleRemoveIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(rec)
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
                let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: emailIds, in: db)
                let record = try Self.applyAndInsertEmailPatch(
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

            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                var patch = PatchObject()
                for currentMb in email.parsedMailboxIds where currentMb != toMailboxId {
                    patch.setMailbox(currentMb, included: false)
                }
                patch.setMailbox(toMailboxId, included: true)
                grouped[patch, default: []].append(emailId)
                affectedThreads.insert(email.threadId)
            }

            var records: [PendingMutationRecord] = []
            for (patch, ids) in grouped {
                let record = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: ids,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(record)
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
    /// Paginates server-side `Email/query inMailbox` (best-effort when online) in addition to local
    /// cached IDs so Trash/Junk emails older than the 90-day window are purged too.
    @discardableResult
    public func emptyMailbox(mailboxId: String) async throws -> [PendingMutationRecord] {
        let now = configuration.now()

        let localEmailIds = try await database.reader.read { db -> [String] in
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
            return try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, mailboxId]
            )
        }

        // Best-effort server-side pagination so emails in Trash/Junk older than 90 days are also destroyed.
        var allIdSet = Set(localEmailIds)
        var allEmailIds = localEmailIds
        if let serverIds = try? await queryAllServerEmailIds(inMailbox: mailboxId) {
            for id in serverIds where allIdSet.insert(id).inserted {
                allEmailIds.append(id)
            }
        }

        guard !allEmailIds.isEmpty else { return [] }
        let idsToDeleteLocally = localEmailIds
        let idsToDestroyOnServer = allEmailIds

        return try await database.writer.write { db in
            if !idsToDeleteLocally.isEmpty {
                let affectedThreads = try EmailRecord.deleteEmails(accountId: accountId, ids: idsToDeleteLocally, in: db)
                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
            }

            // Chunk destroys into safe batch sizes (<= 250 per Email/set call).
            let chunks = JMAPRequestChunker.chunkIDs(idsToDestroyOnServer, maxObjectsInGet: 250)
            var records: [PendingMutationRecord] = []
            for chunk in chunks where !chunk.isEmpty {
                let payload = EmailDestroyPayload(emailIds: chunk)
                let record = PendingMutationRecord(
                    accountId: accountId,
                    mutationType: MutationType.emailDestroy.rawValue,
                    targetId: mailboxId,
                    payloadJson: StorageJSON.encode(payload),
                    state: .queued,
                    createdAt: now.timeIntervalSince1970,
                    updatedAt: now.timeIntervalSince1970
                )
                try record.insert(db)
                records.append(record)
            }
            return records
        }
    }

    private func queryAllServerEmailIds(inMailbox mailboxId: String) async throws -> [String] {
        var allIds: [String] = []
        var seen = Set<String>()
        var position = 0
        let pageSize = max(50, configuration.bootstrapQueryPageSize)

        while true {
            let resp = try await client.queryEmails(
                accountId: accountId,
                filter: .condition(EmailFilterCondition(inMailbox: mailboxId)),
                sort: [Comparator(property: "receivedAt", isAscending: false)],
                position: position,
                limit: pageSize,
                calculateTotal: true
            )
            for id in resp.ids where seen.insert(id).inserted {
                allIds.append(id)
            }
            if resp.ids.count < pageSize {
                break
            }
            if let total = resp.total, position + resp.ids.count >= total {
                break
            }
            position += resp.ids.count
        }
        return allIds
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

        let outcome = try await database.writer.write { db -> (record: PendingMutationRecord, fetchThreadsMs: Double, applyMs: Double, projectorMs: Double) in
            let tFetch = SyncPerfLogger.now()
            let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: emailIds, in: db)
            let fetchThreadsMs = SyncPerfLogger.elapsedMs(since: tFetch)

            let tApply = SyncPerfLogger.now()
            let record = try Self.applyAndInsertEmailPatch(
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
            return (record, fetchThreadsMs, applyMs, projectorMs)
        }
        let totalMs = SyncPerfLogger.elapsedMs(since: t0)
        SyncPerfLogger.log(
            "[ThreadPerf] MutationOutbox.enqueueEmailPatch emails=\(emailIds.count) patchKeys=\(patch.patches.count) fetchThreadsMs=\(SyncPerfLogger.formatMs(outcome.fetchThreadsMs)) applyMs=\(SyncPerfLogger.formatMs(outcome.applyMs)) projectorMs=\(SyncPerfLogger.formatMs(outcome.projectorMs)) totalWriteMs=\(SyncPerfLogger.formatMs(totalMs))"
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

        return try await database.writer.write { db in
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, resolvedId]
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

    /// Enqueues a `draftSync` mutation in `pending_mutations`, coalescing any existing `.queued`
    /// `draftSync` rows for the same `localDraftId` so N offline edits never produce N orphan server drafts.
    @discardableResult
    public func enqueueDraftSync(
        payload: DraftSyncPayload,
        nextAttemptAt: Date? = nil
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { db in
            try db.execute(
                sql: """
                    DELETE FROM pending_mutations
                    WHERE accountId = ?
                      AND mutationType = ?
                      AND targetId = ?
                      AND state = ?
                """,
                arguments: [
                    accountId,
                    MutationType.draftSync.rawValue,
                    payload.localDraftId,
                    PendingMutationState.queued.rawValue,
                ]
            )
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.draftSync.rawValue,
                targetId: payload.localDraftId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                state: .queued,
                nextAttemptAt: nextAttemptAt?.timeIntervalSince1970,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            return record
        }
    }

    /// Enqueues an uncertain `draftSync` failure directly into `needsReconcile` with `preRequestState`
    /// so reconciliation checks by Message-ID before ever creating a duplicate server draft.
    @discardableResult
    func enqueueDraftSyncNeedsReconcile(
        payload: DraftSyncPayload,
        preRequestState: String?,
        errorDescription: String
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { db in
            try db.execute(
                sql: """
                    DELETE FROM pending_mutations
                    WHERE accountId = ?
                      AND mutationType = ?
                      AND targetId = ?
                      AND state = ?
                """,
                arguments: [
                    accountId,
                    MutationType.draftSync.rawValue,
                    payload.localDraftId,
                    PendingMutationState.queued.rawValue,
                ]
            )
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.draftSync.rawValue,
                targetId: payload.localDraftId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                preRequestState: preRequestState,
                state: .needsReconcile,
                lastError: errorDescription,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            return record
        }
    }

    /// Enqueues a `submitEmail` mutation (e.g. for offline send or deferred submission),
    /// dropping any queued `draftSync` rows for the same `localDraftId` so no stale draft sync races it.
    @discardableResult
    public func enqueueSubmitEmail(
        payload: SubmitEmailPayload,
        nextAttemptAt: Date? = nil
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { db in
            if let localDraftId = payload.localDraftId {
                try db.execute(
                    sql: """
                        DELETE FROM pending_mutations
                        WHERE accountId = ?
                          AND mutationType = ?
                          AND targetId = ?
                          AND state IN (?, ?)
                    """,
                    arguments: [
                        accountId,
                        MutationType.draftSync.rawValue,
                        localDraftId,
                        PendingMutationState.queued.rawValue,
                        PendingMutationState.needsReconcile.rawValue,
                    ]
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
            return record
        }
    }

    /// Atomically cancels a `.queued` submission, records cancel intent on `.inFlight`/`.needsReconcile`
    /// rows (the outbox acts on it once it knows whether the server took the email), or returns the `serverSubmissionId` for
    /// an `.acked` submission so the caller can cancel via JMAP `cancelSubmission(submissionId:)`.
    func cancelOrMarkSubmissionForCancel(mutationId: String) async throws -> SubmissionCancelPreparation {
        let now = configuration.now().timeIntervalSince1970
        return try await database.writer.write { db -> SubmissionCancelPreparation in
            guard let row = try PendingMutationRecord.fetchOne(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ? AND id = ? AND mutationType = ?
                """,
                arguments: [accountId, mutationId, MutationType.submitEmail.rawValue]
            ) else {
                return .notFoundOrFinal
            }

            switch row.parsedState {
            case .queued:
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mutationId]
                )
                return .canceledQueued

            case .inFlight, .needsReconcile:
                guard var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
                    return .notFoundOrFinal
                }
                payload.cancelRequested = true
                // Due at once: the sooner it is looked up, the likelier it can still be stopped.
                try db.execute(
                    sql: "UPDATE pending_mutations SET payloadJson = ?, nextAttemptAt = NULL, updatedAt = ? WHERE accountId = ? AND id = ?",
                    arguments: [StorageJSON.encode(payload), now, accountId, mutationId]
                )
                return .markedCancelRequested

            case .acked:
                let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson)
                return .alreadyAcked(serverSubmissionId: payload?.serverSubmissionId)

            case .failed:
                if let outcome = row.attemptId.flatMap(OutboxFailure.UndoOutcome.init), outcome != .canceled {
                    return .notFoundOrFinal
                }
                // Never sent. The caller restores the draft, so there is nothing left to report.
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mutationId]
                )
                return .canceledQueued
            }
        }
    }

    private static func submitPayload(accountId: String, mutationId: String, in db: Database) throws -> SubmitEmailPayload? {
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
        let activeIds = Self.liveAttemptIds.withLock { $0 }

        return try await database.writer.write { db in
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
            $0.isHalted = true
            return $0.resumptions
        }
    }

    /// `haltFlush`, unless flushing has been resumed since `resumption` was read.
    nonisolated func haltFlush(ifStill resumption: Int) -> Bool {
        halt.withLock {
            guard $0.resumptions == resumption else { return false }
            $0.isHalted = true
            return true
        }
    }

    nonisolated func resumeFlushing() {
        halt.withLock {
            $0.isHalted = false
            $0.resumptions += 1
        }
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
        drain: while !Task.isCancelled, !isHaltRequested, let inFlight = try await dequeueNextToInFlight(footprints: &footprints) {
            let attemptId = inFlight.attemptId
            defer {
                if let attemptId {
                    Self.unregisterLiveAttemptId(attemptId)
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
                        ORDER BY COALESCE(nextAttemptAt, 0), rowid
                    """,
                    arguments: [accountId, PendingMutationState.needsReconcile.rawValue, now]
                )
            }
        } catch {
            return (0, 0)
        }

        var reconciledCount = 0
        var failedCount = 0
        var unreachable = false

        for row in rows {
            if isHaltRequested { break }
            guard let type = MutationType(rawValue: row.mutationType) else {
                await markFailedShielded(mutationId: row.id, error: "Unknown mutationType \(row.mutationType)")
                failedCount += 1
                continue
            }

            do {
                if type.isIdempotentPatchOrDestroy {
                    // Plain patches & destroys are safely idempotent in JMAP: re-queue preserving backoff.
                    try await requeueDirectly(mutationId: row.id)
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
                default:
                    try await requeueDirectly(mutationId: row.id)
                    reconciledCount += 1
                }
            } catch let error as SyncEngineError {
                await markFailedShielded(mutationId: row.id, error: String(describing: error))
                failedCount += 1
            } catch {
                var verdict = Self.verdict(on: error)
                // A failed lookup says nothing about whether the email went out, so never give up on it.
                if type == .submitEmail, verdict == .refused { verdict = .serverTrouble }
                if verdict == .refused {
                    // Permanent server/protocol error during reconcile -> isolate poison pill and continue!
                    await markFailedShielded(mutationId: row.id, error: String(describing: error))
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

        // A send is only given up once a lookup shows it never went out (see `resendOrGiveUp`).
        if countsTowardLimit, isOutOfRetries(retryCount: nextRetryCount, createdAt: row.createdAt),
           row.mutationType != MutationType.submitEmail.rawValue {
            await markFailedShielded(mutationId: row.id, error: "Reconcile exceeded max retries: \(message)")
            return true
        }

        let delay = retryDelay(retryCount: nextRetryCount, retryAfter: retryAfter, countsTowardLimit: countsTowardLimit)

        try? await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET retryCount = ?, nextAttemptAt = ?, lastError = ?, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [nextRetryCount, now + delay, message, now, accountId, row.id]
                )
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
    ) async throws -> (list: [Email], state: String) {
        guard !ids.isEmpty else { return ([], "") }
        let limit = await maxObjectsInGet()
        var list: [Email] = []
        var latestState = ""
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            let resp = try await client.getEmails(accountId: accountId, ids: chunk, properties: properties)
            list.append(contentsOf: resp.list)
            if !resp.state.isEmpty { latestState = resp.state }
        }
        return (list, latestState)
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

    private func fetchSubmissionsChunked(ids: [String]) async throws -> (list: [EmailSubmission], state: String) {
        guard !ids.isEmpty else { return ([], "") }
        let limit = await maxObjectsInGet()
        var list: [EmailSubmission] = []
        var latestState = ""
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            let resp = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
            list.append(contentsOf: resp.list)
            if !resp.state.isEmpty { latestState = resp.state }
        }
        return (list, latestState)
    }

    private func reconcileMailboxCreate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else {
            await markFailedShielded(mutationId: row.id, error: "Corrupt MailboxCreatePayload")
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
                mutationId: row.id,
                clientId: payload.clientId,
                serverMailbox: matched,
                localColor: payload.localColor,
                sidebarVisibility: payload.sidebarVisibility,
                newState: latestState,
                stateBefore: stateBefore,
                responseState: candidateState
            )
        } else {
            try await requeueDirectly(mutationId: row.id)
        }
    }

    private func reconcileDraftSync(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson) else {
            await markFailedShielded(mutationId: row.id, error: "Corrupt DraftSyncPayload")
            return
        }

        // If the local draft was already sent or discarded, drop this stale draftSync row cleanly.
        let draftStillExists = try await database.reader.read { db -> Bool in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, payload.localDraftId]
            ) != nil
        }

        let normalizedMsgId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader)
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .email)

        if let found = try await findServerEmail(
            messageId: normalizedMsgId,
            sinceEmailState: snapshot.state(for: .email)
        ) {
            if !draftStillExists {
                // Draft was discarded while sync was in flight; destroy orphan and delete mutation!
                _ = try? await deletePermanently(emailIds: [found.email.id])
                try await deleteMutationRow(mutationId: row.id)
                return
            }
            try await finalizeDraftSync(
                mutationId: row.id,
                localDraftId: payload.localDraftId,
                creationId: payload.creationId,
                serverEmailId: found.email.id,
                newState: found.state
            )
        } else if !draftStillExists {
            try await deleteMutationRow(mutationId: row.id)
        } else {
            try await requeueDirectly(mutationId: row.id)
        }
    }

    /// Reconciles an uncertain `submitEmail` mutation using `EmailSubmission/changes` and `Email/changes`
    /// from `preRequestState` (falling back to `Email/query` ONLY if `preRequestState` is absent or
    /// the server returns `cannotCalculateChanges`). Also inspects `mailboxIds`, `keywords`, and
    /// `subChanges.destroyed` for sent-email proof, and honors `cancelRequested` intent! Guarantees ZERO double-sends!
    private func reconcileSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            await markFailedShielded(mutationId: row.id, error: "Corrupt SubmitEmailPayload")
            return
        }

        // The server is known to hold it; all that is left is to cancel it there.
        if payload.isCancelRequested, let submissionId = payload.serverSubmissionId {
            try await cancelAcceptedSend(mutationId: row.id, submissionId: submissionId)
            return
        }

        let normalizedMsgId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader)
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .emailSubmission)
        var sawDestroyedSubmissions = false

        // 1. Primary path: inspect `EmailSubmission/changes` from preRequestState.
        if let sinceSubState = snapshot.state(for: .emailSubmission), !sinceSubState.isEmpty {
            do {
                let subChanges = try await collectAllChanges(for: .emailSubmission, sinceState: sinceSubState)
                if !subChanges.destroyed.isEmpty {
                    sawDestroyedSubmissions = true
                }
                let candidateIds = Array(Set(subChanges.created + subChanges.updated))
                if !candidateIds.isEmpty {
                    let subResp = try await fetchSubmissionsChunked(ids: candidateIds)
                    if let matched = try await matchSubmission(
                        submissions: subResp.list,
                        expectedEmailId: payload.existingServerEmailId,
                        normalizedMessageId: normalizedMsgId
                    ) {
                        try await handleReconciledMatchedSubmission(
                            row: row,
                            payload: payload,
                            submission: matched,
                            newState: subChanges.finalState ?? subResp.state
                        )
                        return
                    }
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                // Fall through to Email/changes + fallback query below.
            }
        }

        // 2. Check `Email/changes` from preRequestState (or secondary fallback `Email/query`) for the email by Message-ID,
        //    fetching `mailboxIds` and `keywords` as well so we can prove whether it was already sent!
        let emailProofProps = [
            EmailProperty.id,
            EmailProperty.messageId,
            EmailProperty.threadId,
            EmailProperty.mailboxIds,
            EmailProperty.keywords,
        ]
        let foundEmail: (email: Email, state: String?)?
        if let existingId = payload.existingServerEmailId {
            let getResp = try await fetchEmailsChunked(ids: [existingId], properties: emailProofProps)
            foundEmail = getResp.list.first.map { ($0, getResp.state) }
        } else {
            foundEmail = try await findServerEmail(
                messageId: normalizedMsgId,
                sinceEmailState: snapshot.state(for: .email)
            )
        }

        if let foundEmail {
            // Check whether an active EmailSubmission already exists for this server emailId!
            let subQuery = try await client.queryEmailSubmissions(
                accountId: accountId,
                filter: .condition(EmailSubmissionFilterCondition(emailIds: [foundEmail.email.id])),
                limit: 10
            )
            if !subQuery.ids.isEmpty {
                let subGet = try await fetchSubmissionsChunked(ids: subQuery.ids)
                if let matched = subGet.list.first {
                    try await handleReconciledMatchedSubmission(
                        row: row,
                        payload: payload,
                        submission: matched,
                        newState: subGet.state
                    )
                    return
                }
            }

            // RFC 8621 allows servers to delete EmailSubmission objects once final.
            // Check email mailboxIds/keywords AND destroyed submissions for proof it was already submitted!
            let mbMap = foundEmail.email.mailboxIds ?? [:]
            let kwMap = foundEmail.email.keywords ?? [:]
            let inSent = mbMap[payload.sentMailboxId] == true
            let inScheduled = payload.scheduledMailboxId.map { mbMap[$0] == true } ?? false
            let hasDraftKeyword = kwMap[EmailKeyword.draft] == true
            let inDrafts = mbMap[payload.draftsMailboxId] == true

            if inSent || inScheduled || !hasDraftKeyword || sawDestroyedSubmissions {
                // Email was already submitted (moved to Sent/Scheduled, cleared $draft, or submission destroyed).
                // Ack without resubmitting — ZERO double-sends!
                try await recordReconciledEmailAlreadySubmitted(
                    mutationId: row.id,
                    payload: payload,
                    serverEmailId: foundEmail.email.id,
                    newState: foundEmail.state
                )
                return
            }

            guard inDrafts && hasDraftKeyword else {
                // Defensive: if not clearly a draft in Drafts, do not risk double-sending.
                try await recordReconciledEmailAlreadySubmitted(
                    mutationId: row.id,
                    payload: payload,
                    serverEmailId: foundEmail.email.id,
                    newState: foundEmail.state
                )
                return
            }

            // Email was created in Drafts on the server, but submission never happened!
            try await requeueUnsentSubmit(row, serverEmailId: foundEmail.email.id)
            return
        }

        // Neither submission nor email exists on server.
        try await requeueUnsentSubmit(row, serverEmailId: nil)
    }

    /// A lookup showed the send never happened: queue it again, or drop it if the user has undone it.
    private func requeueUnsentSubmit(
        _ row: PendingMutationRecord,
        serverEmailId: String?,
        notBefore: Date? = nil
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let isUndone = try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db -> Bool in
                guard var payload = try Self.submitPayload(accountId: accountId, mutationId: row.id, in: db) else { return false }
                // Reuse the email the server already has, so there is no second copy of it.
                if let serverEmailId {
                    payload = payload.reusingServerEmail(serverEmailId)
                    try db.execute(
                        sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                        arguments: [serverEmailId, now, accountId, payload.localDraftId]
                    )
                }
                // Keeps the `nextAttemptAt` backoff unless the send is being held.
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET payloadJson = ?, state = ?, nextAttemptAt = COALESCE(?, nextAttemptAt),
                            inFlightSince = NULL, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        StorageJSON.encode(payload),
                        (payload.isCancelRequested ? PendingMutationState.needsReconcile : .queued).rawValue,
                        notBefore?.timeIntervalSince1970,
                        now,
                        accountId,
                        row.id,
                    ]
                )
                return payload.isCancelRequested
            }
        }
        if isUndone {
            await dropUndoneSend(mutationId: row.id)
        } else {
            await giveUpIfOutOfRetries(row)
        }
    }

    /// Failing an undone send keeps its draft, uploading it if need be, and reports it as canceled.
    private func dropUndoneSend(mutationId: String) async {
        await markFailedShielded(mutationId: mutationId, error: "Undone before it was sent")
    }

    /// The server holds a send the user undid: cancel it there, as an online undo does. A thrown error
    /// is a transient one and leaves the row `needsReconcile`, so a reconnect or restart tries again.
    private func cancelAcceptedSend(mutationId: String, submissionId: String) async throws {
        let draftSync = DraftSyncManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: self,
            configuration: configuration
        )
        let submissions = ComposeSubmissionManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: self,
            draftSync: draftSync,
            configuration: configuration
        )
        do {
            // A confirmed cancel finishes the row itself (`recordConfirmedCancel`).
            if case .canceled = try await submissions.cancelSubmission(submissionId: submissionId) { return }
            try await recordUndoRefused(mutationId: mutationId, outcome: .alreadySent)
        } catch SyncEngineError.submissionNotFound(_) {
            // Gone without ever confirming a cancel: it was not canceled.
            try await recordUndoRefused(mutationId: mutationId, outcome: .alreadySent)
        } catch where error is SyncEngineError || Self.verdict(on: error) == .refused {
            // Asking again would get the same answer.
            try await recordUndoRefused(mutationId: mutationId, outcome: .cancelFailed)
        }
    }

    private func recordUndoRefused(mutationId: String, outcome: OutboxFailure.UndoOutcome) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                // The server has the email, so the local draft goes as it would for any send.
                if let draftId = try Self.submitPayload(accountId: accountId, mutationId: mutationId, in: db)?.localDraftId {
                    try db.execute(
                        sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                        arguments: [accountId, draftId]
                    )
                }
                try Self.finishUndoneSend(accountId: accountId, mutationId: mutationId, outcome: outcome, now: now, in: db)
            }
        }
    }

    private static func finishUndoneSend(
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
    /// submission is destroyed: records it, finishes an undone send waiting on it (which then no longer
    /// holds back the restore), and queues the move back to Drafts.
    func recordConfirmedCancel(
        submissionId: String,
        emailId: String,
        restorePatch: PatchObject
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { [accountId, projector] db in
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
            for row in waiting {
                guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
                      payload.isCancelRequested, payload.serverSubmissionId == submissionId
                else { continue }
                try Self.finishUndoneSend(
                    accountId: accountId, mutationId: row.id, outcome: .canceled, now: now.timeIntervalSince1970, in: db
                )
            }
            let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: [emailId], in: db)
            let record = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: [emailId],
                patch: restorePatch,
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

    /// Call once a lookup has shown the email was not submitted: only then may a send that used up its
    /// retries be reported as not sent.
    private func giveUpIfOutOfRetries(_ row: PendingMutationRecord) async {
        guard isOutOfRetries(retryCount: row.retryCount, createdAt: row.createdAt) else { return }
        await markFailedShielded(mutationId: row.id, error: row.lastError ?? "Exceeded max retries")
    }

    private func handleReconciledMatchedSubmission(
        row: PendingMutationRecord,
        payload: SubmitEmailPayload,
        submission: EmailSubmission,
        newState: String?
    ) async throws {
        let mustCancel = try await recordReconciledSubmission(
            mutationId: row.id,
            payload: payload,
            submission: submission,
            newState: newState
        )
        if mustCancel {
            try await cancelAcceptedSend(mutationId: row.id, submissionId: submission.id)
        }
    }

    private func recordReconciledEmailAlreadySubmitted(
        mutationId: String,
        payload: SubmitEmailPayload,
        serverEmailId: String,
        newState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                let emailMapping = IDMappingRecord(
                    accountId: accountId,
                    entityType: IDMappingEntityType.email.rawValue,
                    clientId: payload.emailCreationId,
                    serverId: serverEmailId,
                    createdAt: now
                )
                try emailMapping.save(db)

                if let localDraftId = payload.localDraftId {
                    try db.execute(
                        sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                        arguments: [accountId, localDraftId]
                    )
                }

                let isUndone = try Self.submitPayload(accountId: accountId, mutationId: mutationId, in: db)?
                    .isCancelRequested == true
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, attemptId = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        (isUndone ? PendingMutationState.failed : .acked).rawValue,
                        isUndone ? OutboxFailure.UndoOutcome.alreadySent.rawValue : nil,
                        newState,
                        now,
                        accountId,
                        mutationId,
                    ]
                )
            }
        }
    }

    private func deleteMutationRow(mutationId: String) async throws {
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mutationId]
                )
            }
        }
    }

    private func findServerEmail(
        messageId normalizedMessageId: String,
        sinceEmailState: String?
    ) async throws -> (email: Email, state: String?)? {
        let properties = [
            EmailProperty.id,
            EmailProperty.messageId,
            EmailProperty.threadId,
            EmailProperty.mailboxIds,
            EmailProperty.keywords,
        ]

        // Primary: Email/changes from preRequestState.
        if let sinceEmailState, !sinceEmailState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .email, sinceState: sinceEmailState)
                let candidateIds = Array(Set(changes.created + changes.updated))
                if !candidateIds.isEmpty {
                    let fetched = try await fetchEmailsChunked(ids: candidateIds, properties: properties)
                    if let matched = fetched.list.first(where: { emailMatchesMessageId($0, normalizedMessageId) }) {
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
        if let matched = fetched.list.first(where: { emailMatchesMessageId($0, normalizedMessageId) }) {
            return (matched, fetched.state)
        }
        return nil
    }

    private func matchSubmission(
        submissions: [EmailSubmission],
        expectedEmailId: String?,
        normalizedMessageId: String
    ) async throws -> EmailSubmission? {
        if let expectedEmailId,
           let direct = submissions.first(where: { $0.emailId == expectedEmailId }) {
            return direct
        }
        let emailIds = Array(Set(submissions.compactMap(\.emailId)))
        guard !emailIds.isEmpty else { return nil }
        let emailsResp = try await fetchEmailsChunked(
            ids: emailIds,
            properties: [EmailProperty.id, EmailProperty.messageId]
        )
        let matchingEmailIds = Set(
            emailsResp.list
                .filter { emailMatchesMessageId($0, normalizedMessageId) }
                .map(\.id)
        )
        return submissions.first { sub in
            guard let eid = sub.emailId else { return false }
            return matchingEmailIds.contains(eid)
        }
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

                chosen.state = PendingMutationState.inFlight.rawValue
                chosen.inFlightSince = now
                chosen.attemptId = attemptId
                chosen.preRequestState = preSnapshot
                chosen.updatedAt = now

                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = ?, attemptId = ?, preRequestState = ?, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        chosen.state,
                        chosen.inFlightSince,
                        chosen.attemptId,
                        chosen.preRequestState,
                        chosen.updatedAt,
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
            await markFailedShielded(mutationId: row.id, error: "Unknown mutationType: \(row.mutationType)")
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
            }
            return .acked
        } catch LocalDeferralSignal.holdUntil(let resumeAt) {
            // Drops it instead if the user undid it while this was being prepared.
            try? await requeueUnsentSubmit(row, serverEmailId: nil, notBefore: resumeAt)
            return .deferredLocally
        } catch let error as SyncEngineError {
            // Permanent local/capability/payload errors (e.g. invalidOperation, delayedSendNotSupported):
            // isolate immediately as `.failed` so they never wedge the outbox queue!
            await markFailedShielded(mutationId: row.id, error: String(describing: error))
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

        try await markAcked(mutationId: row.id, newState: response.newState)
    }

    private func executeEmailDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt EmailDestroyPayload")
        }

        let resolvedIds = try await database.reader.read { db in
            try payload.emailIds.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
            }
        }

        let response = try await client.setEmails(accountId: accountId, destroy: resolvedIds)
        if let notDestroyed = response.notDestroyed, !notDestroyed.isEmpty {
            let nonNotFound = notDestroyed.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: nonNotFound)
            }
        }

        try await markAcked(mutationId: row.id, newState: response.newState)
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
            mutationId: row.id,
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

        try await markAcked(mutationId: row.id, newState: response.newState)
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

        try await markAcked(mutationId: row.id, newState: response.newState)
    }

    private func executeDraftSync(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt DraftSyncPayload")
        }

        // Resolve the latest `serverEmailId` dynamically at execution time from `local_drafts`
        // (falling back to `payload.previousServerEmailId`) so queued edits never destroy a stale ID!
        let (draftExists, resolvedPrevId) = try await database.reader.read { db -> (Bool, String?) in
            let currentDraft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, payload.localDraftId]
            )
            guard let currentDraft else {
                return (false, nil)
            }
            let rawPrev = currentDraft.serverEmailId ?? payload.previousServerEmailId
            let mapped = try rawPrev.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
            }
            return (true, mapped)
        }

        guard draftExists else {
            // Draft was discarded or sent while this draftSync was queued -> drop cleanly.
            try await deleteMutationRow(mutationId: row.id)
            return
        }

        let createJSON = try DraftSyncManager.encodeEmailCreateWithMessageId(
            payload.emailCreate,
            messageId: payload.messageIdHeader
        )
        var setArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([payload.creationId: createJSON]),
        ]
        if let prevId = resolvedPrevId, !prevId.isEmpty {
            setArgs["destroy"] = .array([.string(prevId)])
        }

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let callId = builder.addRaw(method: "Email/set", arguments: setArgs)
        let batchResp = try await client.execute(builder.build())
        let response: SetResponse<Email> = try batchResp.decodeResponse(
            SetResponse<Email>.self,
            forCallId: callId,
            expectedMethod: "Email/set"
        )
        if let notCreated = response.notCreated, !notCreated.isEmpty {
            try await forgetDestroyedDraft(payload.localDraftId, destroyed: response.destroyed)
            throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
        }
        guard let created = response.created?[payload.creationId] else {
            throw JMAPError.invalidRequest("Email/set draft create did not return created email")
        }

        // Verify local draft still exists after network response; destroy orphan if discarded mid-flight!
        let stillExists = try await database.reader.read { db -> Bool in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, payload.localDraftId]
            ) != nil
        }
        if !stillExists {
            _ = try? await deletePermanently(emailIds: [created.id])
            try await deleteMutationRow(mutationId: row.id)
            return
        }

        try await finalizeDraftSync(
            mutationId: row.id,
            localDraftId: payload.localDraftId,
            creationId: payload.creationId,
            serverEmailId: created.id,
            newState: response.newState
        )
    }

    private func executeSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt SubmitEmailPayload")
        }

        if payload.isCancelRequested {
            // Cancel intent arrived before sending -> drop cleanly without sending!
            await dropUndoneSend(mutationId: row.id)
            return
        }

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
            let remaining = Int(ceil(undoDeadline.timeIntervalSince(now)))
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
                    // Server does not support FUTURERELEASE: hold locally until undoDeadline elapses!
                    throw LocalDeferralSignal.holdUntil(undoDeadline)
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

        // Resolve the latest `previousDraftServerEmailId` dynamically from `local_drafts.serverEmailId`
        // (falling back to `payload.previousDraftServerEmailId`) so any prior synced server draft is destroyed!
        let prevDraftFallback = payload.previousDraftServerEmailId
        let localDraftIdForLookup = payload.localDraftId
        let dynamicPrevDraftId: String? = try await database.reader.read { db in
            var candidate = prevDraftFallback
            if let localDraftId = localDraftIdForLookup,
               let dbServerId = try String.fetchOne(
                   db,
                   sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
                   arguments: [accountId, localDraftId]
               ),
               !dbServerId.isEmpty {
                candidate = dbServerId
            }
            return try candidate.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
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
            var emailSetArgs: [String: JSONValue] = [
                "accountId": .string(accountId),
                "create": .object([payload.emailCreationId: createJSON]),
            ]
            if let oldDraftId = dynamicPrevDraftId, !oldDraftId.isEmpty {
                emailSetArgs["destroy"] = .array([.string(oldDraftId)])
            }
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

        // Last chance to honor an undo made while this was being prepared.
        let isUndone = try await database.reader.read { [accountId] db in
            try Self.submitPayload(accountId: accountId, mutationId: row.id, in: db)?.isCancelRequested == true
        }
        if isUndone {
            await dropUndoneSend(mutationId: row.id)
            return
        }

        let batchResponse = try await client.execute(builder.build())

        var createdServerEmailId = payload.existingServerEmailId
        var notDestroyedDraftIds = Set<String>()
        if let emailCallId {
            let emailResp: SetResponse<Email> = try batchResponse.decodeResponse(
                SetResponse<Email>.self,
                forCallId: emailCallId,
                expectedMethod: "Email/set"
            )
            if let notCreated = emailResp.notCreated, !notCreated.isEmpty {
                try await forgetDestroyedDraft(payload.localDraftId, destroyed: emailResp.destroyed)
                throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
            }
            if let notDestroyed = emailResp.notDestroyed {
                notDestroyedDraftIds = Set(notDestroyed.keys)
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
                try await recordCreatedDraft(row: row, payload: payload, serverEmailId: createdServerEmailId)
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

        payload.serverSubmissionId = resolvedSub.id
        var destroyedDraftIds: [String] = []
        if let dynamicPrevDraftId,
           !dynamicPrevDraftId.isEmpty,
           !notDestroyedDraftIds.contains(dynamicPrevDraftId) {
            destroyedDraftIds.append(dynamicPrevDraftId)
        }
        if let fallbackId = payload.previousDraftServerEmailId,
           !fallbackId.isEmpty,
           !notDestroyedDraftIds.contains(fallbackId),
           !destroyedDraftIds.contains(fallbackId) {
            destroyedDraftIds.append(fallbackId)
        }
        let mustCancel = try await recordReconciledSubmission(
            mutationId: row.id,
            payload: payload,
            submission: resolvedSub,
            newState: subResp.newState,
            destroyedDraftIds: destroyedDraftIds,
            notDestroyedDraftIds: notDestroyedDraftIds
        )
        if mustCancel {
            try await cancelAcceptedSend(mutationId: row.id, submissionId: resolvedSub.id)
        }
    }

    /// A `/set` can destroy the old server draft even though creating the new one failed.
    private func forgetDestroyedDraft(_ localDraftId: String?, destroyed: [String]?) async throws {
        guard let localDraftId, let destroyed, !destroyed.isEmpty else { return }
        try await database.writer.write { [accountId] db in
            for id in destroyed {
                try db.execute(
                    sql: "UPDATE local_drafts SET serverEmailId = NULL WHERE accountId = ? AND clientId = ? AND serverEmailId = ?",
                    arguments: [accountId, localDraftId, id]
                )
            }
        }
    }

    private func recordCreatedDraft(
        row: PendingMutationRecord,
        payload: SubmitEmailPayload,
        serverEmailId: String
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                var updated = payload.reusingServerEmail(serverEmailId)
                updated.cancelRequested = try Self.submitPayload(accountId: accountId, mutationId: row.id, in: db)?.cancelRequested
                let payloadJson = StorageJSON.encode(updated)
                try db.execute(
                    sql: "UPDATE pending_mutations SET payloadJson = ?, updatedAt = ? WHERE accountId = ? AND id = ?",
                    arguments: [payloadJson, now, accountId, row.id]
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
            var rejectedCreationIds: Set<String> = []
            if case .setErrors(let notCreated, _, _) = error as? JMAPError {
                rejectedCreationIds = Set(notCreated.keys)
            }
            await markFailedShielded(
                mutationId: row.id,
                error: String(describing: error),
                rejectedCreationIds: rejectedCreationIds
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
        if countsTowardLimit, isOutOfRetries(retryCount: nextRetryCount, createdAt: row.createdAt), type != .submitEmail {
            await markFailedShielded(mutationId: row.id, error: message)
            return .failed
        }

        let delay = retryDelay(retryCount: nextRetryCount, retryAfter: retryAfter, countsTowardLimit: countsTowardLimit)

        // CRITICAL: For non-idempotent creates & submitEmail, a transport/5xx error may have occurred
        // AFTER the server committed (e.g. commitThenDrop). Transition to `needsReconcile` so the
        // next flush checks server state before ever retrying!
        let nextState: PendingMutationState = type.isIdempotentPatchOrDestroy ? .queued : .needsReconcile

        try? await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, retryCount = ?, nextAttemptAt = ?, lastError = ?, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        nextState.rawValue,
                        nextRetryCount,
                        now + delay,
                        message,
                        now,
                        accountId,
                        row.id,
                    ]
                )
            }
        }
        return .retrying(serverAnswered: countsTowardLimit)
    }

    private func markAcked(mutationId: String, newState: String?) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.acked.rawValue,
                        newState,
                        now,
                        accountId,
                        mutationId,
                    ]
                )
            }
        }
    }

    private func markFailedShielded(mutationId: String, error: String, rejectedCreationIds: Set<String> = []) async {
        try? await markFailed(mutationId: mutationId, error: error, rejectedCreationIds: rejectedCreationIds)
    }

    /// Marks `mutationId` as `.failed` (shielded from cancellation), cascades failure to any
    /// dependents of a failed `mailboxCreate` (removing the optimistic mailbox row), and reverts
    /// stale optimistic local state.
    ///
    /// On `failed` rows, `nextAttemptAt` means the local state is not yet restored, and an
    /// `attemptId` of one of the unreported markers that the user has not been told.
    private func markFailed(mutationId: String, error: String, rejectedCreationIds: Set<String>) async throws {
        let now = configuration.now().timeIntervalSince1970
        let recovery = try await planSendRecovery(mutationId: mutationId, rejectedCreationIds: rejectedCreationIds)

        try await Self.runUninterruptible { [database, accountId, projector] in
            try await database.writer.write { db in
                let existing = try PendingMutationRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mutationId]
                )

                // An undone send that did not go out is what the user asked for, not a failure. Refused
                // content has no server copy, so it keeps the failure's lasting "Edit Draft" offer.
                let undone = try Self.submitPayload(accountId: accountId, mutationId: mutationId, in: db)
                let isUndone = undone.map { $0.isCancelRequested && !rejectedCreationIds.contains($0.emailCreationId) } ?? false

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

                // Cascade-fail dependents of a failed `mailboxCreate` and remove its optimistic mailbox
                // row. A dependent can itself create a mailbox with dependents of its own.
                var failedCreates = [existing].compactMap { $0 }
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
                    for emailId in affectedEmailIds {
                        if var email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) {
                            var mbMap = StorageJSON.parseKeywords(from: email.mailboxIdsJson)
                            if mbMap.removeValue(forKey: payload.clientId) != nil {
                                email.mailboxIdsJson = StorageJSON.encode(mbMap)
                                try email.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                                affectedThreads.insert(email.threadId)
                            }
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

                try recovery.localDraft?.save(db)
                try recovery.upload?.insert(db)
            }
        }

        await restoreFailedMutations()
    }

    private struct SendRecovery {
        var localDraft: LocalDraftRecord?
        var upload: PendingMutationRecord?
    }

    /// A failed send must leave the email where the user can get at it: the local draft, plus a copy
    /// in Drafts unless the server already has one or has refused the content.
    private func planSendRecovery(mutationId: String, rejectedCreationIds: Set<String>) async throws -> SendRecovery {
        let (row, storedDraft, identity) = try await database.reader.read { [accountId] db
            -> (PendingMutationRecord?, LocalDraftRecord?, IdentityRecord?) in
            guard let row = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND mutationType = ?",
                arguments: [accountId, mutationId, MutationType.submitEmail.rawValue]
            ), let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
                return (nil, nil, nil)
            }
            let draft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, payload.localDraftId]
            )
            let identity = try DraftSyncManager.resolveIdentity(accountId: accountId, preferredId: payload.identityId, in: db)
            return (row, draft, identity)
        }

        var recovery = SendRecovery()
        guard let row,
              let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
              let localDraftId = payload.localDraftId
        else { return recovery }
        let now = configuration.now().timeIntervalSince1970
        // Sends queued by earlier versions have no local draft any more: rebuild it from the payload.
        var draft = storedDraft ?? payload.emailCreate.map {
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

        let sender = IdentityRecord(
            accountId: accountId,
            id: payload.identityId,
            name: identity?.name ?? "",
            email: payload.identityEmail
        )
        let messageId = DraftSyncManager.generateMessageID(senderEmail: payload.identityEmail)
        let builder = DraftSyncManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: self,
            configuration: configuration
        )
        // Built from the local draft, which unlike the send payload still has Bcc.
        let emailCreate = await builder.buildEmailCreate(
            from: draft,
            identity: sender,
            mailboxId: payload.draftsMailboxId,
            includeBccHeader: true,
            includeDraftKeyword: true,
            messageId: messageId,
            threading: ComposeThreadingContext(
                inReplyTo: payload.emailCreate?.inReplyTo ?? [],
                references: payload.emailCreate?.references ?? []
            )
        )
        let upload = DraftSyncPayload(
            localDraftId: localDraftId,
            creationId: Self.makeClientId(prefix: "draft"),
            previousServerEmailId: payload.previousDraftServerEmailId,
            emailCreate: emailCreate,
            messageIdHeader: messageId
        )
        recovery.upload = PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.draftSync.rawValue,
            targetId: localDraftId,
            payloadJson: StorageJSON.encode(upload),
            messageIdHeader: SyncRecordMapper.normalizeMessageID(messageId),
            state: .queued,
            createdAt: now,
            updatedAt: now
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
        let visible = Set(((email.to ?? []) + (email.cc ?? [])).map { $0.email.lowercased() })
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
                payload.rcptTo.filter { !visible.contains($0.lowercased()) }.map { EmailAddressValue(email: $0) }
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
        try await database.writer.write { [accountId] db in
            let rows = try PendingMutationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ? AND state = ? AND attemptId = ?
                    ORDER BY createdAt ASC, rowid ASC
                """,
                arguments: [accountId, PendingMutationState.failed.rawValue, Self.unreportedFailureMarker]
            )
            let emailTypes = [MutationType.submitEmail.rawValue, MutationType.draftSync.rawValue]
            let undone = try PendingMutationRecord.fetchAll(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND state = ? AND attemptId IN (?, ?, ?) ORDER BY rowid",
                arguments: [
                    accountId,
                    PendingMutationState.failed.rawValue,
                    OutboxFailure.UndoOutcome.canceled.rawValue,
                    OutboxFailure.UndoOutcome.alreadySent.rawValue,
                    OutboxFailure.UndoOutcome.cancelFailed.rawValue,
                ]
            )
            var failures = rows
                .filter { !emailTypes.contains($0.mutationType) }
                .map { OutboxFailure(ids: [$0.id], isUnsentEmail: false, draftId: nil, isLocalOnly: false) }

            let emailRows = Dictionary(grouping: rows.filter { emailTypes.contains($0.mutationType) }) { $0.targetId ?? $0.id }
            for (target, group) in emailRows {
                if try Self.isSendOrUploadPending(target: target, accountId: accountId, in: db) { continue }

                let ids = group.map(\.id)
                let send = group.first { $0.mutationType == MutationType.submitEmail.rawValue }
                let draft = try LocalDraftRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, target]
                )
                let serverHasIt = send.flatMap { StorageJSON.decode(SubmitEmailPayload.self, from: $0.payloadJson) }?
                    .existingServerEmailId != nil
                if let draft, draft.serverEmailId?.isEmpty != false {
                    failures.append(OutboxFailure(ids: ids, isUnsentEmail: send != nil, draftId: target, isLocalOnly: true))
                } else if draft != nil || serverHasIt {
                    failures.append(OutboxFailure(ids: ids, isUnsentEmail: send != nil, draftId: target, isLocalOnly: false))
                } else {
                    // Sent or discarded since: nothing left to say.
                    try Self.markReported(ids: ids, accountId: accountId, in: db)
                }
            }
            for row in undone {
                guard let outcome = row.attemptId.flatMap(OutboxFailure.UndoOutcome.init) else { continue }
                // A draft still uploading is not in Drafts yet, and editing it now would be overwritten.
                if outcome == .canceled, let target = row.targetId,
                   try Self.isSendOrUploadPending(target: target, accountId: accountId, in: db) {
                    continue
                }
                failures.append(OutboxFailure(
                    ids: [row.id],
                    isUnsentEmail: false,
                    draftId: outcome == .canceled ? row.targetId : nil,
                    isLocalOnly: false,
                    undo: outcome
                ))
            }
            return failures
        }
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
                sql: "UPDATE pending_mutations SET attemptId = NULL WHERE accountId = ? AND id = ?",
                arguments: [accountId, id]
            )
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
                    sql: "UPDATE pending_mutations SET nextAttemptAt = NULL WHERE accountId = ? AND id = ?",
                    arguments: [accountId, row.id]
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
                sql: "UPDATE pending_mutations SET retryCount = ?, nextAttemptAt = ? WHERE accountId = ? AND id = ?",
                arguments: [attempt, next, accountId, row.id]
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
            try await refetchAndRestoreEmails(rawIds: payload.emailIds)

        case .mailboxUpdate:
            guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreMailbox(rawId: payload.mailboxId)

        case .mailboxDestroy:
            guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreMailbox(rawId: payload.mailboxId)

        case .mailboxCreate, .draftSync, .submitEmail:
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
            // Only a single request's `state` speaks for the whole list.
            let responseState = resolvedIds.count <= limit ? fetched.state : nil
            return try await database.writer.write { [accountId, projector] db in
                guard try isCurrent(db, responseState) else { return false }
                var affectedThreads = Set<String>()
                for record in records {
                    if let existing = try EmailRecord.fetchOne(accountId: accountId, id: record.id, in: db) {
                        affectedThreads.insert(existing.threadId)
                    }
                    try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                    affectedThreads.insert(record.threadId)
                }
                let rebased = try Self.rebasePendingMutations(accountId: accountId, in: db)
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
            let fetched = try await fetchMailboxesChunked(ids: [resolvedId])
            guard let serverMb = fetched.list.first else { return true }

            return try await database.writer.write { [accountId] db in
                guard try isCurrent(db, fetched.state) else { return false }
                let existing = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, serverMb.id]
                )
                let record = SyncRecordMapper.mailboxRecord(from: serverMb, accountId: accountId, existing: existing)
                try record.save(db)
                _ = try Self.rebasePendingMutations(accountId: accountId, in: db)
                return true
            }
        }
    }

    private func requeueDirectly(mutationId: String) async throws {
        let now = configuration.now().timeIntervalSince1970
        // Keep existing `nextAttemptAt` backoff rather than clearing it to NULL.
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.queued.rawValue,
                        now,
                        accountId,
                        mutationId,
                    ]
                )
            }
        }
    }

    private func finalizeCreatedMailbox(
        mutationId: String,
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
            for emailId in affectedEmailIds {
                if var email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) {
                    var mbMap = StorageJSON.parseKeywords(from: email.mailboxIdsJson)
                    if mbMap.removeValue(forKey: clientId) != nil {
                        mbMap[serverId] = true
                        email.mailboxIdsJson = StorageJSON.encode(mbMap)
                        try email.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                        affectedThreads.insert(email.threadId)
                    }
                }
            }
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            // 4. Mark mutation acked.
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.acked.rawValue,
                    newState,
                    now,
                    accountId,
                    mutationId,
                ]
            )

            // 5. Put changes still waiting to be sent back on top.
            let rebasedThreads = try Self.rebasePendingMutations(accountId: accountId, in: db)
            if !rebasedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: rebasedThreads, in: db)
            }
        }
    }

    private func finalizeDraftSync(
        mutationId: String,
        localDraftId: String,
        creationId: String,
        serverEmailId: String,
        newState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await database.writer.write { db in
            let mapping = IDMappingRecord(
                accountId: accountId,
                entityType: IDMappingEntityType.email.rawValue,
                clientId: creationId,
                serverId: serverEmailId,
                createdAt: now
            )
            try mapping.save(db)

            try db.execute(
                sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                arguments: [serverEmailId, now, accountId, localDraftId]
            )

            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.acked.rawValue,
                    newState,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func recordReconciledSubmission(
        mutationId: String,
        payload: SubmitEmailPayload,
        submission: EmailSubmission,
        newState: String?,
        destroyedDraftIds: [String] = [],
        notDestroyedDraftIds: Set<String> = []
    ) async throws -> Bool {
        let now = configuration.now()

        var localDraftIdsToDelete = destroyedDraftIds.filter { !notDestroyedDraftIds.contains($0) }
        if let prevId = payload.previousDraftServerEmailId,
           !prevId.isEmpty,
           !notDestroyedDraftIds.contains(prevId),
           !localDraftIdsToDelete.contains(prevId) {
            localDraftIdsToDelete.append(prevId)
        }
        if let sentEmailId = submission.emailId, !sentEmailId.isEmpty {
            localDraftIdsToDelete.removeAll { $0 == sentEmailId }
        }

        let idsToDelete = localDraftIdsToDelete

        return try await Self.runUninterruptible { [database, accountId, projector] in
            try await database.writer.write { db -> Bool in
                // Read here, not taken from `payload`: the user may have undone the send meanwhile.
                let isUndone = try Self.submitPayload(accountId: accountId, mutationId: mutationId, in: db)?
                    .isCancelRequested == true
                // Also when already canceled: the email may still need moving back to Drafts.
                let mustCancel = isUndone && submission.undoStatus != .final
                var stored = payload
                stored.serverSubmissionId = submission.id
                stored.cancelRequested = isUndone ? true : nil

                let record = SyncRecordMapper.submissionRecord(from: submission, accountId: accountId, now: now)
                try record.save(db)

                if let emailId = submission.emailId, !emailId.isEmpty {
                    let emailMapping = IDMappingRecord(
                        accountId: accountId,
                        entityType: IDMappingEntityType.email.rawValue,
                        clientId: payload.emailCreationId,
                        serverId: emailId,
                        createdAt: now.timeIntervalSince1970
                    )
                    try emailMapping.save(db)
                }

                if !idsToDelete.isEmpty {
                    let deletedThreads = try EmailRecord.deleteEmails(
                        accountId: accountId,
                        ids: idsToDelete,
                        in: db
                    )
                    if !deletedThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: deletedThreads, in: db)
                    }
                }

                if let localDraftId = payload.localDraftId {
                    if mustCancel {
                        try db.execute(
                            sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                            arguments: [submission.emailId, now.timeIntervalSince1970, accountId, localDraftId]
                        )
                    } else {
                        try db.execute(
                            sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                            arguments: [accountId, localDraftId]
                        )
                    }
                    try db.execute(
                        sql: """
                            DELETE FROM pending_mutations
                            WHERE accountId = ? AND mutationType = ? AND targetId = ? AND state IN (?, ?)
                        """,
                        arguments: [
                            accountId,
                            MutationType.draftSync.rawValue,
                            localDraftId,
                            PendingMutationState.queued.rawValue,
                            PendingMutationState.needsReconcile.rawValue,
                        ]
                    )
                }

                let state: PendingMutationState = mustCancel ? .needsReconcile : isUndone ? .failed : .acked
                let marker = state == .failed ? OutboxFailure.UndoOutcome.alreadySent.rawValue : nil
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, attemptId = ?, ackedNewState = ?, payloadJson = ?, inFlightSince = NULL,
                            nextAttemptAt = NULL, lastError = NULL, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        state.rawValue,
                        marker,
                        newState,
                        StorageJSON.encode(stored),
                        now.timeIntervalSince1970,
                        accountId,
                        mutationId,
                    ]
                )
                return mustCancel
            }
        }
    }

    // MARK: - Rebase & Acked Mutation Pruning (Called Inside DeltaSync Write Transactions)

    /// Prunes `acked` mutations for `dataType` whose server state has now been observed in `sync_states`,
    /// keeping un-caught-up `acked` mutations alive so rebase prevents optimistic UI flicker.
    /// Time-based pruning only runs when `isFinalPage == true` (`!changes.hasMoreChanges`) so mid-pagination
    /// pages never prematurely prune an acked row and cause UI flicker.
    public static func pruneCaughtUpAckedMutations(
        accountId: String,
        dataType: SyncDataType,
        previousSyncState: String?,
        currentSyncState: String?,
        deltaRequestStartedAt: Double?,
        isFullReconcile: Bool = false,
        isFinalPage: Bool = true,
        in db: Database
    ) throws {
        let ackedRows = try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ? AND state = ?
            """,
            arguments: [accountId, PendingMutationState.acked.rawValue]
        )

        for row in ackedRows {
            guard let type = MutationType(rawValue: row.mutationType), type.syncDataType == dataType else {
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

            if isCaughtUp {
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, row.id]
                )
            }
        }
    }

    /// Re-applies all active pending mutations (`queued`, `inFlight`, `needsReconcile`, and un-caught-up `acked`)
    /// onto local SQLite tables inside the caller's write transaction, returning all affected `threadId`s
    /// so `ThreadSummaryProjector.recompute(...)` can update projections atomically.
    /// Filters out `draftSync` and `submitEmail` at the SQL level so NSE never loads large email bodies into RAM.
    @discardableResult
    public static func rebasePendingMutations(
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        let activeStates = [
            PendingMutationState.queued.rawValue,
            PendingMutationState.inFlight.rawValue,
            PendingMutationState.needsReconcile.rawValue,
            PendingMutationState.acked.rawValue,
        ]
        let placeholders = Array(repeating: "?", count: activeStates.count).joined(separator: ", ")
        var args: [any DatabaseValueConvertible] = [accountId]
        args.append(contentsOf: activeStates)
        args.append(MutationType.draftSync.rawValue)
        args.append(MutationType.submitEmail.rawValue)

        let rows = try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ?
                  AND state IN (\(placeholders))
                  AND mutationType NOT IN (?, ?)
                ORDER BY rowid
            """,
            arguments: StatementArguments(args)
        )

        var affectedThreads = Set<String>()

        for row in rows {
            guard let type = MutationType(rawValue: row.mutationType) else { continue }
            switch type {
            case .emailPatch:
                guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) else { continue }
                let resolvedPatch = try resolvePatchObjectMailboxIds(
                    accountId: accountId,
                    patches: payload.patches,
                    in: db
                )
                for rawId in payload.emailIds {
                    let emailId = try resolveMappedId(accountId: accountId, entityType: .email, id: rawId, in: db)
                    if let threadId = try applyPatchLocally(
                        accountId: accountId,
                        emailId: emailId,
                        patch: resolvedPatch,
                        in: db
                    ) {
                        affectedThreads.insert(threadId)
                    }
                }

            case .emailDestroy:
                guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else { continue }
                let resolvedIds = try payload.emailIds.map {
                    try resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
                }
                let threads = try EmailRecord.deleteEmails(accountId: accountId, ids: resolvedIds, in: db)
                affectedThreads.formUnion(threads)

            case .mailboxCreate:
                guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else { continue }
                // If already mapped to server ID, server row takes precedence; otherwise ensure optimistic row exists.
                let mapped = try String.fetchOne(
                    db,
                    sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = ? AND clientId = ?",
                    arguments: [accountId, IDMappingEntityType.mailbox.rawValue, payload.clientId]
                )
                if mapped == nil {
                    let exists = try Int.fetchOne(
                        db,
                        sql: "SELECT 1 FROM mailboxes WHERE accountId = ? AND id = ?",
                        arguments: [accountId, payload.clientId]
                    ) != nil
                    if !exists {
                        let mb = MailboxRecord(
                            accountId: accountId,
                            id: payload.clientId,
                            name: payload.name,
                            parentId: payload.parentId,
                            role: nil,
                            sortOrder: payload.sortOrder ?? 0,
                            localColor: payload.localColor,
                            isSubscribed: payload.isSubscribed,
                            sidebarVisibility: payload.sidebarVisibility ?? .alwaysShow
                        )
                        try mb.insert(db)
                    }
                }

            case .mailboxUpdate:
                guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else { continue }
                let resolvedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
                if case .string(let name) = payload.patches["name"] {
                    try db.execute(
                        sql: "UPDATE mailboxes SET name = ? WHERE accountId = ? AND id = ?",
                        arguments: [name, accountId, resolvedId]
                    )
                }
                if let parentVal = payload.patches["parentId"] {
                    let newParent: String?
                    if case .string(let p) = parentVal {
                        newParent = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: p, in: db)
                    } else {
                        newParent = nil
                    }
                    try db.execute(
                        sql: "UPDATE mailboxes SET parentId = ? WHERE accountId = ? AND id = ?",
                        arguments: [newParent, accountId, resolvedId]
                    )
                }

            case .mailboxDestroy:
                guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else { continue }
                let resolvedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
                try db.execute(
                    sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, resolvedId]
                )

            case .draftSync, .submitEmail:
                break
            }
        }

        return affectedThreads
    }

    // MARK: - Shared Internal SQLite Patch Helpers

    @discardableResult
    static func applyAndInsertEmailPatch(
        accountId: String,
        emailIds: [String],
        patch: PatchObject,
        dependsOnClientId: String?,
        now: Date,
        in db: Database
    ) throws -> PendingMutationRecord {
        let resolvedPatch = try resolvePatchObjectMailboxIds(
            accountId: accountId,
            patches: patch.patches,
            in: db
        )
        for emailId in emailIds {
            _ = try applyPatchLocally(
                accountId: accountId,
                emailId: emailId,
                patch: resolvedPatch,
                in: db
            )
        }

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
        return record
    }

    /// Applies RFC 6901 JSON Pointer patch paths (`keywords/<k>`, `mailboxIds/<id>`) to a local `EmailRecord`.
    @discardableResult
    static func applyPatchLocally(
        accountId: String,
        emailId: String,
        patch: PatchObject,
        in db: Database
    ) throws -> String? {
        guard var email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
            return nil
        }

        var keywords = email.parsedKeywords
        var mailboxMap: [String: Bool] = [:]
        for mbId in email.parsedMailboxIds {
            mailboxMap[mbId] = true
        }
        var mailboxesChanged = false
        var keywordsChanged = false

        for (rawPath, value) in patch.patches {
            let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                unescapeJSONPointer(String($0))
            }
            guard segments.count == 2 else { continue }
            let root = segments[0]
            let key = segments[1]

            if root == "keywords" {
                keywordsChanged = true
                if value == .bool(true) {
                    keywords[key] = true
                } else {
                    keywords.removeValue(forKey: key)
                }
            } else if root == "mailboxIds" {
                mailboxesChanged = true
                if value == .bool(true) {
                    mailboxMap[key] = true
                } else {
                    mailboxMap.removeValue(forKey: key)
                }
            }
        }

        if keywordsChanged {
            email.keywordsJson = StorageJSON.encode(keywords)
        }
        if mailboxesChanged {
            email.mailboxIdsJson = StorageJSON.encode(mailboxMap)
        }

        if keywordsChanged || mailboxesChanged {
            try email.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: mailboxesChanged)
        }
        return email.threadId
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

    static func mailboxId(accountId: String, role: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(COALESCE(role, '')) = LOWER(?) LIMIT 1",
            arguments: [accountId, role]
        )
    }

    static func fetchThreadIds(accountId: String, emailIds: [String], in db: Database) throws -> Set<String> {
        guard !emailIds.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: emailIds.count).joined(separator: ", ")
        var args: [any DatabaseValueConvertible] = [accountId]
        args.append(contentsOf: emailIds)
        let threads = try String.fetchAll(
            db,
            sql: "SELECT DISTINCT threadId FROM emails WHERE accountId = ? AND id IN (\(placeholders))",
            arguments: StatementArguments(args)
        )
        return Set(threads)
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
