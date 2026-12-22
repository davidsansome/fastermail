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
    /// The send may already have reached the server. The cancel is recorded, and `unreportedFailures`
    /// later says whether it was canceled or had already been sent.
    case cancelPending
    /// Server returned `cannotUnsend`; message was already released and left untouched.
    case alreadySent
    /// Server no longer has the submission, so there is nothing to cancel. It was most likely sent, but may have
    /// been canceled elsewhere. The stale local row is removed and the email left untouched.
    case noLongerScheduled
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
    private var inFlightSendClientIds: Set<String> = []
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []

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

    /// Returns once no `send` is running.
    func waitForSends() async {
        guard !inFlightSendClientIds.isEmpty else { return }
        await withCheckedContinuation { sendWaiters.append($0) }
    }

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
        guard inFlightSendClientIds.insert(draft.clientId).inserted else {
            throw SyncEngineError.invalidOperation("Send is already in flight for draft '\(draft.clientId)'.")
        }
        defer {
            inFlightSendClientIds.remove(draft.clientId)
            if inFlightSendClientIds.isEmpty {
                let waiters = sendWaiters
                sendWaiters = []
                waiters.forEach { $0.resume() }
            }
        }

        // Reject duplicate sends if an active submitEmail already exists in pending_mutations for this draft.
        let hasActivePendingSubmit = try await database.reader.read { db -> Bool in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM pending_mutations
                    WHERE accountId = ?
                      AND mutationType = ?
                      AND targetId = ?
                      AND state IN (?, ?, ?)
                    LIMIT 1
                """,
                arguments: [
                    accountId,
                    MutationType.submitEmail.rawValue,
                    draft.clientId,
                    PendingMutationState.queued.rawValue,
                    PendingMutationState.inFlight.rawValue,
                    PendingMutationState.needsReconcile.rawValue,
                ]
            ) != nil
        }
        if hasActivePendingSubmit {
            throw SyncEngineError.invalidOperation("A submission is already pending for draft '\(draft.clientId)'.")
        }

        let now = configuration.now()

        // Retire the draft FIRST and await any in-flight lazy remote sync BEFORE reading/saving
        // `local_drafts`, so no debounced auto-save or 10s remote sync can start in the window
        // between saving and submitting.
        await draftSync.retireDraftAndAwaitInFlightSync(clientId: draft.clientId)

        var shouldUnretireOnEarlyError = true
        let savedDraft: LocalDraftRecord
        let recipients: [String]
        let identity: IdentityRecord
        let draftsMbId: String
        let sentMbId: String
        let scheduledMbId: String?
        let resolvedThreading: ComposeThreadingContext
        let effectiveSenderEmail: String
        let effectiveIdentity: IdentityRecord
        let emailCreationId: String
        let messageId: String
        let emailCreate: EmailCreate
        let submitMode: SubmitSendMode
        let envelope: Envelope
        let undoWindowExpiresAt: Date?
        let effectiveScheduledSendAt: Date?
        let isScheduled: Bool
        var holdLocallyUntil: Date? = nil

        do {
            // Atomically merge the authoritative DB `local_drafts.serverEmailId` and persist
            // the latest draft snapshot (for offline/undo recovery) while retired.
            savedDraft = try await persistDraftForSubmission(draft, now: now)

            recipients = Self.deduplicatedRecipients(
                to: StorageJSON.parseAddresses(from: savedDraft.toJson),
                cc: StorageJSON.parseAddresses(from: savedDraft.ccJson),
                bcc: StorageJSON.parseAddresses(from: savedDraft.bccJson)
            )
            guard !recipients.isEmpty else {
                throw SyncEngineError.missingRecipients
            }

            (identity, draftsMbId, sentMbId, scheduledMbId, resolvedThreading) = try await database.reader.read {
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

            // Strictly validate optional `fromEmailOverride` (or persisted `savedDraft.fromEmail`) against
            // wildcard `*@domain` identities so spoofed senders or literal `*` local parts are rejected.
            let candidateOverride = fromEmailOverride ?? savedDraft.fromEmail
            if let rawOverride = candidateOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !rawOverride.isEmpty {
                effectiveSenderEmail = try Self.validateFromEmailOverride(rawOverride, against: identity.email)
            } else {
                if identity.email.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("*@") {
                    throw SyncEngineError.invalidOperation("Wildcard identity '\(identity.email)' requires a concrete sender address.")
                }
                effectiveSenderEmail = identity.email
            }

            effectiveIdentity = IdentityRecord(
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

            emailCreationId = MutationOutbox.makeClientId(prefix: "send")
            messageId = DraftSyncManager.generateMessageID(senderEmail: effectiveSenderEmail)

            // Strip Bcc from message headers (`includeBccHeader: false`); Bcc recipients are delivered via `envelope.rcptTo`.
            emailCreate = await draftSync.buildEmailCreate(
                from: savedDraft,
                identity: effectiveIdentity,
                mailboxId: draftsMbId,
                includeBccHeader: false,
                includeDraftKeyword: true,
                messageId: messageId,
                threading: resolvedThreading
            )

            // Compute session-clamped delayed send timing and envelope.
            // Propagate `discoverSession()` failures when online (falling back to cached session if already discovered).
            let cachedSession = await client.currentSession()
            let maxDelayedSend: Int
            if isOffline {
                maxDelayedSend = cachedSession?.maxDelayedSend(for: accountId) ?? 0
            } else if let cachedSession {
                maxDelayedSend = cachedSession.maxDelayedSend(for: accountId)
            } else {
                let session = try await client.discoverSession()
                maxDelayedSend = session.maxDelayedSend(for: accountId)
            }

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
                if !isOffline && maxDelayedSend == 0 {
                    // Server does not support FUTURERELEASE: hold locally in the outbox during the undo window
                    // so the user can still cancel locally, then send immediately when the window ends.
                    let uiWindowSeconds = max(1, desiredHoldFor - configuration.undoWindowBufferSeconds)
                    let deadline = now.addingTimeInterval(TimeInterval(uiWindowSeconds))
                    submitMode = .undoSend(
                        undoDeadline: deadline,
                        holdForBufferSeconds: 0
                    )
                    envelope = try Envelope.validated(
                        mailFrom: EnvelopeAddress(email: effectiveSenderEmail),
                        rcptTo: recipients.map { .rcptTo($0) }
                    )
                    undoWindowExpiresAt = deadline
                    effectiveScheduledSendAt = nil
                    isScheduled = false
                    holdLocallyUntil = deadline
                } else {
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
                }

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

            shouldUnretireOnEarlyError = false
        } catch {
            if shouldUnretireOnEarlyError {
                await draftSync.unretireDraft(clientId: draft.clientId)
            }
            throw error
        }

        let effectivePreviousDraftServerEmailId = savedDraft.serverEmailId

        var outboxPayload = SubmitEmailPayload(
            localDraftId: savedDraft.clientId,
            emailCreationId: emailCreationId,
            existingServerEmailId: nil,
            previousDraftServerEmailId: effectivePreviousDraftServerEmailId,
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

        if isOffline || holdLocallyUntil != nil {
            let queued = try await outbox.enqueueSubmitEmail(
                payload: outboxPayload,
                nextAttemptAt: holdLocallyUntil
            )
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
        if let oldDraftId = effectivePreviousDraftServerEmailId {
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
        let builtRequest = builder.build()

        // Crash-safe ZERO double-send guard: atomically capture preRequestState AND insert an
        // `inFlight` submitEmail row BEFORE calling `client.execute`!
        let attemptId = MutationOutbox.registerLiveAttemptId()
        defer { MutationOutbox.unregisterLiveAttemptId(attemptId) }

        let inFlightMutationId = try await insertInFlightSubmitRow(
            payload: outboxPayload,
            attemptId: attemptId,
            now: now
        )

        let stateBeforeSend = try await database.reader.read { db in
            try FetchGuard.stateToken(accountId: accountId, in: db)
        }

        // From this point on, `client.execute` may have committed on the server.
        // Only definite pre-send server rejections (`Email/set notCreated` or `EmailSubmission/set notCreated`)
        // may throw; EVERY other error (URLError, CancellationError, decode, 5xx, DB write error) MUST transition
        // the row to `needsReconcile` without rethrowing!
        var createdEmailFromServer: Email? = nil
        do {
            let batchResp = try await client.execute(builtRequest)

            let emailResp: SetResponse<Email> = try batchResp.decodeResponse(
                SetResponse<Email>.self,
                forCallId: emailCallId,
                expectedMethod: "Email/set"
            )
            if let notCreated = emailResp.notCreated, !notCreated.isEmpty {
                let err = JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
                await markInFlightSubmitFailedShielded(mutationId: inFlightMutationId, error: String(describing: err))
                await draftSync.unretireDraft(clientId: savedDraft.clientId)
                throw err
            }
            guard let createdEmail = emailResp.created?[emailCreationId] else {
                throw JMAPError.invalidRequest("Email/set did not return created email")
            }
            createdEmailFromServer = createdEmail

            let subResp: SetResponse<EmailSubmission> = try batchResp.decodeResponse(
                SetResponse<EmailSubmission>.self,
                forCallId: subCallId,
                expectedMethod: "EmailSubmission/set"
            )
            if let notCreated = subResp.notCreated, !notCreated.isEmpty {
                // Email/set created `createdEmail.id` (and may have destroyed old draft), but EmailSubmission/set
                // definitely rejected creating the submission! Point `local_drafts.serverEmailId` at `createdEmail.id`
                // so it is never orphaned, mark failed, un-retire draft, and throw.
                let err = JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
                await updateDraftServerEmailIdAndMarkFailedShielded(
                    draftClientId: savedDraft.clientId,
                    newServerEmailId: createdEmail.id,
                    mutationId: inFlightMutationId,
                    error: String(describing: err)
                )
                await draftSync.unretireDraft(clientId: savedDraft.clientId)
                throw err
            }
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

            outboxPayload.serverSubmissionId = resolvedSub.id
            let ackedPayload = outboxPayload
            let ackedNewState = subResp.newState
            let emailNewState = emailResp.newState

            // Persist EmailSubmission, optimistic local Email copy, clean up LocalDraftRecord, AND mark
            // the `pending_mutations` row `.acked` atomically, shielded from task cancellation.
            do {
                try await MutationOutbox.runUninterruptible { [database, accountId, projector] in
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

                        let resolvedPlainText = emailCreate.bodyValues?["text"]?.value ?? savedDraft.bodyMarkdown
                        let resolvedHtmlBody = emailCreate.bodyValues?["html"]?.value ?? savedDraft.bodyHtml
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
                            preview: String(resolvedPlainText.prefix(200)),
                            size: createdEmail.size ?? 0,
                            hasAttachment: !(StorageJSON.decode([EmailAttachmentValue].self, from: savedDraft.attachmentsJson) ?? []).isEmpty,
                            keywordsJson: StorageJSON.encode(finalKeywords),
                            mailboxIdsJson: StorageJSON.encode([finalMailboxId: true]),
                            bodyFetched: true,
                            needsFtsIndex: true,
                            plainTextExtracted: resolvedPlainText,
                            textBody: resolvedPlainText,
                            htmlBody: resolvedHtmlBody,
                            attachmentsJson: savedDraft.attachmentsJson,
                            inReplyToJson: resolvedThreading.inReplyTo.isEmpty ? nil : StorageJSON.encode(resolvedThreading.inReplyTo),
                            referencesJson: resolvedThreading.references.isEmpty ? nil : StorageJSON.encode(resolvedThreading.references)
                        )
                        // A sync during the send may have this email already, or have seen it deleted.
                        _ = try FetchGuard.storeBodies(
                            of: [localEmail],
                            accountId: accountId,
                            isCurrent: FetchGuard.isCurrent(
                                since: stateBeforeSend, responseState: emailNewState, accountId: accountId, in: db
                            ),
                            in: db
                        )

                        var localDraftIdsToDelete: [String] = []
                        if let oldDraftId = effectivePreviousDraftServerEmailId, !oldDraftId.isEmpty, oldDraftId != createdEmail.id {
                            localDraftIdsToDelete.append(oldDraftId)
                        }
                        if let callerDraftId = draft.serverEmailId,
                           !callerDraftId.isEmpty,
                           callerDraftId != createdEmail.id,
                           !localDraftIdsToDelete.contains(callerDraftId) {
                            localDraftIdsToDelete.append(callerDraftId)
                        }
                        var affectedThreadIds: Set<String> = [localEmail.threadId]
                        if !localDraftIdsToDelete.isEmpty {
                            let deletedThreadIds = try EmailRecord.deleteEmails(
                                accountId: accountId,
                                ids: localDraftIdsToDelete,
                                in: db
                            )
                            affectedThreadIds.formUnion(deletedThreadIds)
                        }
                        // An undo recorded on the row is left for reconciliation to carry out.
                        var storedPayload = ackedPayload
                        storedPayload.cancelRequested = try PendingMutationRecord.fetchOne(
                            db,
                            sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                            arguments: [accountId, inFlightMutationId]
                        ).flatMap { StorageJSON.decode(SubmitEmailPayload.self, from: $0.payloadJson) }?.cancelRequested
                        if storedPayload.isCancelRequested {
                            // The draft to restore is now the email just created.
                            try db.execute(
                                sql: "UPDATE local_drafts SET serverEmailId = ? WHERE accountId = ? AND clientId = ?",
                                arguments: [createdEmail.id, accountId, savedDraft.clientId]
                            )
                        } else {
                            try db.execute(
                                sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                                arguments: [accountId, savedDraft.clientId]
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
                                savedDraft.clientId,
                                PendingMutationState.queued.rawValue,
                                PendingMutationState.needsReconcile.rawValue,
                            ]
                        )
                        try db.execute(
                            sql: """
                                UPDATE pending_mutations
                                SET state = ?, ackedNewState = ?, payloadJson = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                                WHERE accountId = ? AND id = ?
                            """,
                            arguments: [
                                (storedPayload.isCancelRequested ? PendingMutationState.needsReconcile : .acked).rawValue,
                                ackedNewState,
                                StorageJSON.encode(storedPayload),
                                now.timeIntervalSince1970,
                                accountId,
                                inFlightMutationId,
                            ]
                        )
                        try projector.recompute(accountId: accountId, threadIds: affectedThreadIds, in: db)
                    }
                }
            } catch {
                // Server already accepted the submission! Never rethrow as a send failure;
                // mark the row `needsReconcile` so delta sync/reconciliation catches up cleanly.
                await transitionInFlightToNeedsReconcileShielded(
                    mutationId: inFlightMutationId,
                    createdEmailId: createdEmail.id,
                    errorDescription: "Post-send local DB write failed: \(error)"
                )
            }

            return SendSubmissionResult(
                state: .submittedOnline(submissionId: resolvedSub.id, emailId: createdEmail.id),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        } catch let error as JMAPError where isDefinitePreSendRejection(error) {
            // Re-thrown from explicit `notCreated` checks above (already marked failed & un-retired).
            throw error
        } catch {
            // EVERY error after `client.execute` started (URLError, CancellationError, HTTP 5xx,
            // decode error, method error, etc.) transitions the row to `needsReconcile` WITHOUT rethrowing!
            await transitionInFlightToNeedsReconcileShielded(
                mutationId: inFlightMutationId,
                createdEmailId: createdEmailFromServer?.id,
                errorDescription: String(describing: error)
            )
            return SendSubmissionResult(
                state: .queuedOffline(mutationId: inFlightMutationId),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        }
    }

    // MARK: - Two-Step Cancel (Undo Send & Scheduled Send)

    /// Cancels a pending server-side Undo Send or Scheduled Send submission using the strict durable two-step protocol:
    /// 0. Resolves `emailId` and mailbox IDs BEFORE Step 1.
    /// 1. Sends `EmailSubmission/set update { [submissionId]: { undoStatus: "canceled" } }` **ALONE** first.
    ///    On `cannotUnsend`, immediately returns `.alreadySent` WITHOUT touching the email.
    ///    If the server no longer has the submission, deletes the local row and returns `.noLongerScheduled`.
    ///    On retry, treats an already-canceled submission as Step 1 success and proceeds to Step 2.
    /// 2. Only if Step 1 succeeds: durably enqueues the restore patch (`drafts` + `$draft: true`) via `MutationOutbox`
    ///    and runs the batched submission destroy + email patch (falling back to durable outbox retry if Step 2 fails).
    public func cancelSubmission(submissionId: String) async throws -> CancelSubmissionResult {
        // Step 0: Resolve emailId and mailbox IDs BEFORE Step 1 so Step 2 always has restore context!
        let (emailId, draftsMbId, sentMbId, scheduledMbId, locallyAlreadyCanceled) = try await resolveSubmissionCancelContext(
            submissionId: submissionId
        )

        // Step 1: Send `EmailSubmission/set update { undoStatus: "canceled" }` ALONE first!
        if !locallyAlreadyCanceled {
            let step1Response: SetResponse<EmailSubmission>?
            do {
                step1Response = try await client.cancelEmailSubmission(id: submissionId, accountId: accountId)
            } catch let error as JMAPError {
                if isCannotUnsendError(error) {
                    return .alreadySent
                }
                // Check whether the submission was already canceled on a prior attempt.
                if let serverStatus = try? await fetchServerSubmissionUndoStatus(submissionId: submissionId) {
                    if serverStatus == .canceled {
                        step1Response = nil
                    } else if serverStatus == .final {
                        return .alreadySent
                    } else {
                        throw error
                    }
                } else {
                    throw error
                }
            }

            if let setError = step1Response?.notUpdated?[submissionId] {
                if setError.type == .cannotUnsend {
                    return .alreadySent
                }
                if setError.type == .notFound {
                    let lookup = try await client.getEmailSubmissions(accountId: accountId, ids: [submissionId])
                    if lookup.notFound.contains(submissionId) {
                        try await deleteLocalSubmission(submissionId: submissionId)
                        return .noLongerScheduled
                    }
                }
                // On retry, the server may reject updating an already-canceled submission (e.g. invalidProperties/notFound).
                if let serverStatus = try? await fetchServerSubmissionUndoStatus(submissionId: submissionId) {
                    if serverStatus == .final {
                        return .alreadySent
                    } else if serverStatus != .canceled {
                        throw JMAPError.setErrors(notCreated: [:], notUpdated: [submissionId: setError], notDestroyed: [:])
                    }
                } else {
                    throw JMAPError.setErrors(notCreated: [:], notUpdated: [submissionId: setError], notDestroyed: [:])
                }
            }
        }

        // Step 1 succeeded! Build the patch that moves the email back to Drafts.
        var restorePatch = PatchObject()
        if let sentMbId {
            restorePatch.setMailbox(sentMbId, included: false)
        }
        if let scheduledMbId {
            restorePatch.setMailbox(scheduledMbId, included: false)
        }
        restorePatch.setMailbox(draftsMbId, included: true)
        restorePatch.setKeyword(EmailKeyword.draft, present: true)

        // Durable before Step 2 can destroy the submission, the only other proof of the cancel.
        let durableRestoreMutation = try await outbox.recordConfirmedCancel(
            submissionId: submissionId,
            emailId: emailId,
            restorePatch: restorePatch
        )

        // Step 2: Best-effort immediate execution of submission destroy + email restore patch in one batch.
        // If this fails (network drop), the restore patch is ALREADY durable in `pending_mutations` and will
        // be retried automatically by `outbox.flush()`!
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        let destroySubReq = EmailSubmissionSetRequest(
            accountId: accountId,
            destroy: [submissionId]
        )
        let destroySubCallId = try builder.add(method: "EmailSubmission/set", arguments: destroySubReq)

        do {
            // Not ahead of an earlier queued change to the same email: the outbox sends both in order.
            var patchEmailCallId: String?
            if try await !outbox.isBlocked(durableRestoreMutation.id) {
                let patchEmailReq = SetRequest<EmailCreate>(accountId: accountId, update: [emailId: restorePatch])
                patchEmailCallId = try builder.add(method: "Email/set", arguments: patchEmailReq)
            }

            let step2Resp = try await client.execute(builder.build())
            _ = try? step2Resp.decodeResponse(
                SetResponse<EmailSubmission>.self,
                forCallId: destroySubCallId,
                expectedMethod: "EmailSubmission/set"
            )
            var patchedState: String?
            if let patchEmailCallId {
                let patchEmailResp: SetResponse<Email> = try step2Resp.decodeResponse(
                    SetResponse<Email>.self,
                    forCallId: patchEmailCallId,
                    expectedMethod: "Email/set"
                )
                try patchEmailResp.throwIfAnyErrors()
                patchedState = patchEmailResp.newState
            }

            // Step 2 succeeded: mark durable restore mutation acked and remove local submission row.
            let ackTime = configuration.now().timeIntervalSince1970
            let newState = patchedState
            let ackedMutationId = patchEmailCallId == nil ? nil : durableRestoreMutation.id
            try await database.writer.write { db in
                try db.execute(
                    sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?",
                    arguments: [accountId, submissionId]
                )
                if let restoreMutId = ackedMutationId {
                    try db.execute(
                        sql: """
                            UPDATE pending_mutations
                            SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                            WHERE accountId = ? AND id = ?
                        """,
                        arguments: [
                            PendingMutationState.acked.rawValue,
                            newState,
                            ackTime,
                            accountId,
                            restoreMutId,
                        ]
                    )
                }
            }
        } catch {
            // Step 1 already canceled the submission and Step 2's restore patch is durably queued in `MutationOutbox`.
            // Do not fail the cancel — local email is already restored to Drafts and outbox will sync it to server!
        }

        return .canceled(restoredEmailId: emailId)
    }

    /// Cancels a locally queued, in-flight, reconciling, or recently acked submission during its undo window.
    public func cancelOfflineSubmission(mutationId: String) async throws -> CancelSubmissionResult {
        let outcome = try await outbox.cancelOrMarkSubmissionForCancel(mutationId: mutationId)
        switch outcome {
        case .canceledQueued:
            return .canceledOffline
        case .markedCancelRequested:
            return .cancelPending
        case .alreadyAcked(let serverSubmissionId):
            if let serverSubmissionId, !serverSubmissionId.isEmpty {
                return try await cancelSubmission(submissionId: serverSubmissionId)
            }
            return .alreadySent
        case .notFoundOrFinal:
            return .alreadySent
        }
    }

    // MARK: - Helpers

    /// Strictly validates `overrideEmail` against `identityEmail` (supporting `*@domain` wildcard identities).
    /// Rejects literal `*` in the local part, malformed addresses, and domain mismatches (case-insensitive).
    public static func validateFromEmailOverride(
        _ overrideEmail: String,
        against identityEmail: String
    ) throws -> String {
        let trimmedOverride = overrideEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = identityEmail.trimmingCharacters(in: .whitespacesAndNewlines)

        let overrideParts = trimmedOverride.split(separator: "@", omittingEmptySubsequences: false)
        guard overrideParts.count == 2 else {
            throw SyncEngineError.invalidOperation("Invalid sender email override '\(trimmedOverride)'.")
        }
        let localPart = String(overrideParts[0])
        let domainPart = String(overrideParts[1])

        guard !localPart.isEmpty,
              !domainPart.isEmpty,
              !localPart.contains("*"),
              !trimmedOverride.contains(where: { $0.isWhitespace || $0.isNewline }),
              domainPart.contains(".") || domainPart.lowercased() == "localhost"
        else {
            throw SyncEngineError.invalidOperation("Invalid sender email override '\(trimmedOverride)'.")
        }

        if trimmedIdentity.hasPrefix("*@") {
            let wildcardDomain = String(trimmedIdentity.dropFirst(2))
            guard !wildcardDomain.isEmpty,
                  !wildcardDomain.contains("@"),
                  domainPart.caseInsensitiveCompare(wildcardDomain) == .orderedSame
            else {
                throw SyncEngineError.invalidOperation(
                    "Sender override '\(trimmedOverride)' does not match wildcard identity '\(trimmedIdentity)'."
                )
            }
            return trimmedOverride
        }

        guard trimmedOverride.caseInsensitiveCompare(trimmedIdentity) == .orderedSame else {
            throw SyncEngineError.invalidOperation(
                "Sender override '\(trimmedOverride)' does not match non-wildcard identity '\(trimmedIdentity)'."
            )
        }
        return trimmedOverride
    }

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
    ) async throws -> (emailId: String, draftsId: String, sentId: String?, scheduledId: String?, locallyCanceled: Bool) {
        let localResult = try await database.reader.read {
            db -> (String?, Bool, String, String?, String?) in
            let subRow = try EmailSubmissionRecord.fetchOne(
                db,
                sql: "SELECT * FROM email_submissions WHERE accountId = ? AND id = ?",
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
            return (subRow?.emailId, subRow?.parsedUndoStatus == .canceled, draftsId, sentId, scheduledId)
        }

        if let emailId = localResult.0, !emailId.isEmpty {
            return (emailId, localResult.2, localResult.3, localResult.4, localResult.1)
        }

        // Fallback: fetch submission from server to obtain its emailId.
        let getSub = try await client.getEmailSubmissions(accountId: accountId, ids: [submissionId])
        guard let sub = getSub.list.first, let emailId = sub.emailId, !emailId.isEmpty else {
            throw SyncEngineError.submissionNotFound(submissionId)
        }
        return (emailId, localResult.2, localResult.3, localResult.4, sub.undoStatus == .canceled)
    }

    private func deleteLocalSubmission(submissionId: String) async throws {
        try await database.writer.write { [accountId] db in
            try db.execute(
                sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?",
                arguments: [accountId, submissionId]
            )
        }
    }

    private func fetchServerSubmissionUndoStatus(submissionId: String) async throws -> UndoStatus? {
        let getSub = try await client.getEmailSubmissions(accountId: accountId, ids: [submissionId])
        return getSub.list.first?.undoStatus
    }

    private func insertInFlightSubmitRow(
        payload: SubmitEmailPayload,
        attemptId: String,
        now: Date
    ) async throws -> String {
        let timestamp = now.timeIntervalSince1970
        return try await database.writer.write { db -> String in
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
            let preStateSnapshot = PreRequestStateSnapshot(dict).encodeToString()

            // Drop any stale queued `draftSync` rows for this draft so they never resurrect or orphan it.
            if let draftId = payload.localDraftId {
                try db.execute(
                    sql: """
                        DELETE FROM pending_mutations
                        WHERE accountId = ? AND mutationType = ? AND targetId = ? AND state = ?
                    """,
                    arguments: [
                        accountId,
                        MutationType.draftSync.rawValue,
                        draftId,
                        PendingMutationState.queued.rawValue,
                    ]
                )
            }

            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.submitEmail.rawValue,
                targetId: payload.localDraftId ?? payload.emailCreationId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                preRequestState: preStateSnapshot,
                state: .inFlight,
                inFlightSince: timestamp,
                attemptId: attemptId,
                createdAt: timestamp,
                updatedAt: timestamp
            )
            try record.insert(db)
            return record.id
        }
    }

    private func transitionInFlightToNeedsReconcileShielded(
        mutationId: String,
        createdEmailId: String?,
        errorDescription: String
    ) async {
        let now = configuration.now().timeIntervalSince1970
        try? await MutationOutbox.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                var updatedPayloadJson: String? = nil
                if let createdEmailId,
                   let existing = try PendingMutationRecord.fetchOne(
                       db,
                       sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ?",
                       arguments: [accountId, mutationId]
                   ),
                   let payload = StorageJSON.decode(SubmitEmailPayload.self, from: existing.payloadJson) {
                    let updated = SubmitEmailPayload(
                        localDraftId: payload.localDraftId,
                        emailCreationId: payload.emailCreationId,
                        existingServerEmailId: createdEmailId,
                        previousDraftServerEmailId: nil,
                        emailCreate: nil,
                        identityId: payload.identityId,
                        identityEmail: payload.identityEmail,
                        rcptTo: payload.rcptTo,
                        messageIdHeader: payload.messageIdHeader,
                        sendMode: payload.sendMode,
                        draftsMailboxId: payload.draftsMailboxId,
                        sentMailboxId: payload.sentMailboxId,
                        scheduledMailboxId: payload.scheduledMailboxId,
                        serverSubmissionId: payload.serverSubmissionId,
                        cancelRequested: payload.cancelRequested
                    )
                    updatedPayloadJson = StorageJSON.encode(updated)
                }

                if let updatedPayloadJson {
                    try db.execute(
                        sql: """
                            UPDATE pending_mutations
                            SET state = ?, payloadJson = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?
                            WHERE accountId = ? AND id = ?
                        """,
                        arguments: [
                            PendingMutationState.needsReconcile.rawValue,
                            updatedPayloadJson,
                            errorDescription,
                            now,
                            accountId,
                            mutationId,
                        ]
                    )
                } else {
                    try db.execute(
                        sql: """
                            UPDATE pending_mutations
                            SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?
                            WHERE accountId = ? AND id = ?
                        """,
                        arguments: [
                            PendingMutationState.needsReconcile.rawValue,
                            errorDescription,
                            now,
                            accountId,
                            mutationId,
                        ]
                    )
                }
            }
        }
    }

    private func markInFlightSubmitFailedShielded(mutationId: String, error: String) async {
        let now = configuration.now().timeIntervalSince1970
        try? await MutationOutbox.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.failed.rawValue,
                        error,
                        now,
                        accountId,
                        mutationId,
                    ]
                )
            }
        }
    }

    private func updateDraftServerEmailIdAndMarkFailedShielded(
        draftClientId: String,
        newServerEmailId: String,
        mutationId: String,
        error: String
    ) async {
        let now = configuration.now().timeIntervalSince1970
        try? await MutationOutbox.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try db.execute(
                    sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                    arguments: [newServerEmailId, now, accountId, draftClientId]
                )
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.failed.rawValue,
                        error,
                        now,
                        accountId,
                        mutationId,
                    ]
                )
            }
        }
    }

    private func persistDraftForSubmission(
        _ draft: LocalDraftRecord,
        now: Date
    ) async throws -> LocalDraftRecord {
        var initial = draft
        initial.accountId = accountId
        initial.updatedAt = now.timeIntervalSince1970
        let snapshot = initial

        return try await database.writer.write { [accountId] db in
            var record = snapshot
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
    }

    private func isDefinitePreSendRejection(_ error: JMAPError) -> Bool {
        if case .setErrors = error {
            return true
        }
        return false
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
}
