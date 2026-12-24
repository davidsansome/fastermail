import Foundation
import JMAPClient
import Storage

/// Outcome of attempting to cancel a `submitEmail` mutation in the outbox.
enum SubmissionCancelPreparation: Sendable {
    case canceledQueued
    case markedCancelRequested
    /// The server has it: `cancel` is begun, for `requestCancel`.
    case accepted(cancel: PendingMutationRecord)
    case unconfirmed
    case notFoundOrFinal
}

extension MutationOutbox {
    /// Undoes a send in one write, going by what its row says: a send not yet requested is deleted and its
    /// draft given back; one that may be out is marked for the outbox to cancel; one the server accepted is
    /// marked too, and its cancel begun and returned for the caller to request at once.
    func cancelOrMarkSubmissionForCancel(
        mutationId: String, hold: OutcomeHold? = nil
    ) async throws -> SubmissionCancelPreparation {
        let date = configuration.now()
        let now = date.timeIntervalSince1970
        let attemptId = Self.registerLiveAttemptId()
        var isAttemptUsed = false
        defer { if !isAttemptUsed { Self.unregisterLiveAttemptId(attemptId) } }
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let (outcome, restored) = try await database.writer.write {
            [accountId] db -> (SubmissionCancelPreparation, String?) in
            guard let row = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND mutationType = ?",
                arguments: [accountId, mutationId, MutationType.submitEmail.rawValue]
            ), var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
                return (.notFoundOrFinal, nil)
            }

            let isUnsent: Bool
            switch row.parsedState {
            case .queued:
                isUnsent = true
            case .inFlight:
                isUnsent = payload.requestStarted != true && !payload.mustNotBeSent
            case .needsReconcile:
                isUnsent = false
            case .acked:
                guard payload.serverSubmissionId != nil else { return (.notFoundOrFinal, nil) }
                isUnsent = false
            case .failed:
                // Not canceled and not known to be unsent: say so again rather than give it back as canceled.
                if payload.isUnconfirmed == true {
                    try db.execute(
                        sql: "UPDATE pending_mutations SET attemptId = ?, updatedAt = ? WHERE accountId = ? AND id = ?",
                        arguments: [Self.unconfirmedSendMarker, now, accountId, mutationId]
                    )
                    return (.unconfirmed, nil)
                }
                if let undone = row.attemptId.flatMap(OutboxFailure.UndoOutcome.init), undone != .canceled {
                    hold?.cover(mutationId)
                    return (.notFoundOrFinal, nil)
                }
                isUnsent = true
            }

            if isUnsent {
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mutationId]
                )
                let restored = try Self.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: payload.existingServerEmailId,
                    idleDelay: idleDelay, now: now, in: db
                )
                return (.canceledQueued, restored)
            }

            payload.cancelRequested = true
            let isAccepted = row.parsedState == .acked
            if isAccepted { hold?.cover(mutationId) }
            // Due at once: the sooner it is looked up, the likelier it can still be stopped.
            try db.execute(
                sql: """
                    UPDATE pending_mutations SET state = ?, payloadJson = ?, nextAttemptAt = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    isAccepted ? PendingMutationState.needsReconcile.rawValue : row.state,
                    StorageJSON.encode(payload), now, accountId, mutationId,
                ]
            )
            // In the same write, so that no flush settles the send behind the caller's back.
            guard let submissionId = payload.serverSubmissionId else { return (.markedCancelRequested, nil) }
            guard isAccepted else {
                try Self.oweCancel(of: submissionId, for: payload, accountId: accountId, now: date, in: db)
                return (.markedCancelRequested, nil)
            }
            return (.accepted(cancel: try Self.beginCancel(
                of: submissionId, send: payload, attemptId: attemptId, accountId: accountId, now: date, in: db
            )), nil)
        }
        if case .accepted = outcome { isAttemptUsed = true }
        if let restored {
            setRetired(false, draft: restored)
        }
        return outcome
    }

    /// For an undo made before the send had a row: keeps the draft as the user left it.
    func restoreUnsentDraft(_ draft: LocalDraftRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        setWithdrawn(false, draft: draft.clientId)
        try await database.writer.write { [self, accountId] db in
            var restored = draft
            restored.updatedAt = now
            // Whatever was made before the Undo is behind it.
            restored.revision = nil
            _ = try storeDraft(restored, in: db)
            try Self.oweDraftUpload(
                accountId: accountId, localDraftId: draft.clientId, notBefore: now + idleDelay, now: now, in: db
            )
        }
    }

    /// Gives back the draft of an undone send, complete and editable, and has it uploaded unless the server
    /// holds it as `serverEmailId`. Returns its ID, for the caller to lift its retirement.
    static func restoreUndoneDraft(
        accountId: String,
        payload: SubmitEmailPayload,
        serverEmailId: String?,
        onlyThatCopy: Bool = false,
        idleDelay: TimeInterval,
        now: Double,
        in db: Database
    ) throws -> String? {
        guard let draftId = payload.localDraftId else { return nil }
        let stored = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: draftId, in: db)
        // Sends queued by earlier versions carry only the email.
        guard var draft = stored ?? payload.draft ?? payload.emailCreate.map({
            localDraft(from: $0, payload: payload, clientId: draftId, accountId: accountId)
        }) else { return nil }
        draft.identityId = payload.identityId
        draft.fromEmail = payload.identityEmail
        draft.scheduledSendAt = nil
        draft.updatedAt = now
        if let serverEmailId {
            try queueRemovalOfReplacedDrafts(
                of: draftId, alsoAt: draft.serverEmailId ?? payload.previousDraftServerEmailId,
                replacedBy: serverEmailId, accountId: accountId, now: now, in: db
            )
        }
        // `onlyThatCopy` lets the next upload replace nothing else: whether an older copy is this draft
        // is no longer known.
        draft.serverEmailId = onlyThatCopy
            ? serverEmailId
            : serverEmailId ?? draft.serverEmailId ?? payload.previousDraftServerEmailId
        try draft.save(db)
        // A copy made to be sent has no Bcc header.
        if serverEmailId == nil || (onlyThatCopy && !StorageJSON.parseAddresses(from: draft.bccJson).isEmpty) {
            try oweDraftUpload(
                accountId: accountId,
                localDraftId: draftId,
                threading: ComposeThreadingContext(
                    inReplyTo: payload.emailCreate?.inReplyTo ?? [],
                    references: payload.emailCreate?.references ?? []
                ),
                notBefore: now + idleDelay,
                now: now,
                in: db
            )
        } else {
            try forgetUploadedFiles(of: draft, in: db)
        }
        return draftId
    }

    /// An undone send whose request has had no answer: looks for it on the server and cancels it there,
    /// rather than waiting while the hold runs down. Leaves the request alone, and does nothing more once
    /// the row is no longer in flight.
    func chaseUndoneSend(mutationId: String) async {
        for _ in 0..<30 {
            // First, time for the request to arrive and be answered as usual.
            try? await Task.sleep(for: .seconds(1))
            do {
                guard let row = try await database.reader.read({ [accountId] db in
                    try PendingMutationRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND state = ?",
                        arguments: [accountId, mutationId, PendingMutationState.inFlight.rawValue]
                    )
                }), let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
                    payload.isCancelRequested
                else { return }

                var emailId = payload.existingServerEmailId
                if emailId == nil {
                    let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .email)
                    emailId = try await findServerEmail(
                        messageId: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                        sinceEmailState: snapshot.state(for: .email)
                    )?.email.id
                }
                guard let emailId else { continue }
                let submissionIds = try await client.listSubmissionIds(
                    accountId: accountId,
                    filter: .condition(EmailSubmissionFilterCondition(emailIds: [emailId]))
                )
                guard !submissionIds.isEmpty else { continue }
                let found = try await fetchSubmissionsChunked(ids: submissionIds)
                // A canceled one says nothing while another is there.
                guard let submission = found.list.first(where: { $0.undoStatus != .canceled }) ?? found.list.first
                else { continue }
                try await recordReconciledSubmission(row, submission: submission, newState: found.state)
                return
            } catch {
                continue
            }
        }
    }

    func recordUndoRefused(mutationId: String, outcome: OutboxFailure.UndoOutcome) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                try Self.refuseUndo(accountId: accountId, mutationId: mutationId, outcome: outcome, now: now, in: db)
            }
        }
    }

    static func refuseUndo(
        accountId: String, mutationId: String, outcome: OutboxFailure.UndoOutcome, now: Double, in db: Database
    ) throws {
        // A confirmed cancel may have finished the send, and given its draft back, meanwhile.
        guard try isUnresolved(accountId: accountId, mutationId: mutationId, in: db),
              let payload = try submitPayload(accountId: accountId, mutationId: mutationId, in: db),
              payload.isCancelRequested
        else { return }
        // The server has the email, so the local draft goes as it would for any send.
        if let draftId = payload.localDraftId {
            try LocalDraftRecord.delete(accountId: accountId, clientId: draftId, in: db)
        }
        try finishUndoneSend(accountId: accountId, mutationId: mutationId, outcome: outcome, now: now, in: db)
    }

    static func finishUndoneSend(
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

    private static func isUnresolved(accountId: String, mutationId: String, in db: Database) throws -> Bool {
        try String.fetchOne(
            db,
            sql: "SELECT state FROM pending_mutations WHERE accountId = ? AND id = ?",
            arguments: [accountId, mutationId]
        ).map { $0 != PendingMutationState.failed.rawValue && $0 != PendingMutationState.acked.rawValue } ?? false
    }
}
