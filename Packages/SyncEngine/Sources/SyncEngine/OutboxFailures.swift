import Foundation
import JMAPClient
import Storage
import Synchronization

extension MutationOutbox {
    func recordReconcileTransientFailure(
        row: PendingMutationRecord,
        message: String,
        retryAfter: TimeInterval?,
        countsTowardLimit: Bool
    ) async -> Bool {
        let now = configuration.now().timeIntervalSince1970
        let nextRetryCount = row.retryCount + (countsTowardLimit ? 1 : 0)

        // A send is only given up once a lookup shows it never went out (see `resendOrGiveUp`), and a cancel never.
        let isLookedUpForever = [MutationType.submitEmail, .cancelSubmission].map(\.rawValue).contains(row.mutationType)
        if countsTowardLimit, isOutOfRetries(retryCount: nextRetryCount, createdAt: row.createdAt),
           !isLookedUpForever, await !mayOweRemoval(row) {
            await markFailedShielded(row, error: "Reconcile exceeded max retries: \(message)")
            return true
        }

        let delay = retryDelay(retryCount: nextRetryCount, retryAfter: retryAfter, countsTowardLimit: countsTowardLimit)

        try? await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db) else { return }
                current.retryCount = nextRetryCount
                current.nextAttemptAt = now + delay
                current.lastError = message
                current.updatedAt = now
                try current.update(db)
            }
        }
        return false
    }

    private static let giveUpAge: TimeInterval = 24 * 60 * 60
    private static let giveUpBackoff: TimeInterval = 60 * 60

    /// Whether to stop retrying server trouble. A short outage must never revert the user's change, so
    /// besides using up its retries it must be a day old and have sat out an hour of backoff. The latter
    /// covers a change that was already old when the trouble began, after a day offline for instance.
    private func isOutOfRetries(retryCount: Int, createdAt: Double) -> Bool {
        guard retryCount > configuration.outboxMaxRetryCount,
              configuration.now().timeIntervalSince1970 - createdAt >= Self.giveUpAge
        else { return false }
        var served: TimeInterval = 0
        for attempt in 1...retryCount where served < Self.giveUpBackoff {
            served += retryDelay(retryCount: attempt, retryAfter: nil, countsTowardLimit: true)
        }
        return served >= Self.giveUpBackoff
    }

    /// Exponential for server errors. An unreachable server gets a short fixed delay, so changes go out
    /// as soon as the connection is back.
    func retryDelay(retryCount: Int, retryAfter: TimeInterval?, countsTowardLimit: Bool) -> TimeInterval {
        let backoff = countsTowardLimit
            ? min(
                configuration.outboxMaxRetryDelay,
                configuration.outboxBaseRetryDelay * pow(2.0, Double(max(0, retryCount - 1)))
            )
            : configuration.outboxBaseRetryDelay
        return max(retryAfter ?? 0, backoff)
    }

    static func retryAfter(of error: any Error) -> TimeInterval? {
        if case .rateLimited(let after) = error as? JMAPError { return after }
        return nil
    }

    /// Call once a lookup has shown the email was not submitted: only then may a send that used up its
    /// retries be reported as not sent.
    func giveUpIfOutOfRetries(_ row: PendingMutationRecord) async {
        guard isOutOfRetries(retryCount: row.retryCount, createdAt: row.createdAt) else { return }
        await markFailedShielded(row, error: row.lastError ?? "Exceeded max retries")
    }

    // MARK: - Error Classification & State Updates

    func handleExecutionError(
        _ error: any Error,
        row: PendingMutationRecord,
        type: MutationType
    ) async -> ExecutionOutcome {
        let verdict = Self.verdict(on: error)
        guard verdict != .refused else {
            let refusal = type == .submitEmail && SenderIdentity.isRefused(by: error)
                ? await handleRefusedSender(row) : nil
            if refusal == .requeued { return .deferredLocally }
            var rejectedCreationIds: Set<String> = []
            if case .setErrors(let notCreated, _, _) = error as? JMAPError {
                rejectedCreationIds = Set(notCreated.keys)
            }
            await markFailedShielded(
                row,
                error: String(describing: error),
                rejectedCreationIds: rejectedCreationIds,
                lostBlobs: Self.lostBlobs(in: error),
                isSenderUnavailable: refusal == .unavailable
            )
            return .failed
        }
        if type == .submitEmail, Self.isPutOff(by: error) {
            return await retryUnmadeSend(row, after: error)
        }
        return await handleTransientOrUncertainError(
            message: String(describing: error),
            retryAfter: Self.retryAfter(of: error),
            countsTowardLimit: verdict == .serverTrouble,
            row: row,
            type: type
        )
    }

    /// - Parameter unmade: For a send that was requested but, as the answer shows, not made: what to change to have
    ///   it made again.
    func handleTransientOrUncertainError(
        message: String,
        retryAfter: TimeInterval?,
        countsTowardLimit: Bool,
        row: PendingMutationRecord,
        type: MutationType,
        unmade: (@Sendable (inout SubmitEmailPayload, _ now: Double, Database) throws -> Void)? = nil
    ) async -> ExecutionOutcome {
        let now = configuration.now().timeIntervalSince1970
        let nextRetryCount = row.retryCount + (countsTowardLimit ? 1 : 0)

        // Enforce retry cap on ALL mutation types (idempotent AND non-idempotent) so no poison pill
        // can retry forever and block the outbox!
        // Except for `submitEmail`: the server may have taken it, so reconciliation decides.
        if countsTowardLimit, isOutOfRetries(retryCount: nextRetryCount, createdAt: row.createdAt), type != .submitEmail,
           await !mayOweRemoval(row) {
            await markFailedShielded(row, error: message)
            return .failed
        }

        let delay = retryDelay(retryCount: nextRetryCount, retryAfter: retryAfter, countsTowardLimit: countsTowardLimit)

        // CRITICAL: For non-idempotent creates & submitEmail, a transport/5xx error may have occurred
        // AFTER the server committed (e.g. commitThenDrop). Transition to `needsReconcile` so the
        // next flush checks server state before ever retrying!
        let nextState: PendingMutationState = type.isIdempotentPatchOrDestroy ? .queued : .needsReconcile

        let unsent = try? await Self.runUninterruptible { [database] in
            try await database.writer.write { db -> (row: PendingMutationRecord, isUndone: Bool)? in
                guard var current = try Self.current(row, in: db) else { return nil }
                var payload = type == .submitEmail
                    ? StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson) : nil
                // Unless a submission of it has turned up since.
                if let unmade, var changed = payload, !changed.mustNotBeSent {
                    try unmade(&changed, now, db)
                    payload = changed
                    current.payloadJson = StorageJSON.encode(changed)
                }
                // A send that failed before its request has nothing to look up, which could even leave it
                // unconfirmed.
                let isUndone = payload?.isCancelRequested == true
                let isUnsent = payload.map { $0.requestStarted != true && !$0.mustNotBeSent } == true
                    && (!isUndone || unmade != nil)
                current.state = (isUnsent && !isUndone ? .queued : nextState).rawValue
                current.inFlightSince = nil
                current.retryCount = nextRetryCount
                current.nextAttemptAt = now + delay
                current.lastError = message
                current.updatedAt = now
                try current.update(db)
                return isUnsent ? (current, isUndone) : nil
            }
        }
        if let unsent = unsent ?? nil {
            if unsent.isUndone {
                await dropUndoneSend(unsent.row)
            } else {
                await giveUpIfOutOfRetries(unsent.row)
            }
        }
        return .retrying(serverAnswered: countsTowardLimit)
    }

    func markAcked(_ row: PendingMutationRecord, newState: String?) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db) else { return }
                try Self.ack(&current, newState: newState, now: now, in: db)
                try current.update(db)
            }
        }
    }

    /// The highest number given so far to an acknowledgement. `sentAfter` counts too: the acknowledgement it
    /// is from may be pruned already, and its number must not be given again.
    static func lastAckedOrder(accountId: String, in db: Database) throws -> Int64 {
        try Int64.fetchOne(
            db,
            sql: "SELECT MAX(MAX(ifnull(ackedOrder, 0), ifnull(sentAfter, 0))) FROM pending_mutations WHERE accountId = ?",
            arguments: [accountId]
        ) ?? 0
    }

    static func ack(
        _ row: inout PendingMutationRecord, newState: String?, now: Double, in db: Database
    ) throws {
        row.state = PendingMutationState.acked.rawValue
        row.ackedNewState = newState
        row.ackedOrder = try lastAckedOrder(accountId: row.accountId, in: db) + 1
        row.inFlightSince = nil
        row.lastError = nil
        row.updatedAt = now
    }

    func markFailedShielded(
        _ row: PendingMutationRecord,
        error: String,
        rejectedCreationIds: Set<String> = [],
        lostBlobs: Set<String> = [],
        isSenderUnavailable: Bool = false
    ) async {
        try? await markFailed(
            row, error: error, rejectedCreationIds: rejectedCreationIds, lostBlobs: lostBlobs,
            isSenderUnavailable: isSenderUnavailable
        )
    }

    /// Marks `row`, if still in that attempt, as `.failed` (shielded from cancellation), cascades failure to any
    /// dependents of a failed `mailboxCreate` (removing the optimistic mailbox row), and reverts
    /// stale optimistic local state.
    ///
    /// On `failed` rows, `nextAttemptAt` means the local state is not yet restored, and an
    /// `attemptId` of one of the unreported markers that the user has not been told.
    private func markFailed(
        _ row: PendingMutationRecord,
        error: String,
        rejectedCreationIds: Set<String>,
        lostBlobs: Set<String>,
        isSenderUnavailable: Bool
    ) async throws {
        let mutationId = row.id
        let now = configuration.now().timeIntervalSince1970
        let idleDelay = configuration.draftRemoteSyncIdleDelay
        let restored = try await Self.runUninterruptible { [database, accountId, projector] in
            try await database.writer.write { db -> String? in
                guard var existing = try Self.current(row, in: db) else { return nil }
                // Whatever this attempt met with, the send was submitted by then.
                if existing.parsedState == .inFlight, existing.mutationType == MutationType.submitEmail.rawValue,
                   StorageJSON.decode(SubmitEmailPayload.self, from: existing.payloadJson)?.mustNotBeSent == true {
                    try Self.leaveToLookup(&existing, now: now, in: db)
                    return nil
                }
                let recovery = try Self.planSendRecovery(
                    existing, rejectedCreationIds: rejectedCreationIds, now: now, in: db
                )

                // An undone send that did not go out is what the user asked for, not a failure.
                let undone = try Self.submitPayload(accountId: accountId, mutationId: mutationId, in: db)
                let isUndone = undone?.isCancelRequested == true

                try db.execute(
                    sql: """
                        UPDATE pending_mutations
                        SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?,
                            nextAttemptAt = ?, attemptId = ?
                        WHERE accountId = ? AND id = ?
                    """,
                    arguments: [
                        PendingMutationState.failed.rawValue,
                        error,
                        now,
                        now,
                        isUndone ? OutboxFailure.UndoOutcome.canceled.rawValue : Self.unreportedFailureMarker,
                        accountId,
                        mutationId,
                    ]
                )

                if isSenderUnavailable, var payload = undone {
                    payload.isSenderUnavailable = true
                    try db.execute(
                        sql: "UPDATE pending_mutations SET payloadJson = ? WHERE accountId = ? AND id = ?",
                        arguments: [StorageJSON.encode(payload), accountId, mutationId]
                    )
                }

                // Cascade-fail dependents of a failed `mailboxCreate` and remove its optimistic mailbox
                // row. A dependent can itself create a mailbox with dependents of its own.
                var failedCreates = [existing]
                while let failed = failedCreates.popLast() {
                    guard failed.mutationType == MutationType.mailboxCreate.rawValue,
                          let payload = StorageJSON.decode(MailboxCreatePayload.self, from: failed.payloadJson)
                    else { continue }
                    try db.execute(
                        sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                        arguments: [accountId, payload.clientId]
                    )

                    // Remove references to the non-existent optimistic client mailbox ID from local emails.
                    let affectedEmailIds = try String.fetchAll(
                        db,
                        sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                        arguments: [accountId, payload.clientId]
                    )
                    var affectedThreads = Set<String>()
                    for var email in try EmailFlags.fetch(accountId: accountId, ids: affectedEmailIds, in: db) {
                        if try email.update(
                            keywords: email.keywords,
                            mailboxIds: email.mailboxIds.subtracting([payload.clientId]),
                            accountId: accountId,
                            in: db
                        ) {
                            affectedThreads.insert(email.threadId)
                        }
                    }
                    if !affectedThreads.isEmpty {
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }

                    // Cascade-fail all mutations depending on this failed clientId.
                    let dependents = try PendingMutationRecord.fetchAll(
                        db,
                        sql: """
                            SELECT * FROM pending_mutations
                            WHERE accountId = ? AND dependsOnClientId = ? AND state IN (?, ?, ?)
                        """,
                        arguments: [
                            accountId,
                            payload.clientId,
                            PendingMutationState.queued.rawValue,
                            PendingMutationState.inFlight.rawValue,
                            PendingMutationState.needsReconcile.rawValue,
                        ]
                    )
                    for dependent in dependents {
                        try db.execute(
                            sql: """
                                UPDATE pending_mutations
                                SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?,
                                    nextAttemptAt = ?, attemptId = ?
                                WHERE accountId = ? AND id = ?
                            """,
                            arguments: [
                                PendingMutationState.failed.rawValue,
                                "Parent mailbox creation failed: \(error)",
                                now,
                                now,
                                Self.unreportedFailureMarker,
                                accountId,
                                dependent.id,
                            ]
                        )
                    }
                    failedCreates += dependents
                }

                // What was saved since a refused upload read the draft is still owed.
                if existing.mutationType == MutationType.draftSync.rawValue,
                   let payload = StorageJSON.decode(DraftSyncPayload.self, from: existing.payloadJson),
                   payload.messageIdHeader != nil, payload.isOutdated {
                    try Self.oweDraftUpload(
                        accountId: accountId, localDraftId: payload.localDraftId,
                        threading: payload.threading, notBefore: nil, now: now, in: db
                    )
                }

                if let undone, isUndone {
                    let draftId = try Self.restoreUndoneDraft(
                        accountId: accountId, payload: undone, serverEmailId: undone.existingServerEmailId,
                        idleDelay: idleDelay, now: now, in: db
                    )
                    if let draftId {
                        try Self.handleLostBlobs(lostBlobs, ofDraft: draftId, accountId: accountId, now: now, in: db)
                    }
                    return draftId
                }
                try recovery.localDraft?.save(db)
                // After that: it is the stored draft that is uploaded again.
                if let draftId = existing.targetId {
                    try Self.handleLostBlobs(lostBlobs, ofDraft: draftId, accountId: accountId, now: now, in: db)
                }
                if let upload = recovery.upload {
                    try Self.oweDraftUpload(
                        accountId: accountId, localDraftId: upload.localDraftId,
                        threading: upload.threading, notBefore: nil, now: now, in: db
                    )
                }
                return nil
            }
        }
        if let restored {
            setRetired(false, draft: restored)
        }

        await restoreFailedMutations()
    }

    private struct SendRecovery {
        var localDraft: LocalDraftRecord?
        var upload: DraftSyncPayload?
    }

    /// A failed send must leave the email where the user can get at it: the local draft, plus a copy
    /// in Drafts unless the server already has one or has refused the content.
    private static func planSendRecovery(
        _ row: PendingMutationRecord,
        rejectedCreationIds: Set<String>,
        now: Double,
        in db: Database
    ) throws -> SendRecovery {
        var recovery = SendRecovery()
        let accountId = row.accountId
        guard row.mutationType == MutationType.submitEmail.rawValue,
              let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
              let localDraftId = payload.localDraftId
        else { return recovery }
        let storedDraft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: localDraftId, in: db)
        // Sends queued by earlier versions have no local draft any more: rebuild it from the payload.
        var draft = storedDraft ?? payload.draft ?? payload.emailCreate.map {
            Self.localDraft(from: $0, payload: payload, clientId: localDraftId, accountId: accountId)
        }
        if let serverEmailId = payload.existingServerEmailId {
            draft?.serverEmailId = serverEmailId
        }
        draft?.updatedAt = now
        recovery.localDraft = draft
        guard payload.existingServerEmailId == nil, let draft else { return recovery }

        // Refused content would only be refused again.
        if rejectedCreationIds.contains(payload.emailCreationId) { return recovery }

        // The upload is built from the local draft, which unlike the send payload still has Bcc. It goes
        // from the address the send used.
        recovery.localDraft?.identityId = payload.identityId
        recovery.localDraft?.fromEmail = payload.identityEmail
        if draft.serverEmailId?.isEmpty != false {
            recovery.localDraft?.serverEmailId = payload.previousDraftServerEmailId
        }
        recovery.upload = DraftSyncPayload(
            localDraftId: localDraftId,
            threading: ComposeThreadingContext(
                inReplyTo: payload.emailCreate?.inReplyTo ?? [],
                references: payload.emailCreate?.references ?? []
            )
        )
        return recovery
    }

    static func localDraft(
        from email: EmailCreate,
        payload: SubmitEmailPayload,
        clientId: String,
        accountId: String
    ) -> LocalDraftRecord {
        func values(_ addresses: [EmailAddress]?) -> [EmailAddressValue] {
            (addresses ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        }
        let visible = Set(((email.to ?? []) + (email.cc ?? [])).map { MailAddress.key($0.email) })
        let attachments = (email.attachments ?? []).compactMap { part in
            part.blobId.map {
                EmailAttachmentValue(
                    blobId: $0,
                    name: part.name,
                    type: part.type ?? "application/octet-stream",
                    size: part.size ?? 0,
                    cid: part.cid,
                    disposition: part.disposition
                )
            }
        }
        return LocalDraftRecord(
            accountId: accountId,
            clientId: clientId,
            serverEmailId: payload.previousDraftServerEmailId,
            identityId: payload.identityId,
            subject: email.subject ?? "",
            toJson: StorageJSON.encode(values(email.to)),
            ccJson: StorageJSON.encode(values(email.cc)),
            // Bcc is only on the envelope.
            bccJson: StorageJSON.encode(
                payload.rcptTo.filter { !visible.contains(MailAddress.key($0)) }.map { EmailAddressValue(email: $0) }
            ),
            bodyMarkdown: email.bodyValues?["text"]?.value ?? "",
            bodyHtml: email.bodyValues?["html"]?.value,
            attachmentsJson: StorageJSON.encode(attachments),
            fromEmail: payload.identityEmail
        )
    }

    /// Failed mutations the user has not been told about. Derived from the database each time: an
    /// email with only a local draft stays listed until it gets a server copy, is sent or is discarded.
    /// Emails still uploading or sending are left for later.
    public func unreportedFailures() async throws -> [OutboxFailure] {
        try await database.writer.write { [self, accountId] db in
            let held = heldRows.withLock { Set($0.values.joined()) }
            let untold = try Self.untoldOutcomes(accountId: accountId, except: held, in: db)
            try Self.markReported(ids: untold.settledIds, accountId: accountId, in: db)
            return untold.failures
        }
    }

    /// What can be told now. It also changes without its rows, e.g. when an upload finishes or an email arrives,
    /// so whoever wants to know when to ask observes this. Only reads, and next to nothing without untold rows.
    public static func untoldOutcomes(
        accountId: String, except held: Set<String> = [], in db: Database
    ) throws -> UntoldOutcomes {
        let untold = "accountId = ? AND state = ? AND attemptId IN (SELECT value FROM json_each(?))"
        let arguments: StatementArguments = [
            accountId, PendingMutationState.failed.rawValue, StorageJSON.encode(untoldMarkers),
        ]
        var result = UntoldOutcomes()
        // Selects little, so that an observer isn't woken by every change of a row.
        guard try Int.fetchOne(
            db, sql: "SELECT 1 FROM pending_mutations WHERE \(untold) LIMIT 1", arguments: arguments
        ) != nil else { return result }
        let rows = try PendingMutationRecord.fetchAll(
            db,
            sql: "SELECT * FROM pending_mutations WHERE \(untold) ORDER BY createdAt ASC, rowid ASC",
            arguments: arguments
        )
        let emailTypes = [MutationType.submitEmail.rawValue, MutationType.draftSync.rawValue]
        let unreported = rows.filter { $0.attemptId == unreportedFailureMarker }
        result.failures = unreported
            .filter { !emailTypes.contains($0.mutationType) }
            .map { OutboxFailure(ids: [$0.id], isUnsentEmail: false, draftId: nil, isLocalOnly: false) }

        for row in rows where row.attemptId == unconfirmedSendMarker && !held.contains(row.id) {
            let target = row.targetId ?? row.id
            // Not in Drafts until it has been uploaded.
            if try isSendOrUploadPending(target: target, accountId: accountId, in: db) { continue }
            guard let draft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: target, in: db) else {
                // Sent or discarded since.
                result.settledIds.append(row.id)
                continue
            }
            result.failures.append(OutboxFailure(
                ids: [row.id],
                isUnsentEmail: false,
                draftId: target,
                isLocalOnly: draft.serverEmailId?.isEmpty != false,
                unconfirmedSubject: draft.subject
            ))
        }

        let emailRows = Dictionary(grouping: unreported.filter { emailTypes.contains($0.mutationType) }) {
            $0.targetId ?? $0.id
        }
        // In a fixed order, so that the same outcomes compare equal.
        for (target, group) in emailRows.sorted(by: { $0.key < $1.key }) where held.isDisjoint(with: group.map(\.id)) {
            if try isSendOrUploadPending(target: target, accountId: accountId, in: db) { continue }

            let ids = group.map(\.id)
            // The draft may have been changed and sent again since the first.
            let send = group.last { $0.mutationType == MutationType.submitEmail.rawValue }
            let draft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: target, in: db)
            let sent = send.flatMap { StorageJSON.decode(SubmitEmailPayload.self, from: $0.payloadJson) }
            let isLocalOnly = draft.map { $0.serverEmailId?.isEmpty != false } ?? false
            var isUnsent = draft != nil
            if !isUnsent, sent?.existingServerEmailId != nil {
                // Gone from here, it may have been sent, edited or deleted elsewhere: nothing to say, unless
                // it turns up.
                guard let isDraft = try isStillDraft(target, accountId: accountId, in: db) else { continue }
                isUnsent = isDraft
            }
            if isUnsent {
                result.failures.append(OutboxFailure(
                    ids: ids, isUnsentEmail: send != nil, draftId: target, isLocalOnly: isLocalOnly,
                    unavailableSender: sent?.isSenderUnavailable == true ? sent?.identityEmail : nil
                ))
            } else {
                // Sent or discarded since: nothing left to say.
                result.settledIds += ids
            }
        }
        for row in rows where !held.contains(row.id) {
            guard let outcome = row.attemptId.flatMap(OutboxFailure.UndoOutcome.init) else { continue }
            // A draft still uploading is not in Drafts yet, and editing it now would be overwritten.
            if outcome == .canceled, let target = row.targetId,
               try isSendOrUploadPending(target: target, accountId: accountId, in: db) {
                continue
            }
            result.failures.append(OutboxFailure(
                ids: [row.id],
                isUnsentEmail: false,
                draftId: outcome == .canceled ? row.targetId : nil,
                isLocalOnly: false,
                undo: outcome
            ))
        }
        return result
    }

    /// Whether an email on the server is still a draft: not deleted, and neither sent nor scheduled, here or by
    /// another client. `nil` if that can't be told from what is stored.
    private static func isStillDraft(_ emailId: String, accountId: String, in db: Database) throws -> Bool? {
        if try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM email_submissions WHERE accountId = ? AND emailId = ? AND undoStatus != ? LIMIT 1",
            arguments: [accountId, emailId, SubmissionUndoStatus.canceled.rawValue]
        ) != nil { return false }
        guard let email = try EmailFlags.fetch(accountId: accountId, ids: [emailId], in: db).first else {
            // Just uploaded, and not synced yet.
            return try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND serverEmailId = ?",
                arguments: [accountId, emailId]
            ) != nil ? true : nil
        }
        func isIn(_ roles: [String]) throws -> Bool {
            try !discardMailboxIds(accountId: accountId, roles: roles, in: db).isDisjoint(with: email.mailboxIds)
        }
        guard email.keywords[EmailKeyword.draft] == true, try !isIn(binRoles) else { return false }
        if try isIn([draftsRole]) { return true }
        if try isIn([StorageConstants.MailboxRole.sent]) { return false }
        // Its submission is still to be synced, or it is still to be moved back to Drafts.
        return try isIn([StorageConstants.MailboxRole.scheduled]) ? nil : true
    }

    private static func isSendOrUploadPending(target: String, accountId: String, in db: Database) throws -> Bool {
        try Int.fetchOne(
            db,
            sql: """
                SELECT 1 FROM pending_mutations
                WHERE accountId = ? AND targetId = ? AND mutationType IN (?, ?) AND state IN (?, ?, ?)
            """,
            arguments: [
                accountId, target, MutationType.submitEmail.rawValue, MutationType.draftSync.rawValue,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        ) != nil
    }

    private static func markReported(ids: [String], accountId: String, in db: Database) throws {
        for id in ids {
            // An undo's outcome has no other use once told.
            try db.execute(
                sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ? AND attemptId IN (?, ?, ?)",
                arguments: [
                    accountId,
                    id,
                    OutboxFailure.UndoOutcome.canceled.rawValue,
                    OutboxFailure.UndoOutcome.alreadySent.rawValue,
                    OutboxFailure.UndoOutcome.cancelFailed.rawValue,
                ]
            )
            try db.execute(
                sql: "UPDATE pending_mutations SET attemptId = NULL WHERE accountId = ? AND id = ? AND state = 'failed'",
                arguments: [accountId, id]
            )
        }
    }

    func isAnyUntold(_ ids: Set<String>) async throws -> Bool {
        try await database.reader.read { [accountId] db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM pending_mutations
                    WHERE accountId = ? AND state = ? AND id IN (SELECT value FROM json_each(?))
                        AND attemptId IN (SELECT value FROM json_each(?))
                """,
                arguments: [
                    accountId, PendingMutationState.failed.rawValue,
                    StorageJSON.encode(ids.sorted()), StorageJSON.encode(Self.untoldMarkers),
                ]
            ) != nil
        }
    }

    public func acknowledgeFailures(ids: [String]) async throws {
        try await database.writer.write { [accountId] db in
            try Self.markReported(ids: ids, accountId: accountId, in: db)
        }
    }
}
