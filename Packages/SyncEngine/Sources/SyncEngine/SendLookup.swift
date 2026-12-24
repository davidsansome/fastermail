import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
    /// Reconciles an uncertain `submitEmail` mutation using `EmailSubmission/changes` and `Email/changes`
    /// from `preRequestState` (falling back to `Email/query` ONLY if `preRequestState` is absent or
    /// the server returns `cannotCalculateChanges`), honoring `cancelRequested`. It ends as sent only on
    /// proof, is sent again only if the send evidently never happened, and is otherwise left to the user.
    func reconcileSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            await markFailedShielded(row, error: "Corrupt SubmitEmailPayload")
            return
        }

        // The server is known to hold it; all that is left is to cancel it there, which settles this too.
        if payload.isCancelRequested, let submissionId = payload.serverSubmissionId {
            try await oweCancel(of: submissionId, for: row)
            return
        }

        let found = try await gatherSendEvidence(row, payload: payload)
        // The app asked for that, and is still to finish it. That settles this too.
        if let canceled = found.canceled, found.live == nil,
           try await isLeftToCancel(row, submissionId: canceled.id) {
            return
        }
        switch found.evidence.verdict {
        case .sent:
            if let live = found.live {
                try await recordReconciledSubmission(row, submission: live, newState: found.submissionState)
            } else {
                try await recordReconciledEmailAlreadySubmitted(
                    row,
                    serverEmailId: found.email?.id ?? payload.existingServerEmailId,
                    newState: found.emailState
                )
            }
        case .notSent:
            try await requeueUnsentSubmit(row, serverEmailId: found.email?.id)
        case .unknown:
            try await keepUnsettledDraft(row, outcome: nil, plainDraftId: found.plainDraftId)
        case .canceled:
            let undone = found.evidence.undoRequested
            if undone, let canceled = found.canceled,
               found.evidence.place == .plainDraft || found.evidence.place == .sentOrScheduled {
                // Our own cancel: finish it, moving the email back to Drafts.
                try await recordReconciledSubmission(row, submission: canceled, newState: found.submissionState)
            } else if !undone, found.email == nil || found.isTrashed {
                try await discardCanceledSend(row)
            } else {
                try await keepUnsettledDraft(row, outcome: .canceled, plainDraftId: found.plainDraftId)
            }
        }
    }

    private struct GatheredSend {
        var evidence: SendEvidence
        var email: Email?
        var emailState: String?
        var isTrashed = false
        var live: EmailSubmission?
        var canceled: EmailSubmission?
        var submissionState: String?

        var plainDraftId: String? { evidence.place == .plainDraft ? email?.id : nil }
    }

    private func gatherSendEvidence(_ row: PendingMutationRecord, payload: SubmitEmailPayload) async throws -> GatheredSend {
        let messageId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader)
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .emailSubmission)
        var gathered = GatheredSend(evidence: SendEvidence(
            historyIsComplete: false,
            hadServerEmail: payload.existingServerEmailId != nil,
            successMovesEmail: !payload.sendMode.isScheduled || payload.scheduledMailboxId != nil,
            undoRequested: payload.isCancelRequested
        ))
        var destroyedIds: Set<String> = []
        var newSubmissions: [EmailSubmission] = []
        var matched: [EmailSubmission] = []
        var submissionsAreUnchanged = false

        // 1. `EmailSubmission/changes` since the attempt.
        if let sinceSubState = snapshot.state(for: .emailSubmission), !sinceSubState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .emailSubmission, sinceState: sinceSubState)
                destroyedIds.formUnion(changes.destroyed)
                gathered.evidence.historyIsComplete = true
                submissionsAreUnchanged = changes.finalState == sinceSubState
                let candidateIds = Array(Set(changes.created + changes.updated))
                if !candidateIds.isEmpty {
                    let fetched = try await fetchSubmissionsChunked(ids: candidateIds)
                    // One destroyed since `/changes` answered.
                    destroyedIds.formUnion(fetched.notFound)
                    newSubmissions = fetched.list.filter { changes.created.contains($0.id) }
                    matched = try await matchSubmissions(
                        fetched.list,
                        expectedEmailId: payload.existingServerEmailId,
                        normalizedMessageId: messageId
                    )
                    gathered.submissionState = changes.finalState ?? fetched.state
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                // The history stays incomplete.
            }
        }

        // 2. The email, and whatever submissions the server still has for it.
        let mailboxes = (sent: payload.sentMailboxId, scheduled: payload.scheduledMailboxId)
        if let existingId = payload.existingServerEmailId {
            let response = try await fetchEmailsChunked(ids: [existingId], properties: Self.emailProofProperties)
            gathered.email = response.list.first
            gathered.emailState = response.state
        } else if let found = try await findServerEmail(
            messageId: messageId,
            sinceEmailState: snapshot.state(for: .email),
            preferring: [mailboxes.sent] + [mailboxes.scheduled].compactMap { $0 }
        ) {
            gathered.email = found.email
            gathered.emailState = found.state
        }
        if let email = gathered.email {
            let submissionIds = try await client.listSubmissionIds(
                accountId: accountId,
                filter: .condition(EmailSubmissionFilterCondition(emailIds: [email.id]))
            )
            if !submissionIds.isEmpty {
                let fetched = try await fetchSubmissionsChunked(ids: submissionIds)
                destroyedIds.formUnion(fetched.notFound)
                matched += fetched.list
                gathered.submissionState = fetched.state
            }
            gathered.evidence.place = Self.place(of: email, payload: payload)
            let trashId = try await database.reader.read { [accountId] db in
                try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.trash, in: db)
            }
            gathered.isTrashed = trashId.map { email.mailboxIds?[$0] == true } ?? false
        }
        gathered.live = matched.first { $0.undoStatus != .canceled }
        gathered.canceled = matched.first { $0.undoStatus == .canceled }
        gathered.evidence.hasLiveSubmission = gathered.live != nil
        gathered.evidence.hasCanceledSubmission = gathered.canceled != nil

        // 3. What the destroyed ones were.
        let ourEmailIds = Set([gathered.email?.id, payload.existingServerEmailId].compactMap { $0 })
        let known = try await knownSubmissions(
            ids: destroyedIds.union(newSubmissions.map(\.id)),
            row: row,
            creationId: payload.emailCreationId,
            messageId: messageId,
            emailIds: ourEmailIds
        )
        let destroyedOurs = destroyedIds.filter { known.ours[$0] != nil || $0 == payload.serverSubmissionId }
        // The server's ID on the row means it accepted the send.
        if payload.serverSubmissionId != nil || !destroyedOurs.isEmpty {
            let isFinal = payload.sendMode == .immediate || destroyedOurs.contains { known.ours[$0] == .final }
            gathered.evidence.gone = isFinal ? .final : .held
        }
        if destroyedOurs.contains(where: { known.ours[$0] == .canceled }) {
            gathered.evidence.hasCanceledSubmission = true
        }
        var mayHaveHadSubmission = payload.mayHaveHadSubmission == true
            || destroyedIds.contains { !known.others.contains($0) && !destroyedOurs.contains($0) }
        if !mayHaveHadSubmission, gathered.email == nil {
            mayHaveHadSubmission = try await hasOrphanedSubmission(
                among: newSubmissions.filter { !known.others.contains($0.id) }, recipients: payload.rcptTo
            )
        }
        // `/changes` need not mention a submission made and destroyed since. A held one may have been canceled by
        // another client, which leaves the email a draft again. If undone it isn't sent again anyway.
        if gathered.evidence.place == .plainDraft, payload.sendMode != .immediate, !payload.isCancelRequested,
           !submissionsAreUnchanged {
            mayHaveHadSubmission = true
        }
        gathered.evidence.mayHaveHadSubmission = mayHaveHadSubmission
        return gathered
    }

    private static let emailProofProperties = [
        EmailProperty.id,
        EmailProperty.messageId,
        EmailProperty.threadId,
        EmailProperty.mailboxIds,
        EmailProperty.keywords,
    ]

    private static func place(of email: Email, payload: SubmitEmailPayload) -> SendEvidence.Place {
        let inMailbox = { (id: String) in email.mailboxIds?[id] == true }
        let isDraft = email.keywords?[EmailKeyword.draft] == true
        if inMailbox(payload.sentMailboxId) || payload.scheduledMailboxId.map(inMailbox) == true {
            return .sentOrScheduled
        }
        if inMailbox(payload.draftsMailboxId) { return isDraft ? .plainDraft : .elsewhere }
        return isDraft ? .elsewhere : .leftDrafts
    }

    /// Submissions whose owner is known. "Others" are only those positively tied to another send or email;
    /// ours come with the last status seen, `.pending` if none was.
    private func knownSubmissions(
        ids: Set<String>,
        row: PendingMutationRecord,
        creationId: String,
        messageId: String,
        emailIds: Set<String>
    ) async throws -> (others: Set<String>, ours: [String: SubmissionUndoStatus]) {
        try await database.reader.read { [accountId] db in
            var others = try Set(String.fetchAll(
                db,
                sql: """
                    SELECT json_extract(payloadJson, '$.serverSubmissionId') FROM pending_mutations
                    WHERE accountId = ? AND mutationType = ? AND id != ?
                        AND json_extract(payloadJson, '$.serverSubmissionId') IS NOT NULL
                """,
                arguments: [accountId, MutationType.submitEmail.rawValue, row.id]
            ))
            var ours: [String: SubmissionUndoStatus] = [:]
            let idsJson = StorageJSON.encode(Array(ids))
            // Remembered for every send of this phone, long after the submission and its row are gone.
            for mapping in try Row.fetchAll(
                db,
                sql: """
                    SELECT clientId, serverId FROM id_mappings
                    WHERE accountId = ? AND entityType = ? AND serverId IN (SELECT value FROM json_each(?))
                """,
                arguments: [accountId, IDMappingEntityType.emailSubmission.rawValue, idsJson]
            ) {
                if mapping["clientId"] == creationId {
                    ours[mapping["serverId"]] = .pending
                } else {
                    others.insert(mapping["serverId"])
                }
            }
            let records = try EmailSubmissionRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM email_submissions
                    WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
                """,
                arguments: [accountId, idsJson]
            )
            for record in records where !record.emailId.isEmpty {
                if emailIds.contains(record.emailId) {
                    ours[record.id] = record.parsedUndoStatus
                } else if !emailIds.isEmpty {
                    others.insert(record.id)
                } else if let header = try String.fetchOne(
                    db,
                    sql: "SELECT messageIdHeader FROM emails WHERE accountId = ? AND id = ?",
                    arguments: [accountId, record.emailId]
                ),
                          header.caseInsensitiveCompare(messageId) != .orderedSame {
                    others.insert(record.id)
                }
            }
            return (others, ours)
        }
    }

    /// Whether one of `submissions`, to these recipients, is for an email since deleted: it may have been
    /// this send, delivered and its copy removed.
    private func hasOrphanedSubmission(among submissions: [EmailSubmission], recipients: [String]) async throws -> Bool {
        let recipients = Set(recipients.map(MailAddress.key))
        let emailIds = submissions.filter { submission in
            submission.envelope.map { Set($0.rcptTo.map { MailAddress.key($0.email) }) == recipients } != false
        }.compactMap(\.emailId)
        guard !emailIds.isEmpty else { return false }
        let found = try await fetchEmailsChunked(ids: emailIds, properties: [EmailProperty.id])
        return !Set(emailIds).isSubset(of: found.list.map(\.id))
    }

    /// Ends a send that is not to be repeated and may not have gone out, keeping its draft.
    /// - Parameters:
    ///   - outcome: `nil` if it can't be told whether it was sent.
    ///   - plainDraftId: The server's copy, if it is still a draft in Drafts. Any other is left alone.
    private func keepUnsettledDraft(
        _ row: PendingMutationRecord,
        outcome: OutboxFailure.UndoOutcome?,
        plainDraftId: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let restored = try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db -> String? in
                guard var current = try Self.current(row, in: db),
                      var payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return nil }
                // Outlasts the marker, so that a later Undo can't call it canceled.
                payload.isUnconfirmed = outcome == nil ? true : nil
                current.payloadJson = StorageJSON.encode(payload)
                current.state = PendingMutationState.failed.rawValue
                current.attemptId = outcome?.rawValue ?? Self.unconfirmedSendMarker
                current.inFlightSince = nil
                current.nextAttemptAt = nil
                current.updatedAt = now
                try current.update(db)
                return try Self.restoreUndoneDraft(
                    accountId: accountId, payload: payload, serverEmailId: plainDraftId,
                    onlyThatCopy: true, idleDelay: 0, now: now, in: db
                )
            }
        }
        if let restored {
            setRetired(false, draft: restored)
        }
    }

    /// Canceled and deleted elsewhere: nothing to give back.
    private func discardCanceledSend(_ row: PendingMutationRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      let payload = StorageJSON.decode(SubmitEmailPayload.self, from: current.payloadJson)
                else { return }
                current.state = PendingMutationState.failed.rawValue
                current.attemptId = nil
                current.inFlightSince = nil
                current.nextAttemptAt = nil
                current.updatedAt = now
                try current.update(db)
                if let draftId = payload.localDraftId {
                    // The draft is gone, so no older copy of it should stay.
                    try Self.queueRemovalOfReplacedDrafts(
                        of: draftId, alsoAt: payload.previousDraftServerEmailId,
                        replacedBy: payload.existingServerEmailId,
                        accountId: accountId, now: now, in: db
                    )
                    try LocalDraftRecord.delete(accountId: accountId, clientId: draftId, in: db)
                    try Self.supersedeDraftUploads(accountId: accountId, localDraftId: draftId, in: db)
                }
            }
        }
    }

    /// An undone send whose accepted submission has gone without confirming a cancel. Usually it was
    /// released, but another client may have canceled it, so the email is looked at.
    func settleVanishedSubmission(mutationId: String) async throws -> CancelSubmissionResult? {
        guard let row = try await database.reader.read({ [accountId] db in
            try PendingMutationRecord.fetchOne(accountId: accountId, id: mutationId, in: db)
        }), let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson)
        else { return nil }
        let found = try await gatherSendEvidence(row, payload: payload)
        switch found.evidence.verdict {
        case .canceled:
            try await keepUnsettledDraft(row, outcome: .canceled, plainDraftId: found.plainDraftId)
            return .canceledOffline
        case .unknown:
            try await keepUnsettledDraft(row, outcome: nil, plainDraftId: found.plainDraftId)
            return .unconfirmed
        case .sent, .notSent:
            // The row has the server's ID for it, so it was at least accepted.
            try await recordUndoRefused(mutationId: mutationId, outcome: .alreadySent)
            return .alreadySent
        }
    }

    func findServerEmail(
        messageId normalizedMessageId: String,
        sinceEmailState: String?,
        preferring mailboxIds: [String] = []
    ) async throws -> (email: Email, state: String?)? {
        let properties = Self.emailProofProperties

        // Primary: Email/changes from preRequestState.
        if let sinceEmailState, !sinceEmailState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .email, sinceState: sinceEmailState)
                let candidateIds = Array(Set(changes.created + changes.updated))
                if !candidateIds.isEmpty {
                    let fetched = try await fetchEmailsChunked(ids: candidateIds, properties: properties)
                    if let matched = copy(of: normalizedMessageId, preferring: mailboxIds, in: fetched.list) {
                        return (matched, changes.finalState ?? fetched.state)
                    }
                }
                return nil
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                // Fall through to secondary fallback Email/query below.
            }
        }

        // Secondary fallback ONLY when preRequestState is absent or server returned cannotCalculateChanges.
        let bracketed = SyncRecordMapper.bracketedMessageID(normalizedMessageId)
        let queryResp = try await client.queryEmails(
            accountId: accountId,
            filter: .or([
                .condition(EmailFilterCondition(header: ["Message-ID", bracketed])),
                .condition(EmailFilterCondition(header: ["Message-ID", normalizedMessageId])),
            ]),
            limit: 10
        )
        guard !queryResp.ids.isEmpty else { return nil }
        let fetched = try await fetchEmailsChunked(ids: queryResp.ids, properties: properties)
        if let matched = copy(of: normalizedMessageId, preferring: mailboxIds, in: fetched.list) {
            return (matched, fetched.state)
        }
        return nil
    }

    /// The email with this Message-ID. A copy that shows the send went out comes first: one in
    /// `mailboxIds`, else one that isn't a draft.
    private func copy(of normalizedMessageId: String, preferring mailboxIds: [String], in emails: [Email]) -> Email? {
        let copies = emails.filter { emailMatchesMessageId($0, normalizedMessageId) }
        return copies.first { email in mailboxIds.contains { email.mailboxIds?[$0] == true } }
            ?? copies.first { $0.keywords?[EmailKeyword.draft] != true }
            ?? copies.first
    }

    /// Those of `submissions` that are for the email sought.
    private func matchSubmissions(
        _ submissions: [EmailSubmission],
        expectedEmailId: String?,
        normalizedMessageId: String
    ) async throws -> [EmailSubmission] {
        if let expectedEmailId {
            let direct = submissions.filter { $0.emailId == expectedEmailId }
            if !direct.isEmpty { return direct }
        }
        let emailIds = Array(Set(submissions.compactMap(\.emailId)))
        guard !emailIds.isEmpty else { return [] }
        let emailsResp = try await fetchEmailsChunked(
            ids: emailIds,
            properties: [EmailProperty.id, EmailProperty.messageId]
        )
        let matchingEmailIds = Set(
            emailsResp.list
                .filter { emailMatchesMessageId($0, normalizedMessageId) }
                .map(\.id)
        )
        return submissions.filter { $0.emailId.map(matchingEmailIds.contains) == true }
    }

    private func emailMatchesMessageId(_ email: Email, _ normalizedTarget: String) -> Bool {
        guard let ids = email.messageId else { return false }
        return ids.contains { SyncRecordMapper.normalizeMessageID($0).caseInsensitiveCompare(normalizedTarget) == .orderedSame }
    }

    func collectAllChanges(
        for dataType: SyncDataType,
        sinceState: String
    ) async throws -> (created: [String], updated: [String], destroyed: [String], finalState: String?) {
        var cursor = sinceState
        var created: [String] = []
        var updated: [String] = []
        var destroyed: [String] = []
        var finalState: String?

        while true {
            let resp: ChangesResponse
            switch dataType {
            case .mailbox:
                resp = try await client.getMailboxChanges(accountId: accountId, sinceState: cursor)
            case .email:
                resp = try await client.getEmailChanges(accountId: accountId, sinceState: cursor)
            case .emailSubmission:
                resp = try await client.getEmailSubmissionChanges(accountId: accountId, sinceState: cursor)
            case .thread:
                resp = try await client.getThreadChanges(accountId: accountId, sinceState: cursor)
            case .identity:
                resp = try await client.getIdentityChanges(accountId: accountId, sinceState: cursor)
            case .contactCard:
                let result = try await client.getContactCardChanges(accountId: accountId, sinceState: cursor)
                guard case .available(let available) = result else {
                    return (created, updated, destroyed, finalState)
                }
                resp = available
            case .olderEmail, .threadSweep:
                return (created, updated, destroyed, finalState)
            }

            created.append(contentsOf: resp.created)
            updated.append(contentsOf: resp.updated)
            destroyed.append(contentsOf: resp.destroyed)
            finalState = resp.newState

            if !resp.hasMoreChanges || resp.newState == cursor {
                break
            }
            cursor = resp.newState
        }

        return (created, updated, destroyed, finalState)
    }

    /// Notes on each send that still waits to hear how it went the submission a sync has brought of it. If that is
    /// canceled and destroyed before the send is looked up, `/changes` need not say that there ever was one.
    /// Every send makes an email of its own, so a submission of it can't be left from an earlier send.
    static func noteSubmissionsOfUnresolvedSends(accountId: String, now: Date, in db: Database) throws {
        for (row, payload) in try unresolvedSends(accountId: accountId, in: db) where payload.serverSubmissionId == nil {
            guard let submissionId = try String.fetchOne(
                db,
                sql: """
                    SELECT s.id FROM emails AS e
                    JOIN email_submissions AS s ON s.accountId = e.accountId AND s.emailId = e.id
                    WHERE e.accountId = ? AND (e.id = ? OR e.messageIdHeader = ?)
                    ORDER BY s.undoStatus = ? LIMIT 1
                """,
                arguments: [
                    accountId, payload.existingServerEmailId,
                    SyncRecordMapper.normalizeMessageID(payload.messageIdHeader), SubmissionUndoStatus.canceled.rawValue,
                ]
            ) else { continue }
            try note(on: row, payload, now: now, in: db) { $0.serverSubmissionId = submissionId }
        }
    }

    /// Notes that the send has been submitted, or may have been. From here on it is not made again unless a lookup
    /// begun after this shows that it can be.
    static func note(
        on row: PendingMutationRecord, _ payload: SubmitEmailPayload, now: Date, in db: Database,
        _ change: (inout SubmitEmailPayload) -> Void
    ) throws {
        var row = row
        var payload = payload
        change(&payload)
        row.payloadJson = StorageJSON.encode(payload)
        if row.parsedState == .queued {
            row.state = PendingMutationState.needsReconcile.rawValue
        }
        row.updatedAt = now.timeIntervalSince1970
        try row.update(db)
    }

    static func unresolvedSends(
        accountId: String, in db: Database
    ) throws -> [(row: PendingMutationRecord, payload: SubmitEmailPayload)] {
        try PendingMutationRecord.fetchAll(
            db,
            sql: "SELECT * FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state IN (?, ?, ?) ORDER BY rowid",
            arguments: [
                accountId, MutationType.submitEmail.rawValue, PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue, PendingMutationState.needsReconcile.rawValue,
            ]
        ).compactMap { row in
            StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson).map { (row, $0) }
        }
    }
}
