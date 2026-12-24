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
            try MutationOutbox.hasUnresolvedSend(accountId: accountId, localDraftId: draft.clientId, in: db)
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
        let sentMbId: String
        let resolvedThreading: ComposeThreadingContext
        let effectiveSenderEmail: String
        let effectiveIdentity: IdentityRecord
        let messageId: String
        let emailCreate: EmailCreate
        let payload: SubmitEmailPayload
        let submit: SubmitRequest
        let serverHold: SubmitRequest.Hold
        let undoWindowExpiresAt: Date?
        let effectiveScheduledSendAt: Date?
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

            let (draftsMbId, scheduledMbId): (String, String?)
            (draftsMbId, sentMbId, scheduledMbId, resolvedThreading) = try await database.reader.read {
                db -> (String, String, String?, ComposeThreadingContext) in
                let draftsId = try MutationOutbox.requiredMailboxId(
                    accountId: accountId, role: StorageConstants.MailboxRole.drafts, in: db
                )
                let sentId = try MutationOutbox.requiredMailboxId(
                    accountId: accountId, role: StorageConstants.MailboxRole.sent, in: db
                )
                let scheduledId = try MutationOutbox.mailboxId(
                    accountId: accountId, role: StorageConstants.MailboxRole.scheduled, in: db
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

            messageId = DraftSyncManager.generateMessageID(senderEmail: effectiveSenderEmail)

            // Strip Bcc from message headers (`includeBccHeader: false`); Bcc recipients are delivered via `envelope.rcptTo`.
            emailCreate = await draftSync.buildEmailCreate(
                from: savedDraft,
                identity: effectiveIdentity,
                mailboxId: draftsMbId,
                includeBccHeader: false,
                includeDraftKeyword: true,
                threading: resolvedThreading
            )

            // Compute session-clamped delayed send timing.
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

            let submitMode: SubmitSendMode
            switch mode {
            case .immediate:
                submitMode = .immediate
                serverHold = .none
                undoWindowExpiresAt = nil
                effectiveScheduledSendAt = nil

            case .undoSend(let requestedHoldFor):
                let desiredHoldFor = max(1, requestedHoldFor ?? configuration.defaultUndoSendDelaySeconds)
                let hold = maxDelayedSend > 0 ? min(desiredHoldFor, maxDelayedSend) : desiredHoldFor
                let buffer = min(configuration.undoWindowBufferSeconds, hold)
                let deadline = now.addingTimeInterval(TimeInterval(hold - buffer))
                submitMode = .undoSend(undoDeadline: deadline, holdForBufferSeconds: buffer)
                if !isQueued && maxDelayedSend == 0 {
                    // Server does not support FUTURERELEASE: hold in the outbox instead, so the send can
                    // still be canceled locally.
                    serverHold = .none
                    holdLocallyUntil = submitMode.releaseAt
                } else {
                    serverHold = .seconds(hold)
                }
                undoWindowExpiresAt = deadline
                effectiveScheduledSendAt = nil

            case .scheduled(let requestedDate):
                let effectiveDate: Date
                if requestedDate <= now {
                    // It has come meanwhile, so there is nothing to wait for in Scheduled.
                    effectiveDate = requestedDate
                    serverHold = .none
                } else {
                    if maxDelayedSend > 0 {
                        let maxAllowed = now.addingTimeInterval(TimeInterval(maxDelayedSend))
                        effectiveDate = min(requestedDate, maxAllowed)
                    } else if !isQueued {
                        // Online and server reports maxDelayedSend == 0 -> delayed send unsupported.
                        throw SyncEngineError.delayedSendNotSupported
                    } else {
                        effectiveDate = requestedDate
                    }
                    serverHold = .until(effectiveDate)
                }
                submitMode = .scheduled(sendAt: effectiveDate)
                undoWindowExpiresAt = effectiveDate
                effectiveScheduledSendAt = effectiveDate
            }

            var composed = SubmitEmailPayload(
                localDraftId: savedDraft.clientId,
                emailCreationId: MutationOutbox.makeClientId(prefix: "send"),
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
            composed.draft = savedDraft
            payload = composed
            // Also for one to be queued: what can't be asked for is refused while the draft is still open.
            submit = try SubmitRequest(payload, hold: serverHold, accountId: accountId)
            if case .undoSend = mode, let undoWindowExpiresAt {
                undo?.onUndoWindow(undoWindowExpiresAt)
            }

            shouldUnretireOnEarlyError = false
        } catch {
            if shouldUnretireOnEarlyError {
                await draftSync.unretireDraft(clientId: draft.clientId)
            }
            throw error
        }

        func queued(as mutationId: String) -> SendSubmissionResult {
            SendSubmissionResult(
                state: .queuedOffline(mutationId: mutationId),
                messageIdHeader: messageId,
                undoWindowExpiresAt: undoWindowExpiresAt,
                effectiveScheduledSendAt: effectiveScheduledSendAt
            )
        }

        if isQueued || holdLocallyUntil != nil {
            return queued(as: try await outbox.enqueueSubmitEmail(
                payload: payload,
                nextAttemptAt: holdLocallyUntil,
                undo: undo,
                hold: hold
            ).id)
        }

        // Online path: execute single batched JMAP request (`Email/set` create + `EmailSubmission/set`).
        // Crash-safe ZERO double-send guard: atomically capture preRequestState AND insert an
        // `inFlight` submitEmail row BEFORE calling `client.execute`!
        let attemptId = MutationOutbox.registerLiveAttemptId()
        defer { MutationOutbox.unregisterLiveAttemptId(attemptId) }

        let (inFlightRow, waitsItsTurn) = try await insertInFlightSubmitRow(
            payload: payload,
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
            return queued(as: inFlightMutationId)
        }

        let stateBeforeSend = try await database.reader.read { db in
            try FetchGuard.stateToken(accountId: accountId, in: db)
        }

        // The last chance to stop it here: an undo that got to the row first has deleted it.
        switch try await outbox.beginSubmitRequest(inFlightRow) {
        case .begun: break
        case .undone: throw SendUndoneError()
        case .submitted:
            flushApart()
            return queued(as: inFlightMutationId)
        }

        // From this point on, `client.execute` may have committed on the server.
        // Only a definite refusal of the email or of its submission may throw; EVERY other error (URLError,
        // CancellationError, HTTP 5xx, decode error, method error, etc.) MUST transition the row to
        // `needsReconcile` without rethrowing!
        var createdEmailId: String?
        var submissionId: String?
        let createdEmail: Email
        let submission: EmailSubmission
        let answer: SubmitRequest.Answer
        do {
            answer = try submit.answer(in: try await client.execute(submit.request), now: now)
            createdEmailId = answer.createdEmail?.id
            submission = try answer.submission.get()
            submissionId = submission.id
            createdEmailId = createdEmailId ?? submission.emailId
            guard let email = answer.createdEmail else {
                throw JMAPError.codingError("Email/set did not return created email")
            }
            createdEmail = email
        } catch where isDefinitePreSendRejection(error) {
            let refusal = SenderIdentity.isRefused(by: error)
                ? await outbox.handleRefusedSender(inFlightRow, createdEmailId: createdEmailId) : nil
            if refusal == .requeued {
                flushApart()
                return queued(as: inFlightMutationId)
            }
            await markInFlightSubmitFailedShielded(
                inFlightRow,
                createdEmailId: createdEmailId,
                isSenderUnavailable: refusal == .unavailable,
                error: String(describing: error),
                lostBlobs: MutationOutbox.lostBlobs(in: error),
                hold: hold
            )
            await draftSync.unretireDraft(clientId: savedDraft.clientId)
            throw refusal == .unavailable ? SyncEngineError.senderUnavailable(effectiveSenderEmail) : error
        } catch {
            if MutationOutbox.isPutOff(by: error) {
                _ = await outbox.retryUnmadeSend(inFlightRow, after: error, createdEmailId: createdEmailId)
                flushIfUndone(undo)
                return queued(as: inFlightMutationId)
            }
            await transitionInFlightToNeedsReconcileShielded(
                inFlightRow,
                createdEmailId: createdEmailId,
                submissionId: submissionId,
                errorDescription: String(describing: error)
            )
            flushIfUndone(undo)
            return queued(as: inFlightMutationId)
        }

        // Persist EmailSubmission, optimistic local Email copy, clean up LocalDraftRecord, AND mark
        // the `pending_mutations` row `.acked` atomically, shielded from task cancellation.
        var recorded: MutationOutbox.AcceptedSend?
        do {
            recorded = try await MutationOutbox.runUninterruptible { [database, accountId, projector] in
                try await database.writer.write { db in
                    guard let recorded = try MutationOutbox.recordAcceptedSend(
                        of: inFlightRow, as: submission, newState: answer.submissionState, now: now, in: db
                    ) else { return nil }

                    let finalMailboxId: String
                    let finalKeywords: [String: Bool]
                    if case .until = serverHold {
                        finalMailboxId = payload.scheduledMailboxId ?? payload.draftsMailboxId
                        finalKeywords = [EmailKeyword.seen: true, EmailKeyword.draft: true]
                    } else {
                        finalMailboxId = payload.sentMailboxId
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
                        hasAttachment: !savedDraft.parsedAttachments.isEmpty,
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
                            since: stateBeforeSend, responseState: answer.emailState, accountId: accountId, in: db
                        ),
                        in: db
                    )
                    try projector.recompute(accountId: accountId, threadIds: [localEmail.threadId], in: db)
                    return recorded
                }
            }
        } catch {
            // Server already accepted the submission! Never rethrow as a send failure;
            // mark the row `needsReconcile` so delta sync/reconciliation catches up cleanly.
            await transitionInFlightToNeedsReconcileShielded(
                inFlightRow,
                createdEmailId: createdEmail.id,
                submissionId: submission.id,
                errorDescription: "Post-send local DB write failed: \(error)"
            )
        }

        if let recorded {
            await outbox.followUp(recorded)
        }
        // Not awaited, so that the send is reported at once.
        if recorded?.removesOldCopy == true || recorded?.mustCancel == true || undo?.isUndone == true {
            flushApart()
        }

        return SendSubmissionResult(
            state: .submittedOnline(submissionId: submission.id, emailId: createdEmail.id),
            messageIdHeader: messageId,
            undoWindowExpiresAt: undoWindowExpiresAt,
            effectiveScheduledSendAt: effectiveScheduledSendAt
        )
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

    /// Cancels an Undo Send or Scheduled Send that the server holds (`MutationOutbox.requestCancel`).
    public func cancelSubmission(submissionId: String) async throws -> CancelSubmissionResult {
        try await cancelSubmission(submissionId: submissionId, isToBeSentAgain: false, hold: nil)
    }

    private func cancelSubmission(
        submissionId: String, isToBeSentAgain: Bool, hold: OutcomeHold?
    ) async throws -> CancelSubmissionResult {
        // Before the request, in case its answer is lost.
        let cancel = try await outbox.noteCancel(
            of: submissionId, emailId: try await emailId(ofSubmission: submissionId), isToBeSentAgain: isToBeSentAgain
        )
        return try await outbox.requestCancel(cancel, hold: hold) ?? .cancelPending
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
        case .accepted(let cancel):
            // The outbox goes on with it if this attempt can't finish it.
            do {
                return try await outbox.requestCancel(cancel) ?? .cancelPending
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
        (to + cc + bcc).withoutDuplicates().map(\.email)
    }

    private func emailId(ofSubmission submissionId: String) async throws -> String {
        let stored = try await database.reader.read { [accountId] db in
            try String.fetchOne(
                db,
                sql: "SELECT emailId FROM email_submissions WHERE accountId = ? AND id = ?",
                arguments: [accountId, submissionId]
            )
        }
        if let stored, !stored.isEmpty { return stored }
        let fetched = try await client.getEmailSubmissions(accountId: accountId, ids: [submissionId])
        guard let emailId = fetched.list.first?.emailId, !emailId.isEmpty else {
            throw SyncEngineError.submissionNotFound(submissionId)
        }
        return emailId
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
        return try await database.writer.write { [accountId, outbox] db -> (PendingMutationRecord, Bool) in
            var record = try MutationOutbox.insertSend(payload, hold: hold, accountId: accountId, now: now, in: db)
            var footprints: OutboxOrder.Cache = [:]
            let isBlocked = try outbox.isHaltRequested
                || OutboxOrder.unresolved(accountId: accountId, cache: &footprints, in: db)
                .contains { $0.id == record.id && $0.isBlocked }
            if !isBlocked {
                record.state = PendingMutationState.inFlight.rawValue
                record.inFlightSince = now.timeIntervalSince1970
                record.attemptId = attemptId
                record.preRequestState = try MutationOutbox.preRequestState(
                    for: .submitEmail, accountId: accountId, in: db
                )
                try record.update(db)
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
                if let createdEmailId, let payload {
                    try MutationOutbox.adoptCreatedEmail(
                        createdEmailId, of: payload, accountId: accountId, now: now, in: db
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

    /// Whether the server has decided against the email or its submission. Being asked to try later is no such
    /// decision.
    private func isDefinitePreSendRejection(_ error: any Error) -> Bool {
        guard case .setErrors = error as? JMAPError else { return false }
        return MutationOutbox.verdict(on: error) == .refused
    }
}
