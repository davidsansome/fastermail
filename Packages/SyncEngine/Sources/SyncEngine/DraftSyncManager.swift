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
    private var autoSaveTasks: [String: Task<Void, Never>] = [:]
    private var remoteSyncTasks: [String: Task<Void, Never>] = [:]
    private var pendingDraftSnapshots: [String: LocalDraftRecord] = [:]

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

    /// Immediately saves or updates a `LocalDraftRecord` in `local_drafts`.
    @discardableResult
    public func saveLocalDraft(_ draft: LocalDraftRecord) async throws -> LocalDraftRecord {
        var initial = draft
        initial.accountId = accountId
        initial.updatedAt = configuration.now().timeIntervalSince1970
        let snapshot = initial

        return try await database.writer.write { db in
            var record = snapshot
            // Preserve serverEmailId if the caller passed a stale nil while DB already has one.
            if record.serverEmailId == nil,
               let existingServerId = try String.fetchOne(
                   db,
                   sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
                   arguments: [accountId, record.clientId]
               ) {
                record.serverEmailId = existingServerId
            }
            try record.save(db)
            return record
        }
    }

    /// Schedules a debounced local auto-save (`configuration.draftAutoSaveDebounce`, default 1.5s)
    /// and resets the lazy remote sync idle timer (`configuration.draftRemoteSyncIdleDelay`, default 10s).
    public func scheduleAutoSave(_ draft: LocalDraftRecord) {
        let clientId = draft.clientId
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
        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks.removeValue(forKey: clientId)
        if let pending = pendingDraftSnapshots.removeValue(forKey: clientId) {
            _ = try await saveLocalDraft(pending)
        }
    }

    private func commitDebouncedAutoSave(clientId: String) async {
        autoSaveTasks.removeValue(forKey: clientId)
        guard let snapshot = pendingDraftSnapshots.removeValue(forKey: clientId) else { return }
        _ = try? await saveLocalDraft(snapshot)
    }

    // MARK: - Remote Draft Sync (Bundled Create-New + Destroy-Old)

    /// Syncs a local draft to the JMAP server immediately (called on 10s idle, backgrounding, or compose close).
    /// Bundles creating the new draft Email AND destroying the previous `serverEmailId` in a single `Email/set`
    /// request, updating `local_drafts.serverEmailId` and `id_mappings`.
    /// Returns the newly assigned server email ID (or nil if queued offline).
    @discardableResult
    public func syncDraftNow(
        clientId: String,
        threading: ComposeThreadingContext? = nil,
        queueIfOffline: Bool = true
    ) async throws -> String? {
        try await flushLocalAutoSave(clientId: clientId)
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks.removeValue(forKey: clientId)

        let (draft, draftsMailboxId, identity, resolvedThreading) = try await database.reader.read {
            db -> (LocalDraftRecord, String, IdentityRecord?, ComposeThreadingContext) in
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
            return (draft, draftsId, identity, threadCtx)
        }

        let creationId = MutationOutbox.makeClientId(prefix: "draft")
        let messageId = Self.generateMessageID(senderEmail: identity?.email)
        let emailCreate = buildEmailCreate(
            from: draft,
            identity: identity,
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

            let now = configuration.now().timeIntervalSince1970
            try await database.writer.write { db in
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
            }
            return created.id
        } catch let error as JMAPError where queueIfOffline && isTransientTransportError(error) {
            let payload = DraftSyncPayload(
                localDraftId: clientId,
                creationId: creationId,
                previousServerEmailId: draft.serverEmailId,
                emailCreate: emailCreate,
                messageIdHeader: messageId
            )
            _ = try await outbox.enqueueDraftSync(payload: payload)
            return nil
        }
    }

    /// Discards a draft locally and destroys its remote server draft (if any).
    public func discardDraft(clientId: String) async throws {
        autoSaveTasks[clientId]?.cancel()
        autoSaveTasks.removeValue(forKey: clientId)
        remoteSyncTasks[clientId]?.cancel()
        remoteSyncTasks.removeValue(forKey: clientId)
        pendingDraftSnapshots.removeValue(forKey: clientId)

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

        let compiled = markdownCompiler.compile(draft.bodyMarkdown)
        let htmlContent = draft.bodyHtml ?? compiled.html

        var bodyValues: [String: EmailBodyValue] = [
            "text": EmailBodyValue(value: compiled.plainText),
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

        // Gather prior message IDs in the same thread in chronological order to build `References`.
        let threadMsgIds = try String.fetchAll(
            db,
            sql: """
                SELECT messageIdHeader FROM emails
                WHERE accountId = ? AND threadId = ? AND messageIdHeader IS NOT NULL
                ORDER BY receivedAt ASC, rowid ASC
            """,
            arguments: [accountId, parent.threadId]
        )
        var refs: [String] = []
        var seen = Set<String>()
        for raw in threadMsgIds {
            let norm = SyncRecordMapper.normalizeMessageID(raw)
            if !norm.isEmpty && seen.insert(norm).inserted {
                refs.append(norm)
            }
        }
        let normalizedParent = SyncRecordMapper.normalizeMessageID(parentMsgId)
        if !seen.contains(normalizedParent) {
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
