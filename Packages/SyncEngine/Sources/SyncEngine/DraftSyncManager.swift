import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Reply/forward threading headers attached to a draft or outgoing message.
public struct ComposeThreadingContext: Sendable, Equatable {
    public let inReplyTo: [String]
    public let references: [String]

    public init(inReplyTo: [String] = [], references: [String] = []) {
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

/// Manages local draft auto-saving (1.5s debounce to `local_drafts`), lazy remote syncing
/// (10s idle / background / compose close), create-new + destroy-old single-request batching,
/// Markdown-to-email-HTML compilation, and attachment blob uploads/reuse.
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
    private var inFlightSyncTasks: [String: Task<String?, Error>] = [:]
    private var dirtyDuringSync: Set<String> = []
    private var retiredDraftIds: Set<String> = []
    /// Drafts whose remote sync has started and neither succeeded nor been queued in the outbox, e.g.
    /// because the database closed under it.
    private var owedSyncs: Set<String> = []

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

    /// Retires a draft (e.g., when sending or discarding): cancels pending auto-save and lazy
    /// remote sync timers, clears any buffered snapshot, and tombstones `clientId` so late
    /// auto-saves or background syncs are safe no-ops and never resurrect a sent/discarded draft.
    public func retireDraft(clientId: String) {
        retiredDraftIds.insert(clientId)
        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks.removeValue(forKey: clientId)
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks.removeValue(forKey: clientId)
        pendingDraftSnapshots.removeValue(forKey: clientId)
        dirtyDuringSync.remove(clientId)
        owedSyncs.remove(clientId)
    }

    /// Retires a draft and awaits any currently in-flight remote sync for `clientId` so no
    /// background `Email/set` can race with submission or leave an orphaned server draft.
    public func retireDraftAndAwaitInFlightSync(clientId: String) async {
        retireDraft(clientId: clientId)
        if let activeSync = inFlightSyncTasks[clientId] {
            _ = try? await activeSync.value
        }
    }

    /// Removes the retirement tombstone (used when a pre-send server rejection leaves the draft editable).
    func unretireDraft(clientId: String) {
        retiredDraftIds.remove(clientId)
    }

    /// Immediately saves or updates a `LocalDraftRecord` in `local_drafts`.
    /// Never overwrites an existing DB `serverEmailId` with a caller-supplied value, and cancels
    /// any pending debounced snapshot so stale edits cannot overwrite this explicit save.
    @discardableResult
    public func saveLocalDraft(_ draft: LocalDraftRecord) async throws -> LocalDraftRecord {
        try await saveLocalDraftInternal(draft, fromDebounce: false)
    }

    private func saveLocalDraftInternal(
        _ draft: LocalDraftRecord,
        fromDebounce: Bool
    ) async throws -> LocalDraftRecord {
        let clientId = draft.clientId
        guard !retiredDraftIds.contains(clientId) else {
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

        let saved = try await database.writer.write { db -> LocalDraftRecord in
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
            try record.save(db)
            return record
        }
        lastAutoSaveError = nil
        return saved
    }

    /// Schedules a debounced local auto-save (`configuration.draftAutoSaveDebounce`, default 1.5s)
    /// and resets the lazy remote sync idle timer (`configuration.draftRemoteSyncIdleDelay`, default 10s).
    public func scheduleAutoSave(_ draft: LocalDraftRecord) {
        let clientId = draft.clientId
        guard !retiredDraftIds.contains(clientId) else { return }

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
        guard !retiredDraftIds.contains(clientId) else { return }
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
        guard !retiredDraftIds.contains(clientId) else {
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
                if pendingDraftSnapshots[clientId] == nil && !retiredDraftIds.contains(clientId) {
                    pendingDraftSnapshots[clientId] = pending
                }
                lastAutoSaveError = error.localizedDescription
                throw error
            }
        }
    }

    private func commitDebouncedAutoSave(clientId: String) async {
        autoSaveTasks.removeValue(forKey: clientId)
        guard !retiredDraftIds.contains(clientId) else {
            pendingDraftSnapshots.removeValue(forKey: clientId)
            return
        }
        guard let snapshot = pendingDraftSnapshots.removeValue(forKey: clientId) else { return }
        do {
            _ = try await saveLocalDraftInternal(snapshot, fromDebounce: true)
        } catch {
            // Do not silently drop local save failures: retain snapshot and record error.
            if pendingDraftSnapshots[clientId] == nil && !retiredDraftIds.contains(clientId) {
                pendingDraftSnapshots[clientId] = snapshot
            }
            lastAutoSaveError = error.localizedDescription
        }
    }

    /// Saves what is still waiting out a debounce and syncs what is waiting out the idle delay, for when
    /// the app may not get to run again. Offline, the sync queues it in the outbox. Once cancelled or past
    /// the deadline, no further draft is started.
    func finishPendingSyncs(until deadline: ContinuousClock.Instant) async {
        var isOutOfTime: Bool { Task.isCancelled || ContinuousClock.now >= deadline }
        for clientId in Array(pendingDraftSnapshots.keys) {
            guard !isOutOfTime else { return }
            try? await flushLocalAutoSave(clientId: clientId)
        }
        // Those in flight are awaited below.
        for clientId in owedSyncs.union(remoteSyncTasks.keys).subtracting(inFlightSyncTasks.keys) {
            guard !isOutOfTime else { return }
            _ = try? await syncDraftNow(clientId: clientId)
        }
        for task in Array(inFlightSyncTasks.values) {
            _ = try? await task.value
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
        let unsynced = Set(remoteSyncTasks.filter(\.value.isCancelled).map(\.key))
            .union(owedSyncs.subtracting(inFlightSyncTasks.keys).subtracting(remoteSyncTasks.keys))
        unsaved.forEach(scheduleAutoSave)
        unsynced.forEach(scheduleRemoteSync)
    }

    // MARK: - Remote Draft Sync (Bundled Create-New + Destroy-Old)

    /// Syncs a local draft to the JMAP server immediately (called on 10s idle, backgrounding, or compose close).
    /// Serialized per `clientId` (at most one in-flight `Email/set` per draft; concurrent callers await
    /// the active sync and re-sync once if dirty).
    /// Bundles creating the new draft Email AND destroying the previous `serverEmailId` in a single `Email/set`
    /// request, updating `local_drafts.serverEmailId` and `id_mappings`.
    /// Returns the newly assigned server email ID (or nil if queued offline / retired).
    @discardableResult
    public func syncDraftNow(
        clientId: String,
        threading: ComposeThreadingContext? = nil,
        queueIfOffline: Bool = true
    ) async throws -> String? {
        guard !retiredDraftIds.contains(clientId) else {
            return nil
        }

        owedSyncs.insert(clientId)
        // Flush any buffered local auto-save before joining or starting a remote sync.
        try await flushLocalAutoSave(clientId: clientId)
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks.removeValue(forKey: clientId)

        // Serialize per `clientId`: if a sync is already in flight, mark dirty and await it.
        if let existingTask = inFlightSyncTasks[clientId] {
            dirtyDuringSync.insert(clientId)
            let existingResult = try await existingTask.value
            if retiredDraftIds.contains(clientId) {
                return nil
            }
            if dirtyDuringSync.remove(clientId) != nil {
                // Re-sync once with the latest local draft state if still present.
                return try await syncDraftNow(
                    clientId: clientId,
                    threading: threading,
                    queueIfOffline: queueIfOffline
                )
            }
            return existingResult
        }

        let task = Task<String?, Error> {
            try await self.performSingleDraftSync(
                clientId: clientId,
                threading: threading,
                queueIfOffline: queueIfOffline
            )
        }
        inFlightSyncTasks[clientId] = task
        defer {
            inFlightSyncTasks.removeValue(forKey: clientId)
        }

        let result: String?
        do {
            result = try await task.value
        } catch SyncEngineError.draftNotFound(let missing) {
            owedSyncs.remove(clientId)
            throw SyncEngineError.draftNotFound(missing)
        }
        // Synced, or queued in the outbox.
        owedSyncs.remove(clientId)

        // If another edit arrived while we were syncing and the draft is still active, run one follow-up pass.
        if !retiredDraftIds.contains(clientId), dirtyDuringSync.remove(clientId) != nil {
            let stillExists = (try? await database.reader.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, clientId]
                ) != nil
            }) ?? false
            if stillExists {
                return try await syncDraftNow(
                    clientId: clientId,
                    threading: threading,
                    queueIfOffline: queueIfOffline
                )
            }
        }

        return result
    }

    private func performSingleDraftSync(
        clientId: String,
        threading: ComposeThreadingContext?,
        queueIfOffline: Bool
    ) async throws -> String? {
        guard !retiredDraftIds.contains(clientId) else { return nil }

        let (draft, draftsMailboxId, identity, resolvedThreading, preEmailState) = try await database.reader.read {
            db -> (LocalDraftRecord, String, IdentityRecord?, ComposeThreadingContext, String?) in
            guard let draft = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            ) else {
                throw SyncEngineError.draftNotFound(clientId)
            }
            guard let draftsId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.drafts,
                in: db
            ) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.drafts)
            }
            let identity = try Self.resolveIdentity(
                accountId: accountId,
                preferredId: draft.identityId,
                in: db
            )
            let threadCtx = try threading ?? Self.resolveThreadingContext(
                accountId: accountId,
                inReplyToEmailId: draft.inReplyToEmailId,
                in: db
            )
            let emailState = try String.fetchOne(
                db,
                sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, SyncDataType.email.rawValue]
            )
            return (draft, draftsId, identity, threadCtx, emailState)
        }

        // Apply persisted `fromEmail` override on the effective identity if present.
        let effectiveIdentity: IdentityRecord?
        if let base = identity {
            if let fromEmail = draft.fromEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !fromEmail.isEmpty {
                effectiveIdentity = IdentityRecord(
                    accountId: base.accountId,
                    id: base.id,
                    name: base.name,
                    email: fromEmail,
                    replyToJson: base.replyToJson,
                    bccJson: base.bccJson,
                    textSignature: base.textSignature,
                    htmlSignature: base.htmlSignature,
                    mayDelete: base.mayDelete
                )
            } else {
                effectiveIdentity = base
            }
        } else if let fromEmail = draft.fromEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !fromEmail.isEmpty {
            effectiveIdentity = IdentityRecord(accountId: accountId, id: "override", email: fromEmail)
        } else {
            effectiveIdentity = nil
        }

        let creationId = MutationOutbox.makeClientId(prefix: "draft")
        let messageId = Self.generateMessageID(senderEmail: effectiveIdentity?.email)
        let emailCreate = buildEmailCreate(
            from: draft,
            identity: effectiveIdentity,
            mailboxId: draftsMailboxId,
            includeBccHeader: true,
            includeDraftKeyword: true,
            messageId: messageId,
            threading: resolvedThreading
        )

        let destroyOld: [String]? = draft.serverEmailId.map { [$0] }
        let createObject = try Self.encodeEmailCreateWithMessageId(emailCreate, messageId: messageId)

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        var setArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([creationId: createObject]),
        ]
        if let destroyOld {
            setArgs["destroy"] = .array(destroyOld.map { .string($0) })
        }
        let callId = builder.addRaw(method: "Email/set", arguments: setArgs)

        do {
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
                throw JMAPError.invalidRequest("Email/set draft sync returned no created object")
            }

            // Re-check whether the draft was discarded or sent/retired while the request was in flight!
            let wasRetired = retiredDraftIds.contains(clientId)
            let now = configuration.now().timeIntervalSince1970
            let notDestroyedIds = Set((response.notDestroyed ?? [:]).keys)
            let replacedOldIds = (destroyOld ?? []).filter {
                !$0.isEmpty && $0 != created.id && !notDestroyedIds.contains($0)
            }
            let stillActive = try await database.writer.write { [projector] db -> Bool in
                if !replacedOldIds.isEmpty {
                    let deletedThreads = try EmailRecord.deleteEmails(
                        accountId: accountId,
                        ids: replacedOldIds,
                        in: db
                    )
                    if !deletedThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: deletedThreads, in: db)
                    }
                }

                guard !wasRetired else {
                    let retiredThreads = try EmailRecord.deleteEmails(
                        accountId: accountId,
                        ids: [created.id],
                        in: db
                    )
                    if !retiredThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: retiredThreads, in: db)
                    }
                    return false
                }
                let exists = try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, clientId]
                ) != nil
                guard exists else {
                    let orphanThreads = try EmailRecord.deleteEmails(
                        accountId: accountId,
                        ids: [created.id],
                        in: db
                    )
                    if !orphanThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: orphanThreads, in: db)
                    }
                    return false
                }

                try db.execute(
                    sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                    arguments: [created.id, now, accountId, clientId]
                )
                let mapping = IDMappingRecord(
                    accountId: accountId,
                    entityType: IDMappingEntityType.email.rawValue,
                    clientId: creationId,
                    serverId: created.id,
                    createdAt: now
                )
                try mapping.save(db)
                return true
            }

            if !stillActive {
                // Draft was discarded or sent mid-flight: destroy the just-created server draft
                // immediately on the server so it cannot be synced back via SSE, falling back to
                // the durable outbox unless `SetResponse<Email>.destroyed` confirms removal.
                var destroyBuilder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
                let destroyCallId = destroyBuilder.addRaw(
                    method: "Email/set",
                    arguments: [
                        "accountId": .string(accountId),
                        "destroy": .array([.string(created.id)]),
                    ]
                )
                var confirmedDestroyed = false
                do {
                    let destroyBatch = try await client.execute(destroyBuilder.build())
                    let destroyResp: SetResponse<Email> = try destroyBatch.decodeResponse(
                        SetResponse<Email>.self,
                        forCallId: destroyCallId,
                        expectedMethod: "Email/set"
                    )
                    confirmedDestroyed = (destroyResp.destroyed ?? []).contains(created.id)
                } catch {
                    confirmedDestroyed = false
                }
                if !confirmedDestroyed {
                    _ = try? await outbox.deletePermanently(emailIds: [created.id])
                }
                return nil
            }

            return created.id
        } catch let error as JMAPError where queueIfOffline && isTransientTransportError(error) {
            guard !retiredDraftIds.contains(clientId) else { return nil }
            let payload = DraftSyncPayload(
                localDraftId: clientId,
                creationId: creationId,
                previousServerEmailId: draft.serverEmailId,
                emailCreate: emailCreate,
                messageIdHeader: messageId
            )
            // Uncertain 5xx / serverFail / transport failure may have committed on server:
            // queue as `needsReconcile` with preRequestState so Message-ID check runs before recreating!
            _ = try await outbox.enqueueDraftSyncNeedsReconcile(
                payload: payload,
                preRequestState: preEmailState,
                errorDescription: String(describing: error)
            )
            return nil
        } catch where queueIfOffline && !(error is JMAPError) && !(error is SyncEngineError) {
            guard !retiredDraftIds.contains(clientId) else { return nil }
            let payload = DraftSyncPayload(
                localDraftId: clientId,
                creationId: creationId,
                previousServerEmailId: draft.serverEmailId,
                emailCreate: emailCreate,
                messageIdHeader: messageId
            )
            _ = try await outbox.enqueueDraftSyncNeedsReconcile(
                payload: payload,
                preRequestState: preEmailState,
                errorDescription: String(describing: error)
            )
            return nil
        }
    }

    /// Discards a draft locally and destroys its remote server draft (if any).
    public func discardDraft(clientId: String) async throws {
        retireDraft(clientId: clientId)

        // Wait for any in-flight sync for this draft to notice retirement and clean up,
        // or settle before deleting the local row.
        if let activeSync = inFlightSyncTasks[clientId] {
            _ = try? await activeSync.value
        }

        let existingServerId = try await database.writer.write { db -> String? in
            let serverId = try String.fetchOne(
                db,
                sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            )
            try db.execute(
                sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                arguments: [accountId, clientId]
            )
            // Also drop any queued draftSync mutations for this discarded draft.
            try db.execute(
                sql: """
                    DELETE FROM pending_mutations
                    WHERE accountId = ? AND mutationType = ? AND targetId = ? AND state = ?
                """,
                arguments: [
                    accountId,
                    MutationType.draftSync.rawValue,
                    clientId,
                    PendingMutationState.queued.rawValue,
                ]
            )
            return serverId
        }

        if let existingServerId, !existingServerId.isEmpty {
            _ = try await outbox.deletePermanently(emailIds: [existingServerId])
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
        owedSyncs.removeAll()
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

    private func isTransientTransportError(_ error: JMAPError) -> Bool {
        switch error {
        case .transportError, .rateLimited:
            return true
        case .httpStatus(let code, _):
            return code >= 500 || code == 408
        case .methodError(let err):
            return err.type == .serverUnavailable || err.type == .serverFail
        default:
            return false
        }
    }
}
