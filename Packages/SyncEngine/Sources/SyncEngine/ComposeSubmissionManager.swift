import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Send strategy selected by the user in the Compose sheet.
public enum ComposeSendMode: Sendable, Equatable {
    /// Send immediately without `FUTURERELEASE` hold.
    case immediate
    /// Send with Undo Send hold (`HOLDFOR` seconds; UI undo window = `holdForSeconds - undoWindowBufferSeconds`).
    case undoSend(holdForSeconds: Int? = nil)
    /// Scheduled send at a specific UTC date (`HOLDUNTIL`, clamped to session `maxDelayedSend`).
    case scheduled(sendAt: Date)
}

/// Outcome returned when sending a composed message.
public struct SendSubmissionResult: Sendable, Equatable {
    public enum DeliveryState: Sendable, Equatable {
        /// Submitted immediately or with server-side `HOLDFOR` / `HOLDUNTIL`.
        case submittedOnline(submissionId: String, emailId: String)
        /// Held locally in `MutationOutbox` while offline; cancelable locally during `undoWindowExpiresAt`.
        case queuedOffline(mutationId: String)
    }

    public let state: DeliveryState
    public let messageIdHeader: String
    /// Client-facing Undo countdown deadline (`HOLDFOR - 2s` for Undo Send; `scheduledSendAt` for Scheduled Send).
    public let undoWindowExpiresAt: Date?
    /// Effective scheduled send timestamp (after clamping to `maxDelayedSend`), if scheduled.
    public let effectiveScheduledSendAt: Date?

    public init(
        state: DeliveryState,
        messageIdHeader: String,
        undoWindowExpiresAt: Date? = nil,
        effectiveScheduledSendAt: Date? = nil
    ) {
        self.state = state
        self.messageIdHeader = messageIdHeader
        self.undoWindowExpiresAt = undoWindowExpiresAt
        self.effectiveScheduledSendAt = effectiveScheduledSendAt
    }
}

/// Result of attempting to cancel a pending Undo Send or Scheduled Send submission.
public enum CancelSubmissionResult: Sendable, Equatable {
    /// Two-step cancel succeeded: submission canceled & destroyed and email patched back to Drafts with `$draft: true`.
    case canceled(restoredEmailId: String)
    /// Offline queued submission was canceled locally before ever hitting the network.
    case canceledOffline
    /// Server returned `cannotUnsend`; message was already released and left untouched.
    case alreadySent
}

/// Coordinates Undo Send (`HOLDFOR`), Scheduled Send (`HOLDUNTIL`), full RFC 8621 `Envelope`
/// construction (`mailFrom` + deduplicated `rcptTo` with `Bcc` header stripping), two-step
/// `cannotUnsend`-safe cancellation, and offline send holding.
public actor ComposeSubmissionManager {
    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let outbox: MutationOutbox
    public let draftSync: DraftSyncManager
    public let configuration: SyncEngineConfiguration

    private let projector = ThreadSummaryProjector()

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        outbox: MutationOutbox,
        draftSync: DraftSyncManager,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.outbox = outbox
        self.draftSync = draftSync
        self.configuration = configuration
    }

    // MARK: - Send (Immediate, Undo Send, Scheduled Send, Offline Policy)

    /// Sends a draft using immediate send, Undo Send (`HOLDFOR`), or Scheduled Send (`HOLDUNTIL`).
    ///
    /// - Always constructs a full RFC 8621 `Envelope` containing BOTH `mailFrom` (with `HOLDFOR`/`HOLDUNTIL`)
    ///   and deduplicated `rcptTo` (`To + Cc + Bcc`).
    /// - Strips `Bcc` from the transmitted/stored `EmailCreate` headers.
    /// - Clamps scheduled send timestamps to the session's `maxDelayedSend`.
    /// - Sets `In-Reply-To` and `References` on replies and reuses existing attachment `blobId`s on forwards.
    /// - When `isOffline == true` (or when a transport error occurs), holds the submission locally in `MutationOutbox`
    ///   so it can be canceled locally during the undo window or flushed with remaining `HOLDFOR` once online.
    public func send(
        draft: LocalDraftRecord,
        mode: ComposeSendMode,
        fromEmailOverride: String? = nil,
        threading: ComposeThreadingContext? = nil,
        isOffline: Bool = false
    ) async throws -> SendSubmissionResult {
        let now = configuration.now()

        // Ensure latest draft content is saved before sending.
        let savedDraft = try await draftSync.saveLocalDraft(draft)

        let recipients = Self.deduplicatedRecipients(
            to: StorageJSON.parseAddresses(from: savedDraft.toJson),
            cc: StorageJSON.parseAddresses(from: savedDraft.ccJson),
            bcc: StorageJSON.parseAddresses(from: savedDraft.bccJson)
        )
        guard !recipients.isEmpty else {
            throw SyncEngineError.missingRecipients
        }

        let (identity, draftsMbId, sentMbId, scheduledMbId, resolvedThreading) = try await database.reader.read {
            db -> (IdentityRecord, String, String, String?, ComposeThreadingContext) in
            guard let identity = try DraftSyncManager.resolveIdentity(
                accountId: accountId,
                preferredId: savedDraft.identityId,
                in: db
            ) else {
                throw SyncEngineError.identityNotFound(savedDraft.identityId)
            }
            guard let draftsId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.drafts,
                in: db
            ) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.drafts)
            }
            guard let sentId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.sent,
                in: db
            ) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.sent)
            }
            let scheduledId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.scheduled,
                in: db
            )
            let threadCtx = try threading ?? DraftSyncManager.resolveThreadingContext(
                accountId: accountId,
                inReplyToEmailId: savedDraft.inReplyToEmailId,
                in: db
            )
            return (identity, draftsId, sentId, scheduledId, threadCtx)
        }

        // Support Fastmail wildcard `*@domain` identities via optional `fromEmailOverride`.
        let effectiveSenderEmail: String
        if let override = fromEmailOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            effectiveSenderEmail = override
        } else {
            effectiveSenderEmail = identity.email
        }

        let effectiveIdentity = IdentityRecord(
            accountId: identity.accountId,
            id: identity.id,
            name: identity.name,
            email: effectiveSenderEmail,
            replyToJson: identity.replyToJson,
            bccJson: identity.bccJson,
            textSignature: identity.textSignature,
            htmlSignature: identity.htmlSignature,
            mayDelete: identity.mayDelete
        )

        let emailCreationId = MutationOutbox.makeClientId(prefix: "send")
        let messageId = DraftSyncManager.generateMessageID(senderEmail: effectiveSenderEmail)

        // Strip Bcc from message headers (`includeBccHeader: false`); Bcc recipients are delivered via `envelope.rcptTo`.
        let emailCreate = await draftSync.buildEmailCreate(
            from: savedDraft,
            identity: effectiveIdentity,
            mailboxId: draftsMbId,
            includeBccHeader: false,
            includeDraftKeyword: true,
            messageId: messageId,
            threading: resolvedThreading
        )

        // Compute session-clamped delayed send timing and envelope.
        let cachedSession = await client.currentSession()
        let maxDelayedSend: Int
        if isOffline {
            maxDelayedSend = cachedSession?.maxDelayedSend(for: accountId) ?? 0
        } else {
            let session = try? await client.discoverSession()
            maxDelayedSend = session?.maxDelayedSend(for: accountId) ?? 0
        }

        let submitMode: SubmitSendMode
        let envelope: Envelope
        let undoWindowExpiresAt: Date?
        let effectiveScheduledSendAt: Date?
        let isScheduled: Bool

        switch mode {
        case .immediate:
            submitMode = .immediate
            envelope = try Envelope.validated(
                mailFrom: EnvelopeAddress(email: effectiveSenderEmail),
                rcptTo: recipients.map { .rcptTo($0) }
            )
            undoWindowExpiresAt = nil
            effectiveScheduledSendAt = nil
            isScheduled = false

        case .undoSend(let requestedHoldFor):
            let desiredHoldFor = max(1, requestedHoldFor ?? configuration.defaultUndoSendDelaySeconds)
            let clampedHoldFor = maxDelayedSend > 0 ? min(desiredHoldFor, maxDelayedSend) : desiredHoldFor
            let uiWindowSeconds = max(0, clampedHoldFor - configuration.undoWindowBufferSeconds)
            let deadline = now.addingTimeInterval(TimeInterval(uiWindowSeconds))

            submitMode = .undoSend(
                undoDeadline: deadline,
                holdForBufferSeconds: configuration.undoWindowBufferSeconds
            )
            envelope = try Envelope.holdFor(
                seconds: clampedHoldFor,
                mailFrom: effectiveSenderEmail,
                rcptTo: recipients
            )
            undoWindowExpiresAt = deadline
            effectiveScheduledSendAt = nil
            isScheduled = false

        case .scheduled(let requestedDate):
            let effectiveDate: Date
            if maxDelayedSend > 0 {
                let maxAllowed = now.addingTimeInterval(TimeInterval(maxDelayedSend))
                effectiveDate = min(requestedDate, maxAllowed)
            } else if !isOffline {
                // Online and server reports maxDelayedSend == 0 -> delayed send unsupported.
                throw SyncEngineError.delayedSendNotSupported
            } else {
                effectiveDate = requestedDate
            }

            submitMode = .scheduled(sendAt: effectiveDate)
            envelope = try Envelope.holdUntil(
                date: effectiveDate,
                mailFrom: effectiveSenderEmail,
                rcptTo: recipients
            )
            undoWindowExpiresAt = effectiveDate
            effectiveScheduledSendAt = effectiveDate
            isScheduled = true
        }

        let outboxPayload = SubmitEmailPayload(
            localDraftId: savedDraft.clientId,
            emailCreationId: emailCreationId,
            existingServerEmailId: nil,
            previousDraftServerEmailId: savedDraft.serverEmailId,
            emailCreate: emailCreate,
            identityId: identity.id,
            identityEmail: effectiveSenderEmail,
            rcptTo: recipients,
            messageIdHeader: messageId,
            sendMode: submitMode,
            draftsMailboxId: draftsMbId,
            sentMailboxId: sentMbId,
            scheduledMailboxId: scheduledMbId
        )

        if isOffline {
            let queued = try await outbox.enqueueSubmitEmail(payload: outboxPayload)
            return SendSubmissionResult(
                state: .queuedOffline(mutationId: queued.id),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        }

        // Online path: execute single batched JMAP request (`Email/set` create [+ destroy old draft] + `EmailSubmission/set`).
        let subCreationId = "sub-\(UUID().uuidString.prefix(8).lowercased())"
        let onSuccessPatch: PatchObject
        if isScheduled {
            var patch = PatchObject()
            if let scheduledMbId {
                patch.setMailbox(draftsMbId, included: false)
                patch.setMailbox(scheduledMbId, included: true)
            }
            onSuccessPatch = patch
        } else {
            var patch = PatchObject()
            patch.setMailbox(draftsMbId, included: false)
            patch.setMailbox(sentMbId, included: true)
            patch.setKeyword(EmailKeyword.draft, present: false)
            onSuccessPatch = patch
        }

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        let emailCreateJSON = try DraftSyncManager.encodeEmailCreateWithMessageId(emailCreate, messageId: messageId)
        var emailSetArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([emailCreationId: emailCreateJSON]),
        ]
        if let oldDraftId = savedDraft.serverEmailId {
            emailSetArgs["destroy"] = .array([.string(oldDraftId)])
        }
        let emailCallId = builder.addRaw(method: "Email/set", arguments: emailSetArgs)

        let submissionCreate = EmailSubmissionCreate(
            identityId: identity.id,
            emailId: JMAPCreationId.reference(emailCreationId),
            envelope: envelope
        )
        let subSetReq = EmailSubmissionSetRequest(
            accountId: accountId,
            create: [subCreationId: submissionCreate],
            onSuccessUpdateEmail: onSuccessPatch.isEmpty
                ? nil
                : [JMAPCreationId.reference(subCreationId): onSuccessPatch]
        )
        let subCallId = try builder.add(method: "EmailSubmission/set", arguments: subSetReq)

        // Capture preRequestState before sending so if the connection drops mid-response we can reconcile cleanly!
        let preStateSnapshot = try await capturePreSubmitStateSnapshot()

        do {
            let batchResp = try await client.execute(builder.build())

            let emailResp: SetResponse<Email> = try batchResp.decodeResponse(
                SetResponse<Email>.self,
                forCallId: emailCallId,
                expectedMethod: "Email/set"
            )
            if let notCreated = emailResp.notCreated, !notCreated.isEmpty {
                throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
            }
            guard let createdEmail = emailResp.created?[emailCreationId] else {
                throw JMAPError.invalidRequest("Email/set did not return created email")
            }

            let subResp: SetResponse<EmailSubmission> = try batchResp.decodeResponse(
                SetResponse<EmailSubmission>.self,
                forCallId: subCallId,
                expectedMethod: "EmailSubmission/set"
            )
            try subResp.throwIfAnyErrors()
            guard let createdSub = subResp.created?[subCreationId] else {
                throw JMAPError.invalidRequest("EmailSubmission/set did not return created submission")
            }

            let resolvedSub = EmailSubmission(
                id: createdSub.id,
                identityId: createdSub.identityId ?? identity.id,
                emailId: createdSub.emailId ?? createdEmail.id,
                threadId: createdSub.threadId ?? createdEmail.threadId,
                envelope: createdSub.envelope ?? envelope,
                sendAt: createdSub.sendAt ?? effectiveScheduledSendAt ?? now,
                undoStatus: createdSub.undoStatus ?? ((isScheduled || undoWindowExpiresAt != nil) ? .pending : .final),
                deliveryStatus: createdSub.deliveryStatus,
                dsnBlobIds: createdSub.dsnBlobIds,
                mdnBlobIds: createdSub.mdnBlobIds
            )

            // Persist EmailSubmission, optimistic local Email copy, and clean up LocalDraftRecord atomically.
            try await database.writer.write { db in
                let subRecord = SyncRecordMapper.submissionRecord(from: resolvedSub, accountId: accountId, now: now)
                try subRecord.save(db)

                let finalMailboxId: String
                let finalKeywords: [String: Bool]
                if isScheduled {
                    finalMailboxId = scheduledMbId ?? draftsMbId
                    finalKeywords = [EmailKeyword.seen: true, EmailKeyword.draft: true]
                } else {
                    finalMailboxId = sentMbId
                    finalKeywords = [EmailKeyword.seen: true]
                }

                let localEmail = EmailRecord(
                    accountId: accountId,
                    id: createdEmail.id,
                    threadId: createdEmail.threadId ?? createdEmail.id,
                    blobId: createdEmail.blobId,
                    messageIdHeader: SyncRecordMapper.normalizeMessageID(messageId),
                    receivedAt: (createdEmail.receivedAt ?? now).timeIntervalSince1970,
                    sentAt: now.timeIntervalSince1970,
                    subject: savedDraft.subject,
                    fromJson: StorageJSON.encode([EmailAddressValue(name: effectiveIdentity.name.isEmpty ? nil : effectiveIdentity.name, email: effectiveSenderEmail)]),
                    toJson: savedDraft.toJson,
                    ccJson: savedDraft.ccJson,
                    bccJson: "[]",
                    preview: String(savedDraft.bodyMarkdown.prefix(200)),
                    size: createdEmail.size ?? 0,
                    hasAttachment: !(StorageJSON.decode([EmailAttachmentValue].self, from: savedDraft.attachmentsJson) ?? []).isEmpty,
                    keywordsJson: StorageJSON.encode(finalKeywords),
                    mailboxIdsJson: StorageJSON.encode([finalMailboxId: true]),
                    bodyFetched: true,
                    needsFtsIndex: true,
                    plainTextExtracted: savedDraft.bodyMarkdown,
                    textBody: savedDraft.bodyMarkdown,
                    htmlBody: savedDraft.bodyHtml,
                    attachmentsJson: savedDraft.attachmentsJson
                )
                try localEmail.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true)

                if let oldDraftId = savedDraft.serverEmailId, oldDraftId != createdEmail.id {
                    _ = try EmailRecord.deleteEmails(accountId: accountId, ids: [oldDraftId], in: db)
                }
                try db.execute(
                    sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, savedDraft.clientId]
                )
                try projector.recompute(accountId: accountId, threadIds: [localEmail.threadId], in: db)
            }

            return SendSubmissionResult(
                state: .submittedOnline(submissionId: resolvedSub.id, emailId: createdEmail.id),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        } catch let error as JMAPError where isUncertainTransportError(error) {
            // Connection dropped or 5xx: DO NOT blindly re-send! Record in `pending_mutations` as `needsReconcile`
            // with preRequestState + messageIdHeader so outbox reconciliation checks whether the server committed!
            let mutationId = try await recordUncertainSubmissionForReconcile(
                payload: outboxPayload,
                preRequestState: preStateSnapshot,
                errorDescription: String(describing: error)
            )
            return SendSubmissionResult(
                state: .queuedOffline(mutationId: mutationId),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        }
    }

    // MARK: - Two-Step Cancel (Undo Send & Scheduled Send)

    /// Cancels a pending server-side Undo Send or Scheduled Send submission using the strict two-step protocol:
    /// 1. Sends `EmailSubmission/set update { [submissionId]: { undoStatus: "canceled" } }` **ALONE** first.
    ///    On `cannotUnsend`, immediately returns `.alreadySent` WITHOUT touching the email.
    /// 2. Only if Step 1 succeeds: destroys the submission and patches the email back to `drafts` with `$draft: true`.
    public func cancelSubmission(submissionId: String) async throws -> CancelSubmissionResult {
        // Step 1: Send `EmailSubmission/set update { undoStatus: "canceled" }` ALONE first!
        let step1Response: SetResponse<EmailSubmission>
        do {
            step1Response = try await client.cancelEmailSubmission(id: submissionId, accountId: accountId)
        } catch let error as JMAPError {
            if isCannotUnsendError(error) {
                return .alreadySent
            }
            throw error
        }

        if let setError = step1Response.notUpdated?[submissionId] {
            if setError.type == .cannotUnsend {
                return .alreadySent
            }
            throw JMAPError.setErrors(notCreated: [:], notUpdated: [submissionId: setError], notDestroyed: [:])
        }

        // Resolve the emailId and mailboxes needed to restore the email back to Drafts.
        let (emailId, draftsMbId, sentMbId, scheduledMbId) = try await resolveSubmissionCancelContext(submissionId: submissionId)

        // Step 2: ONLY after Step 1 succeeded, destroy the submission AND patch the email back to Drafts + `$draft: true`.
        var restorePatch = PatchObject()
        if let sentMbId {
            restorePatch.setMailbox(sentMbId, included: false)
        }
        if let scheduledMbId {
            restorePatch.setMailbox(scheduledMbId, included: false)
        }
        restorePatch.setMailbox(draftsMbId, included: true)
        restorePatch.setKeyword(EmailKeyword.draft, present: true)

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        let destroySubReq = EmailSubmissionSetRequest(
            accountId: accountId,
            destroy: [submissionId]
        )
        let destroySubCallId = try builder.add(method: "EmailSubmission/set", arguments: destroySubReq)

        let patchEmailReq = SetRequest<EmailCreate>(
            accountId: accountId,
            update: [emailId: restorePatch]
        )
        let patchEmailCallId = try builder.add(method: "Email/set", arguments: patchEmailReq)

        let step2Resp = try await client.execute(builder.build())
        _ = try? step2Resp.decodeResponse(
            SetResponse<EmailSubmission>.self,
            forCallId: destroySubCallId,
            expectedMethod: "EmailSubmission/set"
        )
        let patchEmailResp: SetResponse<Email> = try step2Resp.decodeResponse(
            SetResponse<Email>.self,
            forCallId: patchEmailCallId,
            expectedMethod: "Email/set"
        )
        try patchEmailResp.throwIfAnyErrors()

        // Update local SQLite atomically: remove submission and apply draft patch to local email.
        let immutableRestorePatch = restorePatch
        try await database.writer.write { db in
            try db.execute(
                sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?",
                arguments: [accountId, submissionId]
            )
            if let threadId = try MutationOutbox.applyPatchLocally(
                accountId: accountId,
                emailId: emailId,
                patch: immutableRestorePatch,
                in: db
            ) {
                try projector.recompute(accountId: accountId, threadIds: [threadId], in: db)
            }
        }

        return .canceled(restoredEmailId: emailId)
    }

    /// Cancels a locally queued offline submission before it is flushed to the network.
    public func cancelOfflineSubmission(mutationId: String) async throws -> CancelSubmissionResult {
        let canceled = try await outbox.cancelQueuedSubmission(mutationId: mutationId)
        return canceled ? .canceledOffline : .alreadySent
    }

    // MARK: - Helpers

    /// Deduplicates `To + Cc + Bcc` email addresses case-insensitively while preserving first-seen order.
    public static func deduplicatedRecipients(
        to: [EmailAddressValue],
        cc: [EmailAddressValue],
        bcc: [EmailAddressValue]
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for address in to + cc + bcc {
            let trimmed = address.email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if seen.insert(lower).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private func resolveSubmissionCancelContext(
        submissionId: String
    ) async throws -> (emailId: String, draftsId: String, sentId: String?, scheduledId: String?) {
        let localResult = try await database.reader.read {
            db -> (String?, String, String?, String?) in
            let subEmailId = try String.fetchOne(
                db,
                sql: "SELECT emailId FROM email_submissions WHERE accountId = ? AND id = ?",
                arguments: [accountId, submissionId]
            )
            guard let draftsId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.drafts,
                in: db
            ) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.drafts)
            }
            let sentId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.sent,
                in: db
            )
            let scheduledId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.scheduled,
                in: db
            )
            return (subEmailId, draftsId, sentId, scheduledId)
        }

        if let emailId = localResult.0, !emailId.isEmpty {
            return (emailId, localResult.1, localResult.2, localResult.3)
        }

        // Fallback: fetch submission from server to obtain its emailId.
        let getSub = try await client.getEmailSubmissions(accountId: accountId, ids: [submissionId])
        guard let emailId = getSub.list.first?.emailId, !emailId.isEmpty else {
            throw SyncEngineError.submissionNotFound(submissionId)
        }
        return (emailId, localResult.1, localResult.2, localResult.3)
    }

    private func capturePreSubmitStateSnapshot() async throws -> String? {
        try await database.reader.read { db in
            let rows = try SyncStateRecord.fetchAll(
                db,
                sql: "SELECT * FROM sync_states WHERE accountId = ? AND dataType IN (?, ?)",
                arguments: [accountId, SyncDataType.email.rawValue, SyncDataType.emailSubmission.rawValue]
            )
            var dict: [String: String] = [:]
            for row in rows {
                if let token = row.stateToken, !token.isEmpty {
                    dict[row.dataType] = token
                }
            }
            return PreRequestStateSnapshot(dict).encodeToString()
        }
    }

    private func recordUncertainSubmissionForReconcile(
        payload: SubmitEmailPayload,
        preRequestState: String?,
        errorDescription: String
    ) async throws -> String {
        let now = configuration.now().timeIntervalSince1970
        let record = PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.submitEmail.rawValue,
            targetId: payload.localDraftId ?? payload.emailCreationId,
            payloadJson: StorageJSON.encode(payload),
            messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
            preRequestState: preRequestState,
            state: .needsReconcile,
            lastError: errorDescription,
            createdAt: now,
            updatedAt: now
        )
        try await database.writer.write { db in
            try record.insert(db)
        }
        return record.id
    }

    private func isCannotUnsendError(_ error: JMAPError) -> Bool {
        switch error {
        case .methodError(let methodError):
            return methodError.type == .cannotUnsend
        case .setErrors(_, let notUpdated, _):
            return notUpdated.values.contains { $0.type == .cannotUnsend }
        default:
            return false
        }
    }

    private func isUncertainTransportError(_ error: JMAPError) -> Bool {
        switch error {
        case .transportError:
            return true
        case .httpStatus(let code, _):
            return code >= 500 || code == 408
        case .methodError(let err):
            return err.type == .serverUnavailable || err.type == .serverFail || err.type == .serverPartialFail
        default:
            return false
        }
    }
}
