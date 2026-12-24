import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Reply/forward threading headers attached to a draft or outgoing message.
public struct ComposeThreadingContext: Codable, Sendable, Equatable {
    public let inReplyTo: [String]
    public let references: [String]

    public init(inReplyTo: [String] = [], references: [String] = []) {
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

/// Manages local draft auto-saving (1.5s debounce to `local_drafts`), lazy remote syncing
/// (10s idle / background / compose close), Markdown-to-email-HTML compilation, and attachment blob
/// uploads/reuse. The uploads of the drafts themselves are `draftSync` rows that the outbox sends.
public actor DraftSyncManager {
    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let outbox: MutationOutbox
    public let configuration: SyncEngineConfiguration

    private let markdownCompiler = MarkdownToEmailHTML()
    private let projector = ThreadSummaryProjector()
    private var autoSaveTasks: [String: Task<Void, Never>] = [:]
    private var remoteSyncTasks: [String: Task<Void, Never>] = [:]
    private var pendingDraftSnapshots: [String: LocalDraftRecord] = [:]
    /// By draft, how many saves in a row have failed, other than for a halt.
    private(set) var failedSaves: [String: Int] = [:]
    /// By `EmailAttachmentValue.localFile`, as are the next two.
    private var attachmentUploads: [String: Task<EmailAttachmentValue, any Error>] = [:]
    /// Not tried again unless the user asks.
    private var refusedAttachments: Set<String> = []
    /// The requests of `attachmentUploads` that are out.
    private var uploadRequests: [String: Task<BlobUploadResponse, any Error>] = [:]
    /// How many of `attachmentUploads` are waiting for the pause to end.
    private var pausedUploads = 0
    /// Of `waitForUploads`.
    private var uploadWaiters: [CheckedContinuation<Void, Never>] = []
    private var leftoverUploads: Task<Void, Never>?
    private var isUploadPassNeeded = false
    private var isStopped = false

    /// Last error encountered by a debounced local auto-save (cleared on next successful save).
    public private(set) var lastAutoSaveError: String?

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        outbox: MutationOutbox,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.outbox = outbox
        self.configuration = configuration
    }

    // MARK: - Local Draft Auto-Save (1.5s Debounce)

    /// Retires a draft being discarded: cancels its timers and buffered snapshot, tombstones `clientId`
    /// so late auto-saves or syncs are no-ops, and has any upload under way destroy what it creates.
    public func retireDraft(clientId: String) {
        outbox.setWithdrawn(true, draft: clientId)
        stopSaving(clientId: clientId)
    }

    /// `retireDraft`, then waits for an upload under way.
    public func retireDraftAndAwaitInFlightSync(clientId: String) async {
        retireDraft(clientId: clientId)
        await outbox.waitForDraftUpload(clientId)
    }

    /// Retires a draft being sent and waits for an upload under way, whose copy the send replaces.
    func retireForSending(clientId: String) async {
        outbox.setWithdrawn(false, draft: clientId)
        stopSaving(clientId: clientId)
        await outbox.waitForDraftUpload(clientId)
    }

    private func stopSaving(clientId: String) {
        outbox.setRetired(true, draft: clientId)
        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks.removeValue(forKey: clientId)
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks.removeValue(forKey: clientId)
        pendingDraftSnapshots.removeValue(forKey: clientId)
        failedSaves[clientId] = nil
    }

    /// Removes the retirement tombstone (used when a pre-send server rejection leaves the draft editable).
    func unretireDraft(clientId: String) {
        outbox.setRetired(false, draft: clientId)
    }

    /// Immediately saves or updates a `LocalDraftRecord` in `local_drafts`, and records that it is owed
    /// an upload. Never overwrites an existing DB `serverEmailId` with a caller-supplied value. Of several
    /// snapshots of open messages the one made last stays, in whatever order they arrive.
    /// - Parameters:
    ///   - owesUpload: `false` for a copy rebuilt from what the server holds.
    ///   - replacing: A draft this one is a copy of, which goes in the same write.
    @discardableResult
    public func saveLocalDraft(
        _ draft: LocalDraftRecord,
        owesUpload: Bool = true,
        replacing replacedClientId: String? = nil
    ) async throws -> LocalDraftRecord {
        try await saveLocalDraftInternal(draft, fromDebounce: false, owesUpload: owesUpload, replacing: replacedClientId)
    }

    private func saveLocalDraftInternal(
        _ draft: LocalDraftRecord,
        fromDebounce: Bool,
        isUnasked: Bool = false,
        owesUpload: Bool = true,
        replacing replacedClientId: String? = nil
    ) async throws -> LocalDraftRecord {
        let clientId = draft.clientId
        guard !outbox.isRetired(clientId) else {
            return draft
        }

        // A later one, of the message opened again, stays.
        var superseded: LocalDraftRecord?
        if !fromDebounce, !isBehindPending(draft) {
            autoSaveTasks[clientId]?.cancel()
            autoSaveTasks.removeValue(forKey: clientId)
            superseded = pendingDraftSnapshots.removeValue(forKey: clientId)
        }

        var initial = draft
        initial.updatedAt = configuration.now().timeIntervalSince1970
        let snapshot = initial
        let idleDelay = configuration.draftRemoteSyncIdleDelay

        do {
            let saved = try await database.writer.write { [accountId, outbox] db -> LocalDraftRecord in
                if isUnasked { try Self.checkNotHalted(outbox) }
                guard var record = try outbox.storeDraft(snapshot, replacing: replacedClientId, in: db) else {
                    return try LocalDraftRecord.fetchOne(accountId: accountId, clientId: clientId, in: db) ?? snapshot
                }
                if let replacedClientId, let serverEmailId = try Self.removeReplacedDraft(
                    accountId: accountId, clientId: replacedClientId, by: record.clientId, in: db
                ) {
                    record.serverEmailId = serverEmailId
                    try record.update(db)
                }
                if owesUpload {
                    try MutationOutbox.oweDraftUpload(
                        accountId: accountId,
                        localDraftId: record.clientId,
                        notBefore: record.updatedAt + idleDelay,
                        now: record.updatedAt,
                        in: db
                    )
                }
                return record
            }
            lastAutoSaveError = nil
            failedSaves[clientId] = nil
            return saved
        } catch {
            if let superseded { putBack(superseded, after: error) }
            throw error
        }
    }

    /// Keeps a snapshot that was taken out to be stored and wasn't, unless a newer one has come or the draft
    /// is retired. It gets a timer, as `rearmTimers` may have been and gone while it was out; except while
    /// sending is halted, when that is still to come.
    private func putBack(_ snapshot: LocalDraftRecord, after error: any Error) {
        let clientId = snapshot.clientId
        guard !isBehindPending(snapshot), !outbox.isRetired(clientId), !outbox.isOvertaken(snapshot) else { return }
        guard !outbox.isHaltRequested else {
            pendingDraftSnapshots[clientId] = snapshot
            return
        }
        var delay = configuration.draftAutoSaveDebounce
        if !(error is CancellationError) {
            // Less and less often, as it may keep failing: a full disk, say.
            let failures = failedSaves[clientId, default: 0] + 1
            failedSaves[clientId] = failures
            delay = max(delay, min(60, pow(2, Double(min(failures, 16) - 1))))
        }
        scheduleAutoSave(snapshot, after: delay)
    }

    private func isBehindPending(_ draft: LocalDraftRecord) -> Bool {
        guard let revision = draft.revision, let pending = pendingDraftSnapshots[draft.clientId]?.revision
        else { return false }
        return revision < pending
    }

    /// Removes a draft whose content lives on in a copy, unless a send of it is still to happen.
    /// - Returns: its server copy, which the new draft's upload replaces.
    private static func removeReplacedDraft(
        accountId: String,
        clientId: String,
        by newClientId: String,
        in db: Database
    ) throws -> String? {
        guard try !MutationOutbox.hasUnresolvedSend(accountId: accountId, localDraftId: clientId, in: db) else {
            return nil
        }
        let serverId = try String.fetchOne(
            db,
            sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
            arguments: [accountId, clientId]
        )
        try db.execute(
            sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
            arguments: [accountId, clientId]
        )
        try MutationOutbox.moveUploadsInDoubt(accountId: accountId, from: clientId, to: newClientId, in: db)
        // The banner about a refused send offers the draft, and says nothing of one that is gone.
        try db.execute(
            sql: """
                UPDATE pending_mutations SET targetId = ?
                WHERE accountId = ? AND mutationType = ? AND targetId = ? AND state = ? AND attemptId = ?
            """,
            arguments: [
                newClientId, accountId, MutationType.submitEmail.rawValue, clientId,
                PendingMutationState.failed.rawValue, MutationOutbox.unreportedFailureMarker,
            ]
        )
        try MutationOutbox.supersedeDraftUploads(accountId: accountId, localDraftId: clientId, in: db)
        return serverId.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Schedules a debounced local auto-save (`configuration.draftAutoSaveDebounce`, default 1.5s)
    /// and resets the lazy remote sync idle timer (`configuration.draftRemoteSyncIdleDelay`, default 10s).
    public func scheduleAutoSave(_ draft: LocalDraftRecord) {
        var draft = draft
        // Two may be on their way to the database at once, and `putBack` has to tell which is newer.
        draft.revision = draft.revision ?? LocalDraftRecord.nextRevision()
        scheduleAutoSave(draft, after: configuration.draftAutoSaveDebounce)
    }

    private func scheduleAutoSave(_ draft: LocalDraftRecord, after autoSaveDelay: TimeInterval) {
        let clientId = draft.clientId
        guard !outbox.isRetired(clientId), !outbox.isOvertaken(draft), !isBehindPending(draft) else { return }

        pendingDraftSnapshots[clientId] = draft

        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks[clientId] = Task { [weak self] in
            if autoSaveDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(autoSaveDelay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitDebouncedAutoSave(clientId: clientId)
        }

        // Later by as much as the save is put off, since it saves as well.
        let postponement = max(0, autoSaveDelay - configuration.draftAutoSaveDebounce)
        scheduleRemoteSync(clientId: clientId, after: configuration.draftRemoteSyncIdleDelay + postponement)
    }

    /// Schedules a lazy remote sync after `configuration.draftRemoteSyncIdleDelay` (default 10s).
    public func scheduleRemoteSync(clientId: String) {
        scheduleRemoteSync(clientId: clientId, after: configuration.draftRemoteSyncIdleDelay)
    }

    private func scheduleRemoteSync(clientId: String, after remoteDelay: TimeInterval) {
        guard !outbox.isRetired(clientId) else { return }
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks[clientId] = Task { [weak self] in
            if remoteDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remoteDelay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            _ = try? await self.syncDraftNow(clientId: clientId, isUnasked: true)
        }
    }

    /// For what a timer or a stop writes, in that write: nothing may be once sending is halted. What the
    /// user asks for is always stored.
    private static func checkNotHalted(_ outbox: MutationOutbox) throws {
        if outbox.isHaltRequested { throw CancellationError() }
    }

    /// Flushes any pending debounced local auto-save immediately without waiting for the timer.
    public func flushLocalAutoSave(clientId: String) async throws {
        try await flushLocalAutoSave(clientId: clientId, isUnasked: false)
    }

    private func flushLocalAutoSave(clientId: String, isUnasked: Bool) async throws {
        guard !outbox.isRetired(clientId) else {
            pendingDraftSnapshots.removeValue(forKey: clientId)
            return
        }
        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks.removeValue(forKey: clientId)
        if let pending = pendingDraftSnapshots.removeValue(forKey: clientId) {
            do {
                _ = try await saveLocalDraftInternal(pending, fromDebounce: true, isUnasked: isUnasked)
            } catch {
                putBack(pending, after: error)
                if !(error is CancellationError) { lastAutoSaveError = error.localizedDescription }
                throw error
            }
        }
    }

    private func commitDebouncedAutoSave(clientId: String) async {
        autoSaveTasks.removeValue(forKey: clientId)
        guard !outbox.isRetired(clientId) else {
            pendingDraftSnapshots.removeValue(forKey: clientId)
            return
        }
        guard let snapshot = pendingDraftSnapshots.removeValue(forKey: clientId) else { return }
        do {
            _ = try await saveLocalDraftInternal(snapshot, fromDebounce: true, isUnasked: true)
        } catch {
            putBack(snapshot, after: error)
            if !(error is CancellationError) { lastAutoSaveError = error.localizedDescription }
        }
    }

    /// Saves what is still waiting out a debounce and makes every owed upload due, for when the app may
    /// not get to run again. The outbox sends them.
    func finishPendingSyncs(until deadline: ContinuousClock.Instant) async {
        var isOutOfTime: Bool { Task.isCancelled || ContinuousClock.now >= deadline }
        for clientId in Array(pendingDraftSnapshots.keys) {
            guard !isOutOfTime else { return }
            try? await flushLocalAutoSave(clientId: clientId, isUnasked: true)
        }
        guard !isOutOfTime else { return }
        try? await database.writer.write { [accountId, outbox] db in
            try Self.checkNotHalted(outbox)
            let owed = try String.fetchAll(
                db,
                sql: "SELECT targetId FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state IN (?, ?)",
                arguments: [
                    accountId,
                    MutationType.draftSync.rawValue,
                    PendingMutationState.queued.rawValue,
                    PendingMutationState.inFlight.rawValue,
                ]
            )
            for clientId in owed {
                try MutationOutbox.hastenDraftUpload(accountId: accountId, localDraftId: clientId, threading: nil, in: db)
            }
        }
    }

    /// For the snapshots whose timer fired while sending was halted. Their uploads follow from saving them.
    func rearmTimers() {
        pendingDraftSnapshots.filter { autoSaveTasks[$0.key] == nil }.values.forEach(scheduleAutoSave)
    }

    // MARK: - Remote Draft Sync

    /// Uploads what the draft owes now (called on 10s idle or compose close) and waits for the outbox to
    /// try it, so it goes out in order with every other change.
    /// - Returns: the server email ID, or `nil` if the upload is still waiting or the draft is retired.
    @discardableResult
    public func syncDraftNow(
        clientId: String,
        threading: ComposeThreadingContext? = nil
    ) async throws -> String? {
        try await syncDraftNow(clientId: clientId, threading: threading, isUnasked: false)
    }

    private func syncDraftNow(
        clientId: String,
        threading: ComposeThreadingContext? = nil,
        isUnasked: Bool
    ) async throws -> String? {
        guard !outbox.isRetired(clientId) else { return nil }
        // Flush any buffered local auto-save first.
        try await flushLocalAutoSave(clientId: clientId, isUnasked: isUnasked)
        // The idle timer must not cancel itself: the database refuses writes of a cancelled task.
        if !isUnasked {
            remoteSyncTasks[clientId]?.cancel()
            remoteSyncTasks.removeValue(forKey: clientId)
        }

        // The row to judge by afterwards: older ones are only history.
        let owed = try await database.writer.write { [accountId, outbox] db -> String? in
            if isUnasked { try Self.checkNotHalted(outbox) }
            guard try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            ) != nil else {
                throw SyncEngineError.draftNotFound(clientId)
            }
            try MutationOutbox.hastenDraftUpload(accountId: accountId, localDraftId: clientId, threading: threading, in: db)
            return try MutationOutbox.unresolvedDraftUploads(accountId: accountId, localDraftId: clientId, in: db).last?.id
        }
        // A task of its own: the caller may be the idle timer, which a new edit cancels, and a cancelled
        // flush takes no rows.
        try await Task { [outbox] in
            _ = try await outbox.flush()
            await outbox.waitForFlush()
        }.value
        guard !outbox.isRetired(clientId) else { return nil }

        let (row, serverEmailId) = try await database.reader.read {
            [accountId] db -> (PendingMutationRecord?, String?) in
            let row = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, owed]
            )
            let serverEmailId = try String.fetchOne(
                db,
                sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            )
            return (row, serverEmailId)
        }
        switch row?.parsedState {
        case .queued, .needsReconcile:
            return nil
        case .inFlight:
            throw SyncEngineError.invalidOperation("The outcome of the draft upload could not be stored")
        case .failed:
            throw SyncEngineError.invalidOperation(row?.lastError ?? "The draft could not be uploaded")
        case .acked, nil:
            return serverEmailId
        }
    }

    /// Discards a draft locally and destroys its remote server draft (if any).
    public func discardDraft(clientId: String) async throws {
        await retireDraftAndAwaitInFlightSync(clientId: clientId)

        let now = configuration.now()
        // In one write, so that the server copy is never forgotten before its removal is queued.
        try await database.writer.write { [accountId, projector] db in
            let serverId = try String.fetchOne(
                db,
                sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            )
            try db.execute(
                sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            )
            try MutationOutbox.supersedeDraftUploads(accountId: accountId, localDraftId: clientId, in: db)
            if let serverId, !serverId.isEmpty {
                try MutationOutbox.applyAndInsertEmailDestroy(
                    accountId: accountId, emailIds: [serverId], from: .drafts, now: now, projector: projector, in: db
                )
            }
        }
    }

    // MARK: - Attachments

    /// Uploads the file of a draft's attachment, or joins its upload under way, and records the result in
    /// the stored draft. It runs on if the caller goes away, as Compose does when closed, and waits while
    /// uploads are paused. A file that has its blob already is not uploaded again.
    /// - Returns: the attachment with its blob.
    public func uploadAttachment(_ attachment: EmailAttachmentValue) async throws -> EmailAttachmentValue {
        guard !isStopped else { throw CancellationError() }
        guard let file = attachment.localFile else { throw SyncEngineError.attachedFileMissing }
        if let running = attachmentUploads[file] {
            return try await running.value
        }
        let task = Task {
            defer {
                attachmentUploads[file] = nil
                uploadsChanged()
            }
            do {
                try await waitWhilePaused()
                var uploaded = outbox.withLatestBlob(attachment, stored: try await storedDraft(naming: file))
                if !uploaded.isUploaded {
                    let blob = try await upload(file, type: attachment.type)
                    uploaded.blobId = blob.blobId
                    uploaded.size = blob.size
                }
                outbox.uploadedFiles.withLock { [uploaded] in $0[file] = uploaded }
                // Removed, or signed out, meanwhile.
                try Task.checkCancellation()
                refusedAttachments.remove(file)
                // If this fails, the draft still has it as unfinished, and it is recorded next time.
                try? await record(uploaded)
                return uploaded
            } catch {
                if MutationOutbox.verdict(on: error) == .refused {
                    refusedAttachments.insert(file)
                }
                // `tendAttachments` cancels it then.
                guard database.draftAttachments.contains(file) else { throw SyncEngineError.attachedFileMissing }
                throw error
            }
        }
        attachmentUploads[file] = task
        return try await task.value
    }

    /// For an attachment that was removed. The stored draft may still name it until its next save.
    public func cancelUpload(of file: String) {
        refusedAttachments.insert(file)
        attachmentUploads[file]?.cancel()
    }

    private func storedDraft(naming file: String) async throws -> LocalDraftRecord? {
        try await database.reader.read { [accountId] db in
            try LocalDraftRecord.withLocalFiles(accountId: accountId, in: db)
                .first { $0.parsedAttachments.contains { $0.localFile == file } }
        }
    }

    private func upload(_ file: String, type: String) async throws -> BlobUploadResponse {
        while true {
            try await waitWhilePaused()
            guard let url = database.draftAttachments.url(for: file) else { throw SyncEngineError.attachedFileMissing }
            let request = Task { [client, accountId] in
                try await client.blobTransfer().upload(accountId: accountId, fileURL: url, contentType: type)
            }
            uploadRequests[file] = request
            defer { uploadRequests[file] = nil }
            do {
                return try await withTaskCancellationHandler {
                    try await request.value
                } onCancel: {
                    request.cancel()
                }
            } catch where request.isCancelled && !Task.isCancelled {
                // Cut off by a halt: once more after it.
            }
        }
    }

    /// Throws if the upload is no longer wanted.
    private func waitWhilePaused() async throws {
        if areUploadsPaused {
            pausedUploads += 1
            uploadsChanged()
            await waitForUploads { areUploadsPaused && !isStopped }
            pausedUploads -= 1
        }
        try Task.checkCancellation()
        guard !isStopped else { throw CancellationError() }
    }

    /// Waits while `condition` holds, looking again after each `uploadsChanged`, but not beyond
    /// `deadline` or the cancellation of the calling task.
    private func waitForUploads(
        until deadline: ContinuousClock.Instant? = nil, while condition: () -> Bool
    ) async {
        let timer = deadline.map { deadline in
            Task {
                try? await Task.sleep(until: deadline)
                uploadsChanged()
            }
        }
        defer { timer?.cancel() }
        await withTaskCancellationHandler {
            while condition(), !Task.isCancelled, deadline.map({ ContinuousClock.now < $0 }) ?? true {
                await withCheckedContinuation { uploadWaiters.append($0) }
            }
        } onCancel: {
            Task { await self.uploadsChanged() }
        }
    }

    /// Has everything in `waitForUploads` look again.
    func uploadsChanged() {
        let waiters = uploadWaiters
        uploadWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// None starts while sending is halted. They go on by themselves once it is resumed.
    private var areUploadsPaused: Bool { outbox.isHaltRequested }

    /// Cuts off those under way when sending was halted, unless it has been resumed.
    func cutOffPausedUploads() {
        guard areUploadsPaused else { return }
        uploadRequests.values.forEach { $0.cancel() }
    }

    /// Returns once paused uploads are done with the database, or at `deadline`.
    func waitForUploadsToPause(until deadline: ContinuousClock.Instant) async {
        await waitForUploads(until: deadline) { areUploadsPaused && pausedUploads < attachmentUploads.count }
    }

    /// Puts the blob in the stored draft, which then owes the server a copy with it.
    private func record(_ uploaded: EmailAttachmentValue) async throws {
        guard let file = uploaded.localFile else { return }
        let now = configuration.now().timeIntervalSince1970
        // An open message is likely to be saved again shortly.
        let notBefore = database.draftAttachments.isHeld(file) ? now + configuration.draftRemoteSyncIdleDelay : nil
        try await database.writer.write { [accountId, outbox] db in
            for draft in try LocalDraftRecord.withLocalFiles(accountId: accountId, in: db) {
                var attachments = draft.parsedAttachments
                guard let index = attachments.firstIndex(where: { $0.localFile == file }) else { continue }
                let latest = outbox.withLatestBlob(attachments[index], stored: nil)
                guard latest != attachments[index] else { continue }
                attachments[index] = latest
                try LocalDraftRecord.setAttachments(
                    attachments, accountId: accountId, clientId: draft.clientId, in: db
                )
                try db.execute(
                    sql: "UPDATE local_drafts SET updatedAt = ? WHERE accountId = ? AND clientId = ?",
                    arguments: [now, accountId, draft.clientId]
                )
                try MutationOutbox.oweDraftUpload(
                    accountId: accountId, localDraftId: draft.clientId, notBefore: notBefore, now: now, in: db
                )
            }
        }
    }

    /// Removes the attached files no draft needs any more, and uploads those of stored drafts that the
    /// server doesn't have, open in Compose or not. Cheap if there is nothing to do.
    public func tendAttachments() async {
        guard !isStopped, !areUploadsPaused else { return }
        try? await database.removeUnusedDraftAttachments()
        for (file, upload) in attachmentUploads where !database.draftAttachments.contains(file) {
            upload.cancel()
        }
        uploadsChanged()
        isUploadPassNeeded = true
        guard leftoverUploads == nil, !isStopped else { return }
        leftoverUploads = Task {
            defer {
                leftoverUploads = nil
                uploadsChanged()
            }
            while isUploadPassNeeded, !Task.isCancelled {
                isUploadPassNeeded = false
                await uploadLeftoverAttachments()
            }
        }
    }

    /// One at a time, to leave room for mail. What fails waits for the next call: at the latest, the next
    /// sync that succeeds.
    private func uploadLeftoverAttachments() async {
        for attachment in await leftoverAttachments() {
            guard !Task.isCancelled else { return }
            do {
                _ = try await uploadAttachment(attachment)
            } catch {
                // Offline, so the others would fail too, unless it was just removed.
                if MutationOutbox.verdict(on: error) == .unjudged,
                   attachment.localFile.map(database.draftAttachments.contains) == true { return }
            }
        }
    }

    /// Those still to be uploaded without the user asking.
    private func leftoverAttachments() async -> [EmailAttachmentValue] {
        let drafts = (try? await database.reader.read { [accountId] db in
            try LocalDraftRecord.withLocalFiles(accountId: accountId, in: db)
        }) ?? []
        let store = database.draftAttachments
        return drafts.flatMap(\.parsedAttachments).filter { attachment in
            guard !attachment.isUploaded, !attachment.awaitsRetry, let file = attachment.localFile else { return false }
            return store.contains(file) && !refusedAttachments.contains(file)
        }
    }

    func hasLeftoverAttachments() async -> Bool {
        await !leftoverAttachments().isEmpty
    }

    /// Lets uploads under way finish, for when the app may not get to run again.
    func waitForAttachmentUploads(until deadline: ContinuousClock.Instant) async {
        await tendAttachments()
        await waitForUploads(until: deadline) { !attachmentUploads.isEmpty || leftoverUploads != nil }
    }

    /// Ends uploads for good, for sign-out.
    func stopAttachmentUploads() async {
        isStopped = true
        leftoverUploads?.cancel()
        let uploads = Array(attachmentUploads.values)
        uploads.forEach { $0.cancel() }
        uploadsChanged()
        await leftoverUploads?.value
        for upload in uploads { _ = await upload.result }
    }

    /// Fetches a local draft by `clientId`.
    public func fetchLocalDraft(clientId: String) async throws -> LocalDraftRecord? {
        try await database.reader.read { db in
            try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            )
        }
    }

    /// Cancels all pending auto-save and lazy remote sync timers (e.g., on sign-out or shutdown).
    public func cancelAllPendingTimers() {
        for task in autoSaveTasks.values { task.cancel() }
        autoSaveTasks.removeAll()
        for task in remoteSyncTasks.values { task.cancel() }
        remoteSyncTasks.removeAll()
        pendingDraftSnapshots.removeAll()
    }

    // MARK: - Shared Message Builder Helpers (Also Used by ComposeSubmissionManager)

    /// Builds an RFC 8621 `EmailCreate` from a `LocalDraftRecord`, compiling Markdown via `MarkdownToEmailHTML`,
    /// preserving `In-Reply-To`/`References`, reusing existing attachment `blobId`s, and optionally stripping `Bcc`.
    func buildEmailCreate(
        from draft: LocalDraftRecord,
        identity: IdentityRecord?,
        mailboxId: String,
        includeBccHeader: Bool,
        includeDraftKeyword: Bool,
        messageId: String,
        threading: ComposeThreadingContext
    ) -> EmailCreate {
        let fromAddresses: [EmailAddress]? = identity.map {
            [EmailAddress(name: $0.name.isEmpty ? nil : $0.name, email: MailAddress.ascii($0.email))]
        }
        let toAddresses = StorageJSON.parseAddresses(from: draft.toJson)
            .map { EmailAddress(name: $0.name, email: MailAddress.ascii($0.email)) }
        let ccAddresses = StorageJSON.parseAddresses(from: draft.ccJson)
            .map { EmailAddress(name: $0.name, email: MailAddress.ascii($0.email)) }
        let bccAddresses = StorageJSON.parseAddresses(from: draft.bccJson)
            .map { EmailAddress(name: $0.name, email: MailAddress.ascii($0.email)) }
        // Every send and draft upload is built here, so this is where the identity's Reply-To is applied.
        // Its Bcc is not: compose adds that to the draft, where the user can remove it.
        let replyToAddresses = StorageJSON.parseAddresses(from: draft.replyToJson ?? identity?.replyToJson ?? "[]")
            .map { EmailAddress(name: $0.name, email: MailAddress.ascii($0.email)) }

        let plainText: String
        let htmlContent: String?
        if let rawHtml = draft.bodyHtml,
           !rawHtml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Rich HTML draft (e.g. Squire): send clean HTML + derived plain text directly
            // without running through `MarkdownToEmailHTML`.
            plainText = draft.bodyMarkdown
            htmlContent = rawHtml
        } else {
            // Legacy Markdown draft fallback
            let compiled = markdownCompiler.compile(draft.bodyMarkdown)
            plainText = compiled.plainText
            htmlContent = compiled.html
        }

        var bodyValues: [String: EmailBodyValue] = [
            "text": EmailBodyValue(value: plainText),
        ]
        let textBodyParts = [EmailBodyPart(partId: "text", type: "text/plain")]

        var htmlBodyParts: [EmailBodyPart]? = nil
        if let htmlContent, !htmlContent.isEmpty {
            bodyValues["html"] = EmailBodyValue(value: htmlContent)
            htmlBodyParts = [EmailBodyPart(partId: "html", type: "text/html")]
        }

        // Reuse existing `blobId`s directly for forwarded or pre-uploaded attachments.
        // Those the server doesn't have yet follow in a later copy of the draft; a send waits for them.
        let storedAttachments = draft.parsedAttachments.filter(\.isUploaded)
        let attachmentParts: [EmailBodyPart]? = storedAttachments.isEmpty ? nil : storedAttachments.map { att in
            EmailBodyPart(
                blobId: att.blobId,
                size: att.size,
                name: att.name,
                type: att.type,
                disposition: att.disposition ?? "attachment",
                cid: att.cid
            )
        }

        var keywords: [String: Bool] = [EmailKeyword.seen: true]
        if includeDraftKeyword {
            keywords[EmailKeyword.draft] = true
        }

        return EmailCreate(
            mailboxIds: [mailboxId: true],
            keywords: keywords,
            receivedAt: nil,
            from: fromAddresses,
            to: toAddresses.isEmpty ? nil : toAddresses,
            cc: ccAddresses.isEmpty ? nil : ccAddresses,
            bcc: (includeBccHeader && !bccAddresses.isEmpty) ? bccAddresses : nil,
            replyTo: replyToAddresses.isEmpty ? nil : replyToAddresses,
            subject: draft.subject,
            sentAt: configuration.now(),
            inReplyTo: threading.inReplyTo.isEmpty ? nil : threading.inReplyTo,
            references: threading.references.isEmpty ? nil : threading.references,
            bodyValues: bodyValues,
            textBody: textBodyParts,
            htmlBody: htmlBodyParts,
            attachments: attachmentParts,
            headers: nil
        )
    }

    /// Encodes `EmailCreate` into a JMAP JSON object including RFC 8621 §4.1.2 top-level
    /// `"messageId": [normalizedMessageId]` (avoiding conflicting raw `Message-ID` headers per RFC 8621 §4.6).
    static func encodeEmailCreateWithMessageId(
        _ emailCreate: EmailCreate,
        messageId: String
    ) throws -> JSONValue {
        let encoded = try JSONValue.from(emailCreate)
        guard case .object(var dict) = encoded else {
            return encoded
        }
        let normalized = SyncRecordMapper.normalizeMessageID(messageId)
        if !normalized.isEmpty {
            dict["messageId"] = .array([.string(normalized)])
        }
        return .object(dict)
    }

    static func resolveThreadingContext(
        accountId: String,
        inReplyToEmailId: String?,
        in db: Database
    ) throws -> ComposeThreadingContext {
        guard let inReplyToEmailId, !inReplyToEmailId.isEmpty,
              let parent = try EmailRecord.fetchOne(accountId: accountId, id: inReplyToEmailId, in: db),
              let parentMsgId = parent.messageIdHeader, !parentMsgId.isEmpty
        else {
            return ComposeThreadingContext()
        }

        let normalizedParent = SyncRecordMapper.normalizeMessageID(parentMsgId)
        var refs: [String] = []
        var seen = Set<String>()

        // Prefer stored RFC 5322 References from parent when available; otherwise gather non-draft ancestors in thread.
        let storedParentRefs = parent.parsedReferences
        if !storedParentRefs.isEmpty {
            for raw in storedParentRefs {
                let norm = SyncRecordMapper.normalizeMessageID(raw)
                if !norm.isEmpty && norm != normalizedParent && seen.insert(norm).inserted {
                    refs.append(norm)
                }
            }
        } else {
            let threadRows = try EmailRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM emails
                    WHERE accountId = ? AND threadId = ? AND messageIdHeader IS NOT NULL
                      AND receivedAt <= ?
                    ORDER BY receivedAt ASC, rowid ASC
                """,
                arguments: [accountId, parent.threadId, parent.receivedAt]
            )
            for row in threadRows {
                if row.parsedKeywords[EmailKeyword.draft] == true {
                    continue
                }
                guard let raw = row.messageIdHeader else { continue }
                let norm = SyncRecordMapper.normalizeMessageID(raw)
                if !norm.isEmpty && norm != normalizedParent && seen.insert(norm).inserted {
                    refs.append(norm)
                }
            }
        }

        // Per RFC 5322 §3.6.4, the parent's Message-ID must be last in References.
        if !normalizedParent.isEmpty {
            refs.append(normalizedParent)
        }
        return ComposeThreadingContext(
            inReplyTo: [normalizedParent],
            references: refs
        )
    }

    static func generateMessageID(senderEmail: String?) -> String {
        let domain: String
        if let senderEmail,
           let atIdx = senderEmail.lastIndex(of: "@") {
            let host = String(senderEmail[senderEmail.index(after: atIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            domain = host.isEmpty ? "fastermail.local" : MailAddress.asciiDomain(host)
        } else {
            domain = "fastermail.local"
        }
        return "\(UUID().uuidString.lowercased())@\(domain)"
    }
}
