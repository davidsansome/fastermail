import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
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
            let record = try Self.insertSend(
                payload, nextAttemptAt: nextAttemptAt, hold: hold, accountId: accountId, now: now, in: db
            )
            guard undo?.record(mutationId: record.id) != false else { throw SendUndoneError() }
            return record
        }
    }

    /// Queues a send, in place of the uploads of its draft.
    static func insertSend(
        _ payload: SubmitEmailPayload, nextAttemptAt: Date? = nil, hold: OutcomeHold?, accountId: String, now: Date,
        in db: Database
    ) throws -> PendingMutationRecord {
        if let localDraftId = payload.localDraftId {
            try makeWayForSend(accountId: accountId, localDraftId: localDraftId, instead: hold?.rowIds ?? [], in: db)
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

    static func leaveToLookup(_ row: inout PendingMutationRecord, now: Double, in db: Database) throws {
        row.state = PendingMutationState.needsReconcile.rawValue
        row.inFlightSince = nil
        row.updatedAt = now
        try row.update(db)
    }

    /// Notes the server's ID for what was created as `clientId`.
    static func remember(
        _ type: IDMappingEntityType, _ serverId: String, as clientId: String, accountId: String, now: Double,
        in db: Database
    ) throws {
        try IDMappingRecord(
            accountId: accountId, entityType: type.rawValue, clientId: clientId, serverId: serverId, createdAt: now
        ).save(db)
    }

    /// A lookup, or the server's answer, showed the send never happened: queue it again, or drop it if the user has undone it.
    func requeueUnsentSubmit(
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
                    try Self.adoptCreatedEmail(serverEmailId, of: payload, accountId: accountId, now: now, in: db)
                    payload = payload.reusingServerEmail(serverEmailId)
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

    /// Whether the server has said that it didn't make the change, but may later.
    static func isPutOff(by error: any Error) -> Bool {
        guard case .setErrors = error as? JMAPError else { return false }
        return verdict(on: error) == .unjudged
    }

    /// For a send that `error` shows was not made, but may be later. It is retried, and given up, as after server
    /// trouble, but with nothing to look up, which could leave it unconfirmed.
    func retryUnmadeSend(
        _ row: PendingMutationRecord,
        after error: any Error,
        createdEmailId: String? = nil,
        change: @escaping @Sendable (inout SubmitEmailPayload) -> Void = { _ in }
    ) async -> ExecutionOutcome {
        await handleTransientOrUncertainError(
            message: String(describing: error),
            retryAfter: Self.retryAfter(of: error),
            countsTowardLimit: Self.isPutOff(by: error) || Self.verdict(on: error) == .serverTrouble,
            row: row,
            type: .submitEmail
        ) { [accountId] payload, now, db in
            payload.requestStarted = nil
            change(&payload)
            if let createdEmailId {
                try Self.adoptCreatedEmail(createdEmailId, of: payload, accountId: accountId, now: now, in: db)
                payload = payload.reusingServerEmail(createdEmailId)
            }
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
                guard Self.verdict(on: error) != .refused else { return .unverified }
                _ = await retryUnmadeSend(row, after: error, createdEmailId: createdEmailId) {
                    $0.refusedIdentityId = $0.identityId
                }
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
    func dropUndoneSend(_ row: PendingMutationRecord) async {
        await markFailedShielded(row, error: "Undone before it was sent")
    }

    func recordReconciledEmailAlreadySubmitted(
        _ row: PendingMutationRecord,
        serverEmailId: String?,
        newState: String?
    ) async throws {
        let now = configuration.now()
        try await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      let payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return }
                _ = try Self.finishAcceptedSend(
                    &current, payload: payload, submissionId: nil, emailId: serverEmailId,
                    state: payload.isCancelRequested ? .failed : .acked, newState: newState, now: now, in: db
                )
            }
        }
    }

    func executeSubmitEmail(_ row: PendingMutationRecord) async throws {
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

        let hold: SubmitRequest.Hold
        switch payload.sendMode {
        case .immediate:
            hold = .none
        case .undoSend(let undoDeadline, _):
            let releaseAt = payload.sendMode.releaseAt ?? undoDeadline
            let remaining = Int(ceil(releaseAt.timeIntervalSince(now)))
            if remaining <= 0 {
                // Undo window already elapsed while offline/held and was not canceled -> send immediately.
                hold = .none
            } else if maxDelayedSend > 0 {
                hold = .seconds(min(remaining, maxDelayedSend))
            } else {
                // Server does not support FUTURERELEASE: hold locally until the release time.
                throw LocalDeferralSignal.holdUntil(releaseAt)
            }
        case .scheduled(let targetDate):
            if targetDate <= now {
                hold = .none
            } else if maxDelayedSend > 0 {
                hold = .until(min(targetDate, now.addingTimeInterval(TimeInterval(maxDelayedSend))))
            } else {
                throw SyncEngineError.delayedSendNotSupported
            }
        }
        let submit = try SubmitRequest(payload, hold: hold, accountId: accountId)

        // The last chance to honor an undo: nothing is sent once one has reached the row.
        switch try await beginSubmitRequest(row) {
        case .begun: break
        case .submitted: return
        case .undone:
            await dropUndoneSend(row)
            return
        }

        let answer = try submit.answer(in: try await client.execute(submit.request), now: now)
        let submission: EmailSubmission
        do {
            submission = try answer.submission.get()
        } catch {
            // The email exists on the server but was not submitted: reuse it instead of creating another.
            if let createdEmail = answer.createdEmail {
                try await recordCreatedDraft(row: row, serverEmailId: createdEmail.id)
            }
            throw error
        }
        try await recordReconciledSubmission(row, submission: submission, newState: answer.submissionState)
    }

    private func recordCreatedDraft(row: PendingMutationRecord, serverEmailId: String) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      let payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return }
                try Self.adoptCreatedEmail(serverEmailId, of: payload, accountId: accountId, now: now, in: db)
                current.payloadJson = StorageJSON.encode(payload.reusingServerEmail(serverEmailId))
                current.updatedAt = now
                try current.update(db)
            }
        }
    }

    /// The email of a send was created but not submitted: from now on it is the server copy of the draft.
    static func adoptCreatedEmail(
        _ emailId: String, of payload: SubmitEmailPayload, accountId: String, now: Double, in db: Database
    ) throws {
        try queueRemovalOfReplacedDrafts(
            of: payload.localDraftId, alsoAt: payload.previousDraftServerEmailId, replacedBy: emailId,
            accountId: accountId, now: now, in: db
        )
        try db.execute(
            sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
            arguments: [emailId, now, accountId, payload.localDraftId]
        )
    }

    func recordReconciledSubmission(
        _ row: PendingMutationRecord, submission: EmailSubmission, newState: String?
    ) async throws {
        let now = configuration.now()
        let recorded = try await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                try Self.recordAcceptedSend(of: row, as: submission, newState: newState, now: now, in: db)
            }
        }
        if let recorded { followUp(recorded) }
    }

    /// What recording an accepted send has left the outbox to do.
    struct AcceptedSend: Sendable {
        /// The user has undone it, and the server may still hold it.
        let mustCancel: Bool
        /// The removal of an old copy of the draft was queued.
        let removesOldCopy: Bool
    }

    /// Records that the server has accepted the send `attempted`, however that was found out. A direct send calls
    /// this too, in the write that stores its email.
    /// - Returns: `nil`, with nothing recorded, if an undo or a lookup has finished the row. Otherwise to be passed
    ///   to `followUp` after the write.
    static func recordAcceptedSend(
        of attempted: PendingMutationRecord, as submission: EmailSubmission, newState: String?, now: Date, in db: Database
    ) throws -> AcceptedSend? {
        // That the server has it holds for this attempt whether or not a lookup got here first. Not
        // so once an undo has finished the row.
        guard var current = try current(attempted, orIn: [.needsReconcile], in: db),
              let payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
        else { return nil }
        let accountId = current.accountId
        try SyncRecordMapper.submissionRecord(from: submission, accountId: accountId, now: now).save(db)
        let isUndone = payload.isCancelRequested
        // Also when already canceled: the email may still need moving back to Drafts.
        let mustCancel = isUndone && submission.undoStatus != .final
        let removes = try finishAcceptedSend(
            &current, payload: payload, submissionId: submission.id,
            emailId: submission.emailId.flatMap { $0.isEmpty ? nil : $0 } ?? payload.existingServerEmailId,
            state: mustCancel ? .needsReconcile : isUndone ? .failed : .acked,
            newState: newState, now: now, in: db
        )
        if mustCancel {
            try oweCancel(of: submission.id, for: payload, accountId: accountId, now: now, in: db)
        }
        return AcceptedSend(mustCancel: mustCancel, removesOldCopy: removes)
    }

    func followUp(_ recorded: AcceptedSend) {
        if recorded.removesOldCopy || recorded.mustCancel {
            isFlushRequested = true
        }
        if recorded.mustCancel {
            isCancelNew = true
        }
    }

    /// The server has accepted the send of `current`.
    /// - Parameters:
    ///   - submissionId: `nil` if only the email shows that it did.
    ///   - state: What that makes of it: sent, too late to undo, or still to be canceled.
    /// - Returns: whether the removal of an old copy of the draft was queued.
    static func finishAcceptedSend(
        _ current: inout PendingMutationRecord,
        payload: SubmitEmailPayload,
        submissionId: String?,
        emailId: String?,
        state: PendingMutationState,
        newState: String?,
        now: Date,
        in db: Database
    ) throws -> Bool {
        let accountId = current.accountId
        let now = now.timeIntervalSince1970
        var payload = payload
        if let submissionId {
            payload.serverSubmissionId = submissionId
            try remember(
                .emailSubmission, submissionId, as: payload.emailCreationId, accountId: accountId, now: now, in: db
            )
        }
        if let emailId {
            try remember(.email, emailId, as: payload.emailCreationId, accountId: accountId, now: now, in: db)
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
                try LocalDraftRecord.delete(accountId: accountId, clientId: localDraftId, in: db)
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
}
