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
    /// It can't be told whether it was sent. The draft is kept, and `unreportedFailures` says so.
    case unconfirmed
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
    private var ownFlushes: [UUID: Task<Void, Never>] = [:]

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
    /// - It only ever goes out from the address of `fromEmailOverride`, or else of the draft: if its identity
    ///   is gone, with another that sends as exactly that address, and otherwise not at all. If the server
    ///   can't be asked, it is queued and the outbox decides.
    /// - Parameter sender: The identity as the user saw it. Its name and Reply-To go with the message even if
    ///   they were changed since, or another identity takes its place.
    /// - Parameter hold: For a caller that says so itself if this throws. What was recorded under it before, by
    ///   `cancelToReschedule`, is done with once this send is stored.
    public func send(
        draft: LocalDraftRecord,
        mode: ComposeSendMode,
        fromEmailOverride: String? = nil,
        sender: IdentityRecord? = nil,
        threading: ComposeThreadingContext? = nil,
        isOffline: Bool = false,
        undo: UndoableSend? = nil,
        hold: OutcomeHold? = nil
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

        // Retire the draft FIRST and await any in-flight lazy remote sync BEFORE reading/saving
        // `local_drafts`, so no debounced auto-save or 10s remote sync can start in the window
        // between saving and submitting.
        await draftSync.retireForSending(clientId: draft.clientId)
        // Read after that wait, so that it does not eat into the undo window.
        let now = configuration.now()

        var shouldUnretireOnEarlyError = true
        let savedDraft: LocalDraftRecord
        let recipients: [String]
        let identity: IdentityRecord
        let isQueued: Bool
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
            savedDraft = try await persistDraftForSubmission(draft, now: now, undo: undo)
            guard !savedDraft.hasUnfinishedAttachments else {
                throw SyncEngineError.attachmentsNotUploaded
            }

            recipients = Self.deduplicatedRecipients(
                to: StorageJSON.parseAddresses(from: savedDraft.toJson),
                cc: StorageJSON.parseAddresses(from: savedDraft.ccJson),
                bcc: StorageJSON.parseAddresses(from: savedDraft.bccJson)
            )
            guard !recipients.isEmpty else {
                throw SyncEngineError.missingRecipients
            }

            let chosenAddress = SenderIdentity.address(fromEmailOverride ?? savedDraft.fromEmail)
            (identity, isQueued) = try await resolveSender(
                chosenId: savedDraft.identityId, address: chosenAddress, isOffline: isOffline
            )

            (draftsMbId, sentMbId, scheduledMbId, resolvedThreading) = try await database.reader.read {
                db -> (String, String, String?, ComposeThreadingContext) in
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
                return (draftsId, sentId, scheduledId, threadCtx)
            }

            // Strictly validate optional `fromEmailOverride` (or persisted `savedDraft.fromEmail`) against
            // wildcard `*@domain` identities so spoofed senders or literal `*` local parts are rejected.
            if let chosenAddress {
                effectiveSenderEmail = try Self.validateFromEmailOverride(chosenAddress, against: identity.email)
            } else {
                if identity.isWildcard {
                    throw SyncEngineError.invalidOperation("Wildcard identity '\(identity.email)' requires a concrete sender address.")
                }
                effectiveSenderEmail = identity.email
            }

            effectiveIdentity = IdentityRecord(
                accountId: identity.accountId,
                id: identity.id,
                name: sender?.name ?? identity.name,
                email: effectiveSenderEmail,
                replyToJson: sender?.replyToJson ?? identity.replyToJson,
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
            if isQueued {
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
                let hold = maxDelayedSend > 0 ? min(desiredHoldFor, maxDelayedSend) : desiredHoldFor
                let buffer = min(configuration.undoWindowBufferSeconds, hold)
                let deadline = now.addingTimeInterval(TimeInterval(hold - buffer))
                submitMode = .undoSend(undoDeadline: deadline, holdForBufferSeconds: buffer)
                if !isQueued && maxDelayedSend == 0 {
                    // Server does not support FUTURERELEASE: hold in the outbox instead, so the send can
                    // still be canceled locally.
                    envelope = try Envelope.validated(
                        mailFrom: EnvelopeAddress(email: effectiveSenderEmail),
                        rcptTo: recipients.map { .rcptTo($0) }
                    )
                    holdLocallyUntil = submitMode.releaseAt
                } else {
                    envelope = try Envelope.holdFor(
                        seconds: hold,
                        mailFrom: effectiveSenderEmail,
                        rcptTo: recipients
                    )
                }
                undoWindowExpiresAt = deadline
                effectiveScheduledSendAt = nil
                isScheduled = false
                undo?.onUndoWindow(deadline)

            case .scheduled(let requestedDate):
                let effectiveDate: Date
                if maxDelayedSend > 0 {
                    let maxAllowed = now.addingTimeInterval(TimeInterval(maxDelayedSend))
                    effectiveDate = min(requestedDate, maxAllowed)
                } else if !isQueued {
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
        outboxPayload.draft = savedDraft

        if isQueued || holdLocallyUntil != nil {
            let queued = try await outbox.enqueueSubmitEmail(
                payload: outboxPayload,
                nextAttemptAt: holdLocallyUntil,
                undo: undo,
                hold: hold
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
        let emailSetArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([emailCreationId: emailCreateJSON]),
        ]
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

        let (inFlightRow, waitsItsTurn) = try await insertInFlightSubmitRow(
            payload: outboxPayload,
            attemptId: attemptId,
            now: now,
            undo: undo,
            hold: hold
        )
        let inFlightMutationId = inFlightRow.id
        // An earlier change to this draft is unresolved, so the outbox sends it after that. Or once resumed.
        if waitsItsTurn {
            // Not awaited: Undo needs the mutation ID at once.
            flushApart()
            return SendSubmissionResult(
                state: .queuedOffline(mutationId: inFlightMutationId),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        }

        let stateBeforeSend = try await database.reader.read { db in
            try FetchGuard.stateToken(accountId: accountId, in: db)
        }

        // The last chance to stop it here: an undo that got to the row first has deleted it.
        guard try await outbox.beginSubmitRequest(inFlightRow) else {
            throw SendUndoneError()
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
                await markInFlightSubmitFailedShielded(
                    inFlightRow, error: String(describing: err), lostBlobs: MutationOutbox.lostBlobs(in: err), hold: hold
                )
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
                // Email/set created `createdEmail.id`, but EmailSubmission/set
                // definitely rejected creating the submission! Point `local_drafts.serverEmailId` at `createdEmail.id`
                // so it is never orphaned, mark failed, un-retire draft, and throw.
                let err = JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
                let refusal = SenderIdentity.isRefused(by: err)
                    ? await outbox.handleRefusedSender(inFlightRow, createdEmailId: createdEmail.id) : nil
                if refusal == .requeued {
                    flushApart()
                    return SendSubmissionResult(
                        state: .queuedOffline(mutationId: inFlightMutationId),
                        messageIdHeader: messageId,
                        undoWindowExpiresAt: undoWindowExpiresAt,
                        effectiveScheduledSendAt: effectiveScheduledSendAt
                    )
                }
                await markInFlightSubmitFailedShielded(
                    inFlightRow,
                    createdEmailId: createdEmail.id,
                    isSenderUnavailable: refusal == .unavailable,
                    error: String(describing: err),
                    hold: hold
                )
                await draftSync.unretireDraft(clientId: savedDraft.clientId)
                if refusal == .unavailable { throw SyncEngineError.senderUnavailable(effectiveSenderEmail) }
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

            let ackedNewState = subResp.newState
            let emailNewState = emailResp.newState

            // Persist EmailSubmission, optimistic local Email copy, clean up LocalDraftRecord, AND mark
            // the `pending_mutations` row `.acked` atomically, shielded from task cancellation.
            var removesOldDraft = false
            do {
                removesOldDraft = try await MutationOutbox.runUninterruptible { [database, accountId, projector] in
                    try await database.writer.write { db -> Bool in
                        // An undo may have found the send on the server and finished the row already.
                        guard var current = try MutationOutbox.current(inFlightRow, in: db),
                              var storedPayload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                        else { return false }
                        storedPayload.serverSubmissionId = resolvedSub.id
                        let subRecord = SyncRecordMapper.submissionRecord(from: resolvedSub, accountId: accountId, now: now)
                        try subRecord.save(db)
                        try MutationOutbox.rememberSubmission(
                            resolvedSub.id, of: emailCreationId,
                            accountId: accountId, now: now.timeIntervalSince1970, in: db
                        )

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
                            replyToJson: StorageJSON.encode(
                                (emailCreate.replyTo ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
                            ),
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
                            attachmentsJson: StorageJSON.encode(savedDraft.parsedAttachments.map { attachment in
                                var sent = attachment
                                sent.localFile = nil
                                sent.lostBlobs = nil
                                return sent
                            }),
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

                        let removes = try MutationOutbox.queueRemovalOfReplacedDrafts(
                            of: savedDraft.clientId, alsoAt: effectivePreviousDraftServerEmailId,
                            replacedBy: createdEmail.id,
                            accountId: accountId, now: now.timeIntervalSince1970, in: db
                        )
                        // An undo recorded on the row is left for reconciliation to carry out.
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
                        try MutationOutbox.supersedeDraftUploads(
                            accountId: accountId, localDraftId: savedDraft.clientId, in: db
                        )
                        current.state = (storedPayload.isCancelRequested ? PendingMutationState.needsReconcile : .acked).rawValue
                        current.ackedNewState = ackedNewState
                        current.payloadJson = StorageJSON.encode(storedPayload)
                        current.inFlightSince = nil
                        current.lastError = nil
                        current.updatedAt = now.timeIntervalSince1970
                        try current.update(db)
                        try projector.recompute(accountId: accountId, threadIds: [localEmail.threadId], in: db)
                        return removes
                    }
                }
            } catch {
                // Server already accepted the submission! Never rethrow as a send failure;
                // mark the row `needsReconcile` so delta sync/reconciliation catches up cleanly.
                await transitionInFlightToNeedsReconcileShielded(
                    inFlightRow,
                    createdEmailId: createdEmail.id,
                    submissionId: resolvedSub.id,
                    errorDescription: "Post-send local DB write failed: \(error)"
                )
            }

            // Not awaited, so that the send is reported at once.
            if removesOldDraft || undo?.isUndone == true {
                flushApart()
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
        } catch let error as SyncEngineError where error == .senderUnavailable(effectiveSenderEmail) {
            // As above.
            throw error
        } catch {
            // EVERY error after `client.execute` started (URLError, CancellationError, HTTP 5xx,
            // decode error, method error, etc.) transitions the row to `needsReconcile` WITHOUT rethrowing!
            await transitionInFlightToNeedsReconcileShielded(
                inFlightRow,
                createdEmailId: createdEmailFromServer?.id,
                submissionId: nil,
                errorDescription: String(describing: error)
            )
            flushIfUndone(undo)
            return SendSubmissionResult(
                state: .queuedOffline(mutationId: inFlightMutationId),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        }
    }

    // MARK: - Two-Step Cancel (Undo Send & Scheduled Send)

    /// Cancels a scheduled send to schedule it again from `address`. If that can't be sent from any more, or
    /// this can't be found out, it throws and leaves the send as it was scheduled.
    /// - Parameter hold: To be passed on to the `send` that schedules it again. Until then the email is recorded
    ///   under it as not sent.
    public func cancelToReschedule(
        submissionId: String, identityId: String?, address: String?, hold: OutcomeHold? = nil
    ) async throws -> CancelSubmissionResult {
        // Asked even if one is stored, which may be gone by now.
        try await refreshIdentities()
        let sender = try await database.reader.read { [accountId] db in
            try SenderIdentity.find(accountId: accountId, chosenId: identityId, address: address, in: db)
        }
        guard sender != nil else {
            throw address.map(SyncEngineError.senderUnavailable) ?? .noSenderChosen
        }
        return try await cancelSubmission(submissionId: submissionId, isToBeSentAgain: true, hold: hold)
    }

    /// Cancels a pending server-side Undo Send or Scheduled Send submission using the strict durable two-step protocol:
    /// 0. Resolves `emailId` and mailbox IDs BEFORE Step 1.
    /// 1. Sends `EmailSubmission/set update { [submissionId]: { undoStatus: "canceled" } }` **ALONE** first.
    ///    On `cannotUnsend`, immediately returns `.alreadySent` WITHOUT touching the email.
    ///    If the server no longer has the submission, deletes the local row and returns `.noLongerScheduled`.
    ///    On retry, treats an already-canceled submission as Step 1 success and proceeds to Step 2.
    /// 2. Only if Step 1 succeeds: durably enqueues the restore patch (`drafts` + `$draft: true`) via `MutationOutbox`
    ///    and runs the batched submission destroy + email patch (falling back to durable outbox retry if Step 2 fails).
    public func cancelSubmission(submissionId: String) async throws -> CancelSubmissionResult {
        try await cancelSubmission(submissionId: submissionId, isToBeSentAgain: false, hold: nil)
    }

    private func cancelSubmission(
        submissionId: String, isToBeSentAgain: Bool, hold: OutcomeHold?
    ) async throws -> CancelSubmissionResult {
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
        // If it doesn't get as far as being sent again, the user has to hear that it won't go out.
        let durableRestoreMutation = try await outbox.recordConfirmedCancel(
            submissionId: submissionId,
            emailId: emailId,
            restorePatch: restorePatch,
            unsent: isToBeSentAgain ? SubmitEmailPayload(
                emailCreationId: MutationOutbox.makeClientId(prefix: "send"), existingServerEmailId: emailId,
                identityId: "", identityEmail: "", rcptTo: [], messageIdHeader: "", sendMode: .immediate,
                draftsMailboxId: draftsMbId, sentMailboxId: sentMbId ?? ""
            ) : nil,
            hold: hold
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
                            SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?,
                                ackedOrder = ?, sentAfter = ?
                            WHERE accountId = ? AND id = ? AND state IN (?, ?, ?)
                        """,
                        arguments: [
                            PendingMutationState.acked.rawValue,
                            newState,
                            ackTime,
                            try MutationOutbox.lastAckedOrder(accountId: accountId, in: db) + 1,
                            durableRestoreMutation.sentAfter,
                            accountId,
                            restoreMutId,
                            // The outbox may have taken it up meanwhile; a failed one stays failed.
                            PendingMutationState.queued.rawValue,
                            PendingMutationState.inFlight.rawValue,
                            PendingMutationState.needsReconcile.rawValue,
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

    /// Undoes a send, however far it has got. Never waits for `send` to finish. `draft` is what was
    /// passed to `send`, for an undo that comes before there is anything else to restore it from.
    public func undoSend(
        _ send: UndoableSend, draft: LocalDraftRecord, hold: OutcomeHold? = nil
    ) async throws -> CancelSubmissionResult {
        if let mutationId = send.undo() {
            return try await cancelOfflineSubmission(mutationId: mutationId, hold: hold)
        }
        // No row, so `send` will stop before it makes one.
        await draftSync.unretireDraft(clientId: draft.clientId)
        try await outbox.restoreUnsentDraft(draft)
        return .canceledOffline
    }

    /// Flushes without making the caller wait.
    private func flushApart(after first: @escaping @Sendable () async -> Void = {}) {
        let id = UUID()
        ownFlushes[id] = Task {
            await first()
            _ = try? await outbox.flush()
            ownFlushes[id] = nil
        }
    }

    /// For tests: returns once no such flush is to come.
    func waitForOwnFlushes() async {
        while let flush = ownFlushes.values.first { await flush.value }
    }

    private func flushIfUndone(_ undo: UndoableSend?) {
        guard undo?.isUndone == true else { return }
        flushApart()
    }

    /// Cancels a locally queued, in-flight, reconciling, or recently acked submission during its undo window.
    public func cancelOfflineSubmission(
        mutationId: String, hold: OutcomeHold? = nil
    ) async throws -> CancelSubmissionResult {
        let outcome = try await outbox.cancelOrMarkSubmissionForCancel(mutationId: mutationId, hold: hold)
        switch outcome {
        case .canceledQueued:
            return .canceledOffline
        case .markedCancelRequested:
            // Its request may still be out, with the hold running down.
            flushApart(after: { [outbox] in await outbox.chaseUndoneSend(mutationId: mutationId) })
            return .cancelPending
        case .accepted(let serverSubmissionId):
            // The row now says to cancel it, so the outbox does if this attempt can't.
            do {
                return try await outbox.cancelAcceptedSend(
                    mutationId: mutationId, submissionId: serverSubmissionId
                ) ?? .cancelPending
            } catch {
                return .cancelPending
            }
        case .unconfirmed:
            return .unconfirmed
        case .notFoundOrFinal:
            return .alreadySent
        }
    }

    // MARK: - Helpers

    /// The identity to send with, asking the server for the current ones before refusing.
    /// - Returns: also whether to leave the send to the outbox: offline, or if the server couldn't be asked.
    private func resolveSender(
        chosenId: String?, address: String?, isOffline: Bool
    ) async throws -> (IdentityRecord, isQueued: Bool) {
        func find() async throws -> IdentityRecord? {
            try await database.reader.read { [accountId] db in
                try SenderIdentity.find(accountId: accountId, chosenId: chosenId, address: address, in: db)
            }
        }
        if let stored = try await find() { return (stored, isOffline) }

        var isUnknown = isOffline
        if !isOffline {
            do {
                try await refreshIdentities()
                if let fetched = try await find() { return (fetched, false) }
            } catch where MutationOutbox.verdict(on: error) != .refused {
                isUnknown = true
            }
        }
        guard let address else { throw SyncEngineError.noSenderChosen }
        guard isUnknown else { throw SyncEngineError.senderUnavailable(address) }
        return (IdentityRecord(accountId: accountId, id: chosenId ?? "", email: address), true)
    }

    private func refreshIdentities() async throws {
        try await SenderIdentity.refresh(
            accountId: accountId, client: client, database: database, now: configuration.now()
        )
    }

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
                  MailAddress.key(trimmedOverride) == MailAddress.key("\(localPart)@\(wildcardDomain)")
            else {
                throw SyncEngineError.invalidOperation(
                    "Sender override '\(trimmedOverride)' does not match wildcard identity '\(trimmedIdentity)'."
                )
            }
            return trimmedOverride
        }

        guard MailAddress.key(trimmedOverride) == MailAddress.key(trimmedIdentity) else {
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
            if seen.insert(MailAddress.key(trimmed)).inserted {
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

    /// Inserts the row of a send about to be made directly. If the outbox's ordering holds it back, or
    /// sending is halted, it is left queued instead.
    private func insertInFlightSubmitRow(
        payload: SubmitEmailPayload,
        attemptId: String,
        now: Date,
        undo: UndoableSend?,
        hold: OutcomeHold?
    ) async throws -> (PendingMutationRecord, Bool) {
        let timestamp = now.timeIntervalSince1970
        return try await database.writer.write { [accountId, outbox] db -> (PendingMutationRecord, Bool) in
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

            if let draftId = payload.localDraftId {
                try MutationOutbox.makeWayForSend(
                    accountId: accountId, localDraftId: draftId, instead: hold?.rowIds ?? [], in: db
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
            var footprints: OutboxOrder.Cache = [:]
            let isBlocked = try outbox.isHaltRequested
                || OutboxOrder.unresolved(accountId: accountId, cache: &footprints, in: db)
                .contains { $0.id == record.id && $0.isBlocked }
            if isBlocked {
                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, attemptId = NULL, preRequestState = NULL
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [PendingMutationState.queued.rawValue, accountId, record.id]
                )
            }
            // Last, so that the handle never knows of a row an undo would find in another state.
            guard undo?.record(mutationId: record.id) != false else { throw SendUndoneError() }
            return (record, isBlocked)
        }
    }

    private func transitionInFlightToNeedsReconcileShielded(
        _ attempted: PendingMutationRecord,
        createdEmailId: String?,
        submissionId: String?,
        errorDescription: String
    ) async {
        let now = configuration.now().timeIntervalSince1970
        try? await MutationOutbox.runUninterruptible { [database] in
            try await database.writer.write { db in
                guard var row = try MutationOutbox.current(attempted, in: db) else { return }
                if var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) {
                    if let createdEmailId {
                        payload = payload.reusingServerEmail(createdEmailId)
                    }
                    payload.serverSubmissionId = submissionId ?? payload.serverSubmissionId
                    row.payloadJson = StorageJSON.encode(payload)
                }
                row.state = PendingMutationState.needsReconcile.rawValue
                row.inFlightSince = nil
                row.lastError = errorDescription
                row.updatedAt = now
                try row.update(db)
            }
        }
    }

    /// Records a send the server refused, for `hold` to tell. If the user had undone it meanwhile, that is what
    /// they are told, by the banner.
    private func markInFlightSubmitFailedShielded(
        _ attempted: PendingMutationRecord,
        createdEmailId: String? = nil,
        isSenderUnavailable: Bool = false,
        error: String,
        lostBlobs: Set<String> = [],
        hold: OutcomeHold?
    ) async {
        let now = configuration.now().timeIntervalSince1970
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let undoneDraft = try? await MutationOutbox.runUninterruptible { [database, accountId] in
            try await database.writer.write { db -> String? in
                guard var current = try MutationOutbox.current(attempted, in: db) else { return nil }
                current.state = PendingMutationState.failed.rawValue
                current.attemptId = MutationOutbox.unreportedFailureMarker
                current.inFlightSince = nil
                current.lastError = error
                current.updatedAt = now
                var payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                if isSenderUnavailable, payload != nil {
                    payload?.isSenderUnavailable = true
                    current.payloadJson = StorageJSON.encode(payload)
                }
                try current.update(db)
                if let createdEmailId, let draftId = payload?.localDraftId {
                    // Created but not submitted, so the draft is that email.
                    try MutationOutbox.queueRemovalOfReplacedDrafts(
                        of: draftId, alsoAt: payload?.previousDraftServerEmailId, replacedBy: createdEmailId,
                        accountId: accountId, now: now, in: db
                    )
                    try db.execute(
                        sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                        arguments: [createdEmailId, now, accountId, draftId]
                    )
                }
                if let draftId = payload?.localDraftId {
                    try MutationOutbox.handleLostBlobs(
                        lostBlobs, ofDraft: draftId, accountId: accountId, now: now, in: db
                    )
                }
                guard let payload, payload.isCancelRequested else {
                    hold?.cover(current.id)
                    return nil
                }
                try MutationOutbox.finishUndoneSend(
                    accountId: accountId, mutationId: current.id, outcome: .canceled, now: now, in: db
                )
                return try MutationOutbox.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: createdEmailId,
                    idleDelay: idleDelay, now: now, in: db
                )
            }
        }
        if let undoneDraft {
            outbox.setRetired(false, draft: undoneDraft)
        }
    }

    private func persistDraftForSubmission(
        _ draft: LocalDraftRecord,
        now: Date,
        undo: UndoableSend?
    ) async throws -> LocalDraftRecord {
        var sent = draft
        sent.updatedAt = now.timeIntervalSince1970
        // Whatever was made before Send was tapped is behind it.
        sent.revision = nil
        let snapshot = sent

        let idleDelay = configuration.draftRemoteSyncIdleDelay
        return try await database.writer.write { [accountId, outbox] db in
            // Checked inside the write: an Undo may already have restored the draft under a new ID.
            guard undo?.isUndone != true else { throw SendUndoneError() }
            let record = try outbox.storeDraft(snapshot, in: db) ?? snapshot
            // In case the send goes no further.
            try MutationOutbox.oweDraftUpload(
                accountId: accountId,
                localDraftId: record.clientId,
                notBefore: record.updatedAt + idleDelay,
                now: record.updatedAt,
                in: db
            )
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
