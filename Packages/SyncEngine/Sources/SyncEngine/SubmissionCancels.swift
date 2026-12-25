import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
    /// The server has confirmed a cancel. In one write, so that the confirmation can't be lost once the
    /// submission is destroyed: records it, finishes a send waiting on it, undone or not (which then no longer
    /// holds back the restore), and queues the move back to Drafts. `unsent` is recorded as a send that failed,
    /// for one that is to go out again: it is dropped once that is stored (`makeWayForSend`). It is for `hold`
    /// to tell, and follows the email when an upload replaces it.
    /// - Parameters:
    ///   - cancel: Its row. Does nothing if a newer attempt has taken that over.
    ///   - isReported: The caller tells the user. Otherwise a send waiting on it that is not to go out again ends as
    ///     undone, so that the user hears of it.
    /// - Throws: `LocalDeferralSignal.overtaken`, with nothing written, if newer mail than `seen` has been stored.
    private func recordConfirmedCancel(
        _ cancel: PendingMutationRecord,
        submissionId: String,
        emailId: String,
        restore: Restore,
        unsent: SubmitEmailPayload?,
        isReported: Bool,
        hold: OutcomeHold?
    ) async throws -> (isCurrent: Bool, restore: PendingMutationRecord?) {
        let now = configuration.now()
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let (isCurrent, record, restored, removesOldCopy) = try await database.writer.write {
            [accountId, projector] db -> (Bool, PendingMutationRecord?, [String], Bool) in
            var restored: [String] = []
            var removesOldCopy = false
            guard let cancel = try Self.current(cancel, in: db) else { return (false, nil, [], false) }
            if case .seen(let email, let before, let state) = restore {
                guard try FetchGuard.isCurrent(since: before, responseState: state, accountId: accountId, in: db)
                else { throw LocalDeferralSignal.overtaken }
                // What is stored may still say sent, and `unsent` would be taken for settled.
                try Self.storeFetched([email], accountId: accountId, projector: projector, in: db)
            }
            try cancel.delete(db)
            try db.execute(
                sql: "UPDATE email_submissions SET undoStatus = ?, updatedAt = ? WHERE accountId = ? AND id = ?",
                arguments: [SubmissionUndoStatus.canceled.rawValue, now.timeIntervalSince1970, accountId, submissionId]
            )
            let waiting = try PendingMutationRecord.fetchAll(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state IN (?, ?)",
                arguments: [
                    accountId,
                    MutationType.submitEmail.rawValue,
                    PendingMutationState.inFlight.rawValue,
                    PendingMutationState.needsReconcile.rawValue,
                ]
            )
            for var row in waiting {
                guard var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
                      payload.serverSubmissionId == submissionId
                else { continue }
                if !isReported, unsent == nil, !payload.isCancelRequested {
                    payload.cancelRequested = true
                    row.payloadJson = StorageJSON.encode(payload)
                    try row.update(db)
                }
                guard payload.isCancelRequested else {
                    // It did go through, and its email is what is canceled.
                    removesOldCopy = try Self.finishAcceptedSend(
                        &row, payload: payload, submissionId: submissionId, emailId: emailId, state: .acked,
                        newState: nil, now: now, in: db
                    ) || removesOldCopy
                    continue
                }
                try Self.finishUndoneSend(
                    accountId: accountId, mutationId: row.id, outcome: .canceled, now: now.timeIntervalSince1970, in: db
                )
                // The server has it, about to be moved back to Drafts.
                if let draftId = try Self.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: emailId,
                    idleDelay: idleDelay, now: now.timeIntervalSince1970, in: db
                ) {
                    restored.append(draftId)
                }
            }
            let owed = StorageJSON.decode(CancelSubmissionPayload.self, from: cancel.payloadJson)
            if let unsent, owed?.isUnsentSettled != true {
                let id = "unsent-\(submissionId)"
                hold?.cover(id)
                try PendingMutationRecord(
                    accountId: accountId,
                    id: id,
                    mutationType: MutationType.submitEmail.rawValue,
                    targetId: owed?.unsentEmailId ?? emailId,
                    payloadJson: StorageJSON.encode(unsent),
                    state: .failed,
                    attemptId: Self.unreportedFailureMarker,
                    createdAt: now.timeIntervalSince1970,
                    updatedAt: now.timeIntervalSince1970
                ).save(db)
            }
            var patch: PatchObject
            var moved: (newState: String?, sentAfter: Int64)?
            switch restore {
            case .seen: return (true, nil, restored, removesOldCopy)
            case .move(let move): patch = move
            case .moved(let move, let newState, let sentAfter): (patch, moved) = (move, (newState, sentAfter))
            }
            // It stays where the user has put it meanwhile.
            if try Self.isBeingTakenAway(emailId, accountId: accountId, in: db),
               let drafts = try Self.mailboxId(accountId: accountId, role: Self.draftsRole, in: db) {
                patch = PatchObject(patch.patches.filter { $0.key != JSONPointer.patchPath("mailboxIds", drafts) })
            }
            var (record, affectedThreads) = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: [emailId],
                patch: patch,
                dependsOnClientId: nil,
                now: now,
                in: db
            )
            if let moved {
                try Self.ack(&record, newState: moved.newState, now: now.timeIntervalSince1970, in: db)
                record.sentAfter = moved.sentAfter
            } else {
                // The caller sends it itself, right after this.
                record.sentAfter = try Self.lastAckedOrder(accountId: accountId, in: db)
            }
            try record.update(db)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return (true, record, restored, removesOldCopy)
        }
        restored.forEach { setRetired(false, draft: $0) }
        if removesOldCopy {
            isFlushRequested = true
        }
        return (isCurrent, record)
    }

    /// How a canceled email gets back to Drafts.
    private enum Restore {
        /// To be sent.
        case move(PatchObject)
        /// The server has made the move, which gave `newState`.
        case moved(PatchObject, newState: String?, sentAfter: Int64)
        /// The server has it there already, as fetched at `state` once `before` had been synced.
        case seen(EmailRecord, before: String?, state: String)
    }

    // MARK: - Canceling a Submission

    private static func cancelId(_ submissionId: String) -> String { "cancel-\(submissionId)" }

    private static func makeCancel(
        of submissionId: String, isToBeSentAgain: Bool = false, hasBeenAsked: Bool = false,
        send: SubmitEmailPayload? = nil, accountId: String, now: Date, in db: Database
    ) throws -> PendingMutationRecord {
        let stored = try EmailSubmissionRecord.fetchOne(
            db,
            sql: "SELECT * FROM email_submissions WHERE accountId = ? AND id = ?",
            arguments: [accountId, submissionId]
        )
        let isUndoSend = if case .undoSend = send?.sendMode { true } else { stored?.isUndoSendHold == true }
        return PendingMutationRecord(
            accountId: accountId,
            id: cancelId(submissionId),
            mutationType: MutationType.cancelSubmission.rawValue,
            targetId: submissionId,
            payloadJson: StorageJSON.encode(CancelSubmissionPayload(
                submissionId: submissionId, isToBeSentAgain: isToBeSentAgain,
                unsentEmailId: stored.flatMap { $0.emailId.isEmpty ? nil : $0.emailId }, isUndoSend: isUndoSend,
                hasBeenAsked: hasBeenAsked
            )),
            state: .needsReconcile,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
    }

    private static func unresolvedCancel(
        of submissionId: String, accountId: String, in db: Database
    ) throws -> PendingMutationRecord? {
        try PendingMutationRecord.fetchOne(
            db,
            sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND state IN (?, ?)",
            arguments: [
                accountId, cancelId(submissionId), PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        )
    }

    /// Takes over from any earlier attempt, which then does nothing more.
    static func beginCancel(
        of submissionId: String, isToBeSentAgain: Bool = false, send: SubmitEmailPayload? = nil, attemptId: String,
        accountId: String, now: Date, in db: Database
    ) throws -> PendingMutationRecord {
        let earlier = try unresolvedCancel(of: submissionId, accountId: accountId, in: db)
            .flatMap { StorageJSON.decode(CancelSubmissionPayload.self, from: $0.payloadJson) }
        var row = try makeCancel(
            of: submissionId, isToBeSentAgain: isToBeSentAgain, hasBeenAsked: earlier?.hasBeenAsked ?? false, send: send,
            accountId: accountId, now: now, in: db
        )
        row.state = PendingMutationState.inFlight.rawValue
        row.inFlightSince = now.timeIntervalSince1970
        row.attemptId = attemptId
        try row.save(db)
        return row
    }

    /// Has the outbox cancel the submission of `send`, which the user has undone, unless that is under way.
    static func oweCancel(
        of submissionId: String, for send: SubmitEmailPayload, accountId: String, now: Date, in db: Database
    ) throws {
        guard try unresolvedCancel(of: submissionId, accountId: accountId, in: db) == nil else { return }
        try makeCancel(of: submissionId, send: send, accountId: accountId, now: now, in: db).save(db)
    }

    func oweCancel(of submissionId: String, for row: PendingMutationRecord) async throws {
        let now = configuration.now()
        try await database.writer.write { [accountId] db in
            guard let current = try Self.current(row, in: db),
                  let send = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
            else { return }
            try Self.oweCancel(of: submissionId, for: send, accountId: accountId, now: now, in: db)
        }
        isCancelNew = true
        isFlushRequested = true
    }

    /// Whether the app's own cancel of `submissionId`, the submission of `send`, is still to be finished. Notes that
    /// on `send`, which then waits for it.
    func isLeftToCancel(_ send: PendingMutationRecord, submissionId: String) async throws -> Bool {
        let now = configuration.now()
        return try await database.writer.write { [accountId] db in
            guard try Self.unresolvedCancel(of: submissionId, accountId: accountId, in: db) != nil,
                  let send = try Self.current(send, in: db),
                  let payload = StorageJSON.decode(SubmitEmailPayload.self, from: send.payloadJson)
            else { return false }
            if payload.serverSubmissionId != submissionId {
                try Self.note(on: send, payload, now: now, in: db) { $0.serverSubmissionId = submissionId }
            }
            return true
        }
    }

    /// Asks the server to cancel, while the caller waits. If it can't be told what came of it, the next flush looks
    /// that up.
    /// - Returns: `nil` if that has been left to the outbox, or to a newer attempt.
    func requestCancel(_ cancel: PendingMutationRecord, hold: OutcomeHold? = nil) async throws -> CancelSubmissionResult? {
        defer { cancel.attemptId.map(Self.unregisterLiveAttemptId) }
        do {
            return try await carryOut(cancel, isAsked: true, hold: hold)
        } catch {
            let now = configuration.now().timeIntervalSince1970
            try? await Self.runUninterruptible { [database] in
                try await database.writer.write { db in
                    guard var current = try Self.current(cancel, in: db) else { return }
                    current.state = PendingMutationState.needsReconcile.rawValue
                    current.inFlightSince = nil
                    current.updatedAt = now
                    try current.update(db)
                }
            }
            throw error
        }
    }

    private enum Standing {
        case pending, final, gone
        case canceled(emailId: String)
        /// It was pending right before.
        case canceledNow(emailId: String)

        init(_ submission: EmailSubmission?) {
            switch submission?.undoStatus {
            case nil where submission == nil: self = .gone
            case .canceled: self = .canceled(emailId: submission?.emailId ?? "")
            case .final: self = .final
            default: self = .pending
            }
        }
    }

    /// Everything a cancel does, from the request to the email back in Drafts and the sends waiting on it settled.
    /// Asks the server only if a caller waits, or the user has undone the send; a plain cancel that failed has been
    /// told as failed. The email is moved without a look at it only if the submission was still pending a moment
    /// ago, and this is the first attempt. Does nothing more once a newer attempt has taken `cancel` over.
    func carryOut(
        _ cancel: PendingMutationRecord, isAsked: Bool = false, hold: OutcomeHold? = nil
    ) async throws -> CancelSubmissionResult? {
        guard let payload = StorageJSON.decode(CancelSubmissionPayload.self, from: cancel.payloadJson) else {
            try await deleteMutationRow(cancel)
            return nil
        }
        let submissionId = payload.submissionId
        let now = configuration.now().timeIntervalSince1970
        let (isCurrent, undone, drafts, sent, scheduled) = try await database.writer.write { [accountId] db in
            func mailbox(_ role: String) throws -> String? {
                try Self.mailboxId(accountId: accountId, role: role, in: db)
            }
            var current = try Self.current(cancel, in: db)
            let undone = try Self.undoneSends(of: submissionId, accountId: accountId, in: db)
            if isAsked || !undone.isEmpty, !payload.hasBeenAsked,
               var asked = current.flatMap({ StorageJSON.decode(CancelSubmissionPayload.self, from: $0.payloadJson) }) {
                asked.hasBeenAsked = true
                current?.payloadJson = StorageJSON.encode(asked)
                current?.updatedAt = now
                try current?.update(db)
            }
            return (
                current != nil,
                undone,
                try mailbox(StorageConstants.MailboxRole.drafts),
                try mailbox(StorageConstants.MailboxRole.sent),
                try mailbox(StorageConstants.MailboxRole.scheduled)
            )
        }
        guard isCurrent else { return nil }
        guard let drafts else {
            try await endCancel(cancel, undoOutcome: .cancelFailed)
            throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.drafts)
        }

        let standing: Standing
        if isAsked || !undone.isEmpty {
            do {
                standing = try await askToCancel(submissionId)
            } catch where !undone.isEmpty && Self.verdict(on: error) == .refused {
                // Asking again would get the same answer.
                try await endCancel(cancel, undoOutcome: .cancelFailed)
                return nil
            }
        } else {
            standing = Standing(try await submission(submissionId))
        }

        let emailId: String
        switch standing {
        case .pending:
            try await endCancel(cancel)
            return nil
        case .final:
            try await endCancel(cancel, undoOutcome: .alreadySent)
            return .alreadySent
        case .gone:
            return try await settleOvertakenCancel(cancel, submissionId: submissionId, undone: undone)
        case .canceled(let id), .canceledNow(let id):
            emailId = id
        }

        let patch = Self.restorePatch(drafts: drafts, sent: sent, scheduled: scheduled)
        // If it doesn't get as far as being sent again, the user has to hear that it won't go out.
        let unsent = payload.isToBeSentAgain ? Self.unsentAgain(emailId: emailId, drafts: drafts, sent: sent) : nil

        if case .canceledNow = standing, !payload.hasBeenAsked {
            // Durable before the submission, the only other proof of the cancel, is destroyed.
            let recorded = try await recordConfirmedCancel(
                cancel, submissionId: submissionId, emailId: emailId, restore: .move(patch), unsent: unsent,
                isReported: isAsked, hold: hold
            )
            guard recorded.isCurrent else { return nil }
            if let restore = recorded.restore {
                // Failing that, the outbox sends it.
                try? await moveAndDestroy(restore, emailId: emailId, submissionId: submissionId)
            }
            return .canceled(restoredEmailId: emailId)
        }

        // What is stored may be from the middle of a sync, so this goes by what the server says now.
        var wasMoved = false
        for _ in 0..<5 {
            let (isCurrent, sentAfter, before) = try await database.reader.read { [accountId] db in
                (
                    try Self.current(cancel, in: db) != nil, try Self.lastAckedOrder(accountId: accountId, in: db),
                    try FetchGuard.stateToken(accountId: accountId, in: db)
                )
            }
            guard isCurrent else { return nil }

            // The email first: sending it again changes it, which `ifInState` then notices.
            let check = try await client.getEmails(
                accountId: accountId, ids: [emailId], properties: SyncEmailProperties.metadata
            )
            let submissionIds = try await client.listSubmissionIds(
                accountId: accountId,
                filter: .condition(EmailSubmissionFilterCondition(emailIds: [emailId]))
            )
            let submissions = try await fetchSubmissionsChunked(ids: Array(Set(submissionIds).union([submissionId]))).list
            guard let email = check.list.first,
                  submissions.contains(where: { $0.id == submissionId }),
                  submissions.allSatisfy({ $0.undoStatus == .canceled })
            else { return try await settleOvertakenCancel(cancel, submissionId: submissionId, undone: undone) }
            let isDraft = email.keywords?[EmailKeyword.draft] == true
            func isIn(_ mailboxId: String?) -> Bool { mailboxId.map { email.mailboxIds?[$0] == true } ?? false }
            // Once seen in Drafts, whatever has moved it since wasn't waiting for this.
            let isLeft = !wasMoved && (isDraft ? isIn(scheduled) : isIn(sent) && payload.isUndoSend)
            // Moved, by an earlier try whose answer was lost, or by another client.
            let isMoved = isDraft && isIn(drafts) && !isIn(scheduled)
            guard isLeft || isMoved else {
                return try await settleOvertakenCancel(cancel, submissionId: submissionId, undone: undone)
            }

            let restore: Restore
            if isMoved {
                wasMoved = true
                let record = SyncRecordMapper.emailRecord(from: email, accountId: accountId, bodyFetched: false)
                restore = .seen(record, before: before, state: check.state)
            } else {
                do {
                    let response = try await client.setEmails(
                        accountId: accountId, ifInState: check.state, update: [emailId: patch]
                    )
                    try response.throwIfAnyErrors()
                    restore = .moved(patch, newState: response.newState, sentAfter: sentAfter)
                } catch JMAPError.methodError(let error) where error.type == .stateMismatch {
                    continue
                }
            }
            let recorded: (isCurrent: Bool, restore: PendingMutationRecord?)
            do {
                recorded = try await Self.runUninterruptible { [self] in
                    try await recordConfirmedCancel(
                        cancel, submissionId: submissionId, emailId: emailId, restore: restore, unsent: unsent,
                        isReported: isAsked, hold: hold
                    )
                }
            } catch LocalDeferralSignal.overtaken {
                continue
            }
            guard recorded.isCurrent else { return nil }
            // Nobody needs it any more, and the server forgets it by itself in time.
            _ = try? await client.setEmailSubmissions(accountId: accountId, destroy: [submissionId])
            return .canceled(restoredEmailId: emailId)
        }
        throw LocalDeferralSignal.overtaken
    }

    private func submission(_ id: String) async throws -> EmailSubmission? {
        try await client.getEmailSubmissions(accountId: accountId, ids: [id]).list.first
    }

    /// Asks the server to cancel, and what the submission was right before. Without a proper answer, asks how it
    /// stands; throws if that can't be told either, or it is still pending.
    private func askToCancel(_ submissionId: String) async throws -> Standing {
        let refusal: any Error
        do {
            var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.submission])
            let getId = try builder.add(
                method: "EmailSubmission/get", arguments: GetRequest(accountId: accountId, ids: [submissionId])
            )
            let setId = try builder.add(
                method: "EmailSubmission/set",
                arguments: EmailSubmissionSetRequest(
                    accountId: accountId, update: [submissionId: .cancelEmailSubmission()]
                )
            )
            let response = try await client.execute(builder.build())
            let answer: SetResponse<EmailSubmission> = try response.decodeResponse(
                SetResponse<EmailSubmission>.self, forCallId: setId, expectedMethod: "EmailSubmission/set"
            )
            let before: GetResponse<EmailSubmission> = try response.decodeResponse(
                GetResponse<EmailSubmission>.self, forCallId: getId, expectedMethod: "EmailSubmission/get"
            )
            if let error = answer.notUpdated?[submissionId] {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [submissionId: error], notDestroyed: [:])
            }
            switch Standing(before.list.first) {
            case .pending: return .canceledNow(emailId: before.list.first?.emailId ?? "")
            case .final: return .final
            default: break
            }
            refusal = JMAPError.codingError("The submission was not pending")
        } catch {
            if Self.isCannotUnsend(error) { return .final }
            refusal = error
        }
        guard let standing = try? Standing(await submission(submissionId)) else { throw refusal }
        if case .pending = standing { throw refusal }
        return standing
    }

    private static func isCannotUnsend(_ error: any Error) -> Bool {
        switch error as? JMAPError {
        case .methodError(let error): error.type == .cannotUnsend
        case .setErrors(_, let notUpdated, _): notUpdated.values.contains { $0.type == .cannotUnsend }
        default: false
        }
    }

    /// Moves the email to Drafts and destroys the canceled submission.
    private func moveAndDestroy(
        _ restore: PendingMutationRecord, emailId: String, submissionId: String
    ) async throws {
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        _ = try builder.add(
            method: "EmailSubmission/set",
            arguments: EmailSubmissionSetRequest(accountId: accountId, destroy: [submissionId])
        )
        // Not ahead of an earlier queued change to the same email: the outbox sends both in order.
        var moveId: String?
        if let patch = StorageJSON.decode(EmailPatchPayload.self, from: restore.payloadJson)?.patches,
           try await !isBlocked(restore.id) {
            moveId = try builder.add(
                method: "Email/set",
                arguments: SetRequest<EmailCreate>(accountId: accountId, update: [emailId: PatchObject(patch)])
            )
        }
        let response = try await client.execute(builder.build())
        var newState: String?
        if let moveId {
            let answer: SetResponse<Email> = try response.decodeResponse(
                SetResponse<Email>.self, forCallId: moveId, expectedMethod: "Email/set"
            )
            try answer.throwIfAnyErrors()
            newState = answer.newState
        }
        let now = configuration.now().timeIntervalSince1970
        let isMoved = moveId != nil
        try await database.writer.write { [accountId, newState] db in
            try Self.deleteSubmission(submissionId, accountId: accountId, in: db)
            // The outbox may have taken it up meanwhile; a failed one stays failed.
            guard isMoved, var current = try PendingMutationRecord.fetchOne(
                db,
                sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND id = ? AND state IN (?, ?, ?)",
                arguments: [
                    accountId, restore.id, PendingMutationState.queued.rawValue, PendingMutationState.inFlight.rawValue,
                    PendingMutationState.needsReconcile.rawValue,
                ]
            ) else { return }
            try Self.ack(&current, newState: newState, now: now, in: db)
            current.sentAfter = restore.sentAfter
            try current.update(db)
        }
    }

    private static func deleteSubmission(_ id: String, accountId: String, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?", arguments: [accountId, id]
        )
    }

    /// The unresolved sends the user has undone whose submission is `submissionId`.
    private static func undoneSends(of submissionId: String, accountId: String, in db: Database) throws -> [String] {
        try unresolvedSends(accountId: accountId, in: db)
            .filter { $0.payload.isCancelRequested && $0.payload.serverSubmissionId == submissionId }.map(\.row.id)
    }

    /// Nothing is left to cancel, or it can't be. Undone sends waiting on it end with `undoOutcome`.
    private func endCancel(_ cancel: PendingMutationRecord, undoOutcome: OutboxFailure.UndoOutcome? = nil) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard let current = try Self.current(cancel, in: db) else { return }
                if let undoOutcome, let submissionId = current.targetId {
                    for id in try Self.undoneSends(of: submissionId, accountId: accountId, in: db) {
                        try Self.refuseUndo(
                            accountId: accountId, mutationId: id, outcome: undoOutcome, now: now, in: db
                        )
                    }
                }
                try current.delete(db)
            }
        }
    }

    /// The submission is gone, or something has become of its email since it was canceled, which is left as it is.
    private func settleOvertakenCancel(
        _ cancel: PendingMutationRecord, submissionId: String, undone: [String]
    ) async throws -> CancelSubmissionResult? {
        var result: CancelSubmissionResult?
        for mutationId in undone {
            guard try await database.reader.read({ try Self.current(cancel, in: $0) }) != nil else { return nil }
            result = try await settleVanishedSubmission(mutationId: mutationId)
        }
        let isCurrent = try await database.writer.write { [accountId] db in
            guard let current = try Self.current(cancel, in: db) else { return false }
            try Self.deleteSubmission(submissionId, accountId: accountId, in: db)
            return try current.delete(db)
        }
        return isCurrent ? result ?? .noLongerScheduled : nil
    }

    /// Moves a canceled send back to Drafts.
    static func restorePatch(drafts: String, sent: String?, scheduled: String?) -> PatchObject {
        var patch = PatchObject()
        for mailboxId in [sent, scheduled].compactMap(\.self) {
            patch.setMailbox(mailboxId, included: false)
        }
        patch.setMailbox(drafts, included: true)
        patch.setKeyword(EmailKeyword.draft, present: true)
        return patch
    }

    /// The mailboxes a send waits in, out of which a cancel takes it.
    private static func sendingMailboxIds(accountId: String, in db: Database) throws -> Set<String> {
        try discardMailboxIds(
            accountId: accountId, roles: [StorageConstants.MailboxRole.scheduled, StorageConstants.MailboxRole.sent], in: db
        )
    }

    private static func takes(_ patch: [String: JSONValue], outOf mailboxIds: Set<String>) -> Bool {
        mailboxIds.contains { patch[JSONPointer.patchPath("mailboxIds", $0)] == .null }
    }

    /// For a change by the user. A cancel still to be finished may have moved its email to Drafts already, unknown
    /// to the phone, or do so before this is sent. An email the user takes away then has to leave Drafts too.
    static func keepingOutOfDrafts(
        _ patch: PatchObject, _ emailIds: [String], accountId: String, in db: Database
    ) throws -> [(patch: PatchObject, emailIds: [String])] {
        guard try takes(patch.patches, outOf: sendingMailboxIds(accountId: accountId, in: db)),
              let drafts = try mailboxId(accountId: accountId, role: draftsRole, in: db),
              patch.patches[JSONPointer.patchPath("mailboxIds", drafts)] == nil
        else { return [(patch, emailIds)] }
        let resolved = try resolveMappedIds(accountId: accountId, entityType: .email, ids: emailIds, in: db)
        let canceled = try String.fetchSet(
            db,
            sql: """
                SELECT json_extract(payloadJson, '$.unsentEmailId') FROM pending_mutations
                WHERE state IN (?, ?) AND \(cancelsOfEmails)
            """,
            arguments: [
                PendingMutationState.inFlight.rawValue, PendingMutationState.needsReconcile.rawValue, accountId,
                StorageJSON.encode(resolved),
            ]
        )
        guard !canceled.isEmpty else { return [(patch, emailIds)] }
        var away = patch
        away.setMailbox(drafts, included: false)
        let isCanceled = resolved.map(canceled.contains)
        return [
            (away, zip(emailIds, isCanceled).filter(\.1).map(\.0)),
            (patch, zip(emailIds, isCanceled).filter { !$0.1 }.map(\.0)),
        ]
    }

    /// Whether a change by the user that is still to be sent takes the email out of where its send left it.
    private static func isBeingTakenAway(_ emailId: String, accountId: String, in db: Database) throws -> Bool {
        let mailboxIds = try sendingMailboxIds(accountId: accountId, in: db)
        return try String.fetchAll(
            db,
            sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state IN (?, ?, ?)",
            arguments: [
                accountId, MutationType.emailPatch.rawValue, PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue, PendingMutationState.needsReconcile.rawValue,
            ]
        ).contains { json in
            guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: json),
                  takes(payload.patches, outOf: mailboxIds)
            else { return false }
            return try resolveMappedIds(
                accountId: accountId, entityType: .email, ids: payload.emailIds, in: db
            ).contains(emailId)
        }
    }

    /// Records a send canceled to go out again, should it get no further.
    static func unsentAgain(emailId: String, drafts: String, sent: String?) -> SubmitEmailPayload {
        SubmitEmailPayload(
            emailCreationId: makeClientId(prefix: "send"), existingServerEmailId: emailId,
            identityId: "", identityEmail: "", rcptTo: [], messageIdHeader: "", sendMode: .immediate,
            draftsMailboxId: drafts, sentMailboxId: sent ?? ""
        )
    }

    /// Call before `requestCancel`. Also notes which send of this app made the submission, if that still waits to
    /// hear how it went: once the submission is gone, a lookup would find only a draft, as if it had never been
    /// sent, and send it again.
    func noteCancel(of submissionId: String, emailId: String, isToBeSentAgain: Bool) async throws -> PendingMutationRecord {
        let (hasSends, header, envelopeJson) = try await database.reader.read { [accountId] db in
            (
                try !Self.unresolvedSends(accountId: accountId, in: db).isEmpty,
                try String.fetchOne(
                    db,
                    sql: "SELECT messageIdHeader FROM emails WHERE accountId = ? AND id = ?",
                    arguments: [accountId, emailId]
                ),
                try String.fetchOne(
                    db,
                    sql: "SELECT envelopeJson FROM email_submissions WHERE accountId = ? AND id = ?",
                    arguments: [accountId, submissionId]
                )
            )
        }
        var messageId = header.flatMap { $0.isEmpty ? nil : $0 }
        if hasSends, messageId == nil {
            messageId = try await fetchEmailsChunked(
                ids: [emailId], properties: [EmailProperty.id, EmailProperty.messageId]
            ).list.first?.messageId?.first.map(SyncRecordMapper.normalizeMessageID)
        }
        var recipients: Set<String>?
        if hasSends, messageId == nil {
            var envelope = envelopeJson.flatMap {
                try? JMAPCoding.makeDecoder().decode(Envelope.self, from: Data($0.utf8))
            }
            if envelope == nil {
                envelope = try await fetchSubmissionsChunked(ids: [submissionId]).list.first?.envelope
            }
            recipients = envelope.map { Set($0.rcptTo.map { MailAddress.key($0.email) }) }
        }

        let now = configuration.now()
        let attemptId = Self.registerLiveAttemptId()
        return try await database.writer.write { [accountId, messageId, recipients] db in
            let cancel = try Self.beginCancel(
                of: submissionId, isToBeSentAgain: isToBeSentAgain, attemptId: attemptId, accountId: accountId, now: now,
                in: db
            )
            let sends = try Self.unresolvedSends(accountId: accountId, in: db)
            // Every send makes an email of its own, with its own Message-ID.
            let its = sends.filter { _, payload in
                payload.serverSubmissionId == submissionId || payload.existingServerEmailId == emailId
                    || messageId.map {
                        SyncRecordMapper.normalizeMessageID(payload.messageIdHeader).caseInsensitiveCompare($0) == .orderedSame
                    } == true
            }
            for (row, payload) in its where payload.serverSubmissionId == nil {
                try Self.note(on: row, payload, now: now, in: db) { $0.serverSubmissionId = submissionId }
            }
            // With the email gone, only the recipients say whose it may be. That is no proof.
            guard its.isEmpty, messageId == nil else { return cancel }
            for (row, payload) in sends where payload.serverSubmissionId == nil && payload.requestStarted == true
                && payload.sendMode != .immediate
                && (recipients == nil || recipients == Set(payload.rcptTo.map(MailAddress.key))) {
                try Self.note(on: row, payload, now: now, in: db) { $0.mayHaveHadSubmission = true }
            }
            return cancel
        }
    }
}
