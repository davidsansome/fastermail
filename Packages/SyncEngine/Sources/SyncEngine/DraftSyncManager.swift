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
/// uploads/reuse. The uploads themselves are `draftSync` rows that the outbox sends.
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
    }

    /// Removes the retirement tombstone (used when a pre-send server rejection leaves the draft editable).
    func unretireDraft(clientId: String) {
        outbox.setRetired(false, draft: clientId)
    }

    /// Immediately saves or updates a `LocalDraftRecord` in `local_drafts`, and records that it is owed
    /// an upload. Never overwrites an existing DB `serverEmailId` with a caller-supplied value, and cancels
    /// any pending debounced snapshot so stale edits cannot overwrite this explicit save.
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
        owesUpload: Bool = true,
        replacing replacedClientId: String? = nil
    ) async throws -> LocalDraftRecord {
        let clientId = draft.clientId
        guard !outbox.isRetired(clientId) else {
            return draft
        }

        if !fromDebounce {
            autoSaveTasks[clientId]?.cancel()
            autoSaveTasks.removeValue(forKey: clientId)
            pendingDraftSnapshots.removeValue(forKey: clientId)
        }

        var initial = draft
        initial.accountId = accountId
        initial.updatedAt = configuration.now().timeIntervalSince1970
        let snapshot = initial
        let idleDelay = configuration.draftRemoteSyncIdleDelay

        let saved = try await database.writer.write { [accountId] db -> LocalDraftRecord in
            var record = snapshot
            // Never overwrite a DB-owned `serverEmailId` with a stale caller value.
            if let existingRow = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, record.clientId]
            ) {
                if let dbServerId = existingRow.serverEmailId, !dbServerId.isEmpty {
                    record.serverEmailId = dbServerId
                }
            }
            if let replacedClientId {
                record.serverEmailId = try Self.removeReplacedDraft(
                    accountId: accountId, clientId: replacedClientId, by: record.clientId, in: db
                ) ?? record.serverEmailId
            }
            try record.save(db)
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
        return saved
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
        try MutationOutbox.supersedeDraftUploads(accountId: accountId, localDraftId: clientId, in: db)
        return serverId.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Schedules a debounced local auto-save (`configuration.draftAutoSaveDebounce`, default 1.5s)
    /// and resets the lazy remote sync idle timer (`configuration.draftRemoteSyncIdleDelay`, default 10s).
    public func scheduleAutoSave(_ draft: LocalDraftRecord) {
        let clientId = draft.clientId
        guard !outbox.isRetired(clientId) else { return }

        pendingDraftSnapshots[clientId] = draft

        autoSaveTasks[clientId]?.cancel()
        let autoSaveDelay = configuration.draftAutoSaveDebounce
        autoSaveTasks[clientId] = Task { [weak self] in
            if autoSaveDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(autoSaveDelay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitDebouncedAutoSave(clientId: clientId)
        }

        scheduleRemoteSync(clientId: clientId)
    }

    /// Schedules a lazy remote sync after `configuration.draftRemoteSyncIdleDelay` (default 10s).
    public func scheduleRemoteSync(clientId: String) {
        guard !outbox.isRetired(clientId) else { return }
        remoteSyncTasks[clientId]?.cancel()
        let remoteDelay = configuration.draftRemoteSyncIdleDelay
        remoteSyncTasks[clientId] = Task { [weak self] in
            if remoteDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remoteDelay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            _ = try? await self.syncDraftNow(clientId: clientId)
        }
    }

    /// Flushes any pending debounced local auto-save immediately without waiting for the timer.
    public func flushLocalAutoSave(clientId: String) async throws {
        guard !outbox.isRetired(clientId) else {
            pendingDraftSnapshots.removeValue(forKey: clientId)
            return
        }
        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks.removeValue(forKey: clientId)
        if let pending = pendingDraftSnapshots.removeValue(forKey: clientId) {
            do {
                _ = try await saveLocalDraftInternal(pending, fromDebounce: true)
            } catch {
                // Preserve snapshot if no newer edit arrived so text is never silently lost.
                if pendingDraftSnapshots[clientId] == nil && !outbox.isRetired(clientId) {
                    pendingDraftSnapshots[clientId] = pending
                }
                lastAutoSaveError = error.localizedDescription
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
            _ = try await saveLocalDraftInternal(snapshot, fromDebounce: true)
        } catch {
            // Do not silently drop local save failures: retain snapshot and record error.
            if pendingDraftSnapshots[clientId] == nil && !outbox.isRetired(clientId) {
                pendingDraftSnapshots[clientId] = snapshot
            }
            lastAutoSaveError = error.localizedDescription
        }
    }

    /// Saves what is still waiting out a debounce and makes every owed upload due, for when the app may
    /// not get to run again. The outbox sends them.
    func finishPendingSyncs(until deadline: ContinuousClock.Instant) async {
        var isOutOfTime: Bool { Task.isCancelled || ContinuousClock.now >= deadline }
        for clientId in Array(pendingDraftSnapshots.keys) {
            guard !isOutOfTime else { return }
            try? await flushLocalAutoSave(clientId: clientId)
        }
        guard !isOutOfTime else { return }
        try? await database.writer.write { [accountId] db in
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

    /// Stops the timers, so that none writes once the database is closed. What they were waiting to
    /// write stays, for `rearmTimers` or `finishPendingSyncs`.
    func disarmTimers(ifStill resumption: Int) {
        guard outbox.resumption == resumption else { return }
        for task in autoSaveTasks.values { task.cancel() }
        for task in remoteSyncTasks.values { task.cancel() }
    }

    func rearmTimers() {
        let unsaved = autoSaveTasks.filter(\.value.isCancelled).compactMap { pendingDraftSnapshots[$0.key] }
        let unsynced = Array(remoteSyncTasks.filter(\.value.isCancelled).keys)
        unsaved.forEach(scheduleAutoSave)
        unsynced.forEach(scheduleRemoteSync)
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
        guard !outbox.isRetired(clientId) else { return nil }
        // Flush any buffered local auto-save first.
        try await flushLocalAutoSave(clientId: clientId)
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks.removeValue(forKey: clientId)

        // The row to judge by afterwards: older ones are only history.
        let owed = try await database.writer.write { [accountId] db -> String? in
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
        // A task of its own: the caller may be the idle timer, cancelled just above, and a cancelled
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

    /// Uploads a new local attachment blob via `JMAPBlobTransfer` and returns an `EmailAttachmentValue`
    /// whose `blobId` can be attached to `LocalDraftRecord.attachmentsJson`.
    public func uploadAttachment(
        data: Data,
        filename: String,
        contentType: String
    ) async throws -> EmailAttachmentValue {
        let transfer = try await client.blobTransfer()
        let uploaded = try await transfer.upload(
            accountId: accountId,
            data: data,
            contentType: contentType
        )
        return EmailAttachmentValue(
            partId: nil,
            blobId: uploaded.blobId,
            name: filename,
            type: uploaded.type,
            size: uploaded.size,
            cid: nil,
            disposition: "attachment"
        )
    }

    /// Streams a local attachment file directly to JMAP `uploadUrl` without buffering in memory.
    public func uploadAttachment(
        fileURL: URL,
        filename: String,
        contentType: String
    ) async throws -> EmailAttachmentValue {
        let transfer = try await client.blobTransfer()
        let uploaded = try await transfer.upload(
            accountId: accountId,
            fileURL: fileURL,
            contentType: contentType
        )
        return EmailAttachmentValue(
            partId: nil,
            blobId: uploaded.blobId,
            name: filename,
            type: uploaded.type,
            size: uploaded.size,
            cid: nil,
            disposition: "attachment"
        )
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
            [EmailAddress(name: $0.name.isEmpty ? nil : $0.name, email: $0.email)]
        }
        let toAddresses = StorageJSON.parseAddresses(from: draft.toJson)
            .map { EmailAddress(name: $0.name, email: $0.email) }
        let ccAddresses = StorageJSON.parseAddresses(from: draft.ccJson)
            .map { EmailAddress(name: $0.name, email: $0.email) }
        let bccAddresses = StorageJSON.parseAddresses(from: draft.bccJson)
            .map { EmailAddress(name: $0.name, email: $0.email) }
        // Every send and draft upload is built here, so this is where the identity's Reply-To is applied.
        // Its Bcc is not: compose adds that to the draft, where the user can remove it.
        let replyToAddresses = StorageJSON.parseAddresses(from: draft.replyToJson ?? identity?.replyToJson ?? "[]")
            .map { EmailAddress(name: $0.name, email: $0.email) }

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
        let storedAttachments = StorageJSON.decode([EmailAttachmentValue].self, from: draft.attachmentsJson) ?? []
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

    static func resolveIdentity(
        accountId: String,
        preferredId: String?,
        in db: Database
    ) throws -> IdentityRecord? {
        if let preferredId, !preferredId.isEmpty,
           let exact = try IdentityRecord.fetchOne(
               db,
               sql: "SELECT * FROM identities WHERE accountId = ? AND id = ?",
               arguments: [accountId, preferredId]
           ) {
            return exact
        }
        return try IdentityRecord.fetchOne(
            db,
            sql: "SELECT * FROM identities WHERE accountId = ? ORDER BY id ASC LIMIT 1",
            arguments: [accountId]
        )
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
            domain = host.isEmpty ? "fastermail.local" : host
        } else {
            domain = "fastermail.local"
        }
        return "\(UUID().uuidString.lowercased())@\(domain)"
    }
}
