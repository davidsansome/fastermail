import Foundation
import JMAPClient
import Storage
import Synchronization

extension MutationOutbox {
    /// The failed sends of drafts here, or of emails on the server (`recordConfirmedCancel`). Takes the account and
    /// their IDs.
    static let failedSends = """
        accountId = ? AND mutationType = 'submitEmail' AND state = 'failed'
            AND targetId IN (SELECT value FROM json_each(?))
        """

    /// The unfinished cancels that would record one of these emails as not sent. Takes the same.
    static let cancelsOfEmails = """
        accountId = ? AND mutationType = 'cancelSubmission'
            AND json_extract(payloadJson, '$.unsentEmailId') IN (SELECT value FROM json_each(?))
        """

    /// Queues the removal of server copies of a draft that `replacement` has taken over from, in the write
    /// that records it, so that each is checked like any permanent deletion. Once per copy. Stored copies
    /// still only in Drafts go from here at once.
    /// Call before the draft's row is changed: the copy it names is one of those replaced.
    /// - Returns: whether anything was queued.
    @discardableResult
    static func queueRemovalOfReplacedDrafts(
        of localDraftId: String?,
        alsoAt previousId: String? = nil,
        replacedBy replacement: String?,
        accountId: String,
        now: Double,
        in db: Database
    ) throws -> Bool {
        let storedId = try localDraftId.flatMap {
            try LocalDraftRecord.serverEmailId(accountId: accountId, clientId: $0, in: db)
        }
        var replaced = Set(try resolveMappedIds(
            accountId: accountId, entityType: .email, ids: [storedId, previousId].compactMap { $0 }, in: db
        ))
        replaced.remove("")
        if let replacement {
            replaced.remove(replacement)
        }
        guard !replaced.isEmpty else { return false }
        if let replacement {
            try db.execute(
                sql: "UPDATE pending_mutations SET targetId = ? WHERE \(failedSends)",
                arguments: [replacement, accountId, StorageJSON.encode(replaced.sorted())]
            )
            try db.execute(
                sql: """
                    UPDATE pending_mutations SET payloadJson = json_set(payloadJson, '$.unsentEmailId', ?)
                    WHERE \(cancelsOfEmails)
                """,
                arguments: [replacement, accountId, StorageJSON.encode(replaced.sorted())]
            )
        }
        for json in try String.fetchAll(
            db,
            sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND mutationType = ? AND state <> ?",
            arguments: [accountId, MutationType.emailDestroy.rawValue, PendingMutationState.failed.rawValue]
        ) {
            replaced.subtract(StorageJSON.decode(EmailDestroyPayload.self, from: json)?.emailIds ?? [])
        }
        guard !replaced.isEmpty else { return false }
        try applyAndInsertEmailDestroy(
            accountId: accountId, emailIds: replaced.sorted(), from: .drafts,
            now: Date(timeIntervalSince1970: now), projector: ThreadSummaryProjector(), in: db
        )
        return true
    }

    // MARK: - Draft Uploads

    nonisolated func setWithdrawn(_ isWithdrawn: Bool, draft localDraftId: String) {
        withdrawnDrafts.withLock {
            if isWithdrawn {
                $0.insert(localDraftId)
            } else {
                $0.remove(localDraftId)
            }
        }
    }

    nonisolated func setRetired(_ isRetired: Bool, draft localDraftId: String) {
        retiredDrafts.withLock {
            if isRetired {
                $0.insert(localDraftId)
            } else {
                $0.remove(localDraftId)
                setWithdrawn(false, draft: localDraftId)
            }
        }
    }

    nonisolated func isRetired(_ localDraftId: String) -> Bool {
        retiredDrafts.withLock { $0.contains(localDraftId) }
    }

    private nonisolated func isWithdrawn(_ localDraftId: String) -> Bool {
        withdrawnDrafts.withLock { $0.contains(localDraftId) }
    }

    /// Returns once no upload of the draft is running: its row is `inFlight` from before the request is
    /// built until the outcome is stored.
    func waitForDraftUpload(_ localDraftId: String) async {
        while true {
            let seen = settledUploads
            let isUploading = (try? await database.reader.read { [accountId] db in
                // Not one left behind by a flush that could not store its outcome.
                let live = Self.liveAttemptIds.withLock { $0 }
                return try Self.unresolvedDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db)
                    .contains { $0.parsedState == .inFlight && $0.attemptId.map(live.contains) == true }
            }) ?? false
            guard isUploading else { return }
            // Unless it settled while being read.
            if seen == settledUploads {
                await withCheckedContinuation { uploadWaiters.append($0) }
            }
        }
    }

    func draftUploadSettled() {
        settledUploads += 1
        let waiters = uploadWaiters
        uploadWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Whether a discarded draft's upload may have left a copy on the server, which must not be forgotten.
    func mayOweRemoval(_ row: PendingMutationRecord) async -> Bool {
        guard row.mutationType == MutationType.draftSync.rawValue, let localDraftId = row.targetId else { return false }
        if isWithdrawn(localDraftId) { return true }
        let exists = try? await database.reader.read { [accountId] db in
            try LocalDraftRecord.isStored(accountId: accountId, clientId: localDraftId, in: db)
        }
        return exists == false
    }

    func reconcileDraftSync(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson) else {
            await markFailedShielded(row, error: "Corrupt DraftSyncPayload")
            return
        }

        let normalizedMsgId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader ?? "")
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .email)

        // With no Message-ID nothing was sent: the app stopped before the request was built.
        var found: (email: Email, state: String?)?
        if !normalizedMsgId.isEmpty {
            found = try await findServerEmail(messageId: normalizedMsgId, sinceEmailState: snapshot.state(for: .email))
        }

        // Read only now: the draft may have been sent, discarded or replaced while the lookup was out.
        let (row, localDraftId, draftStillExists, isBeingSent) = try await database.reader.read {
            [accountId, row] db -> (PendingMutationRecord, String, Bool, Bool) in
            var row = row
            row.targetId = try String.fetchOne(
                db,
                sql: "SELECT targetId FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            ) ?? row.targetId
            let localDraftId = row.targetId ?? payload.localDraftId
            let exists = try LocalDraftRecord.isStored(accountId: accountId, clientId: localDraftId, in: db)
            return (row, localDraftId, exists, try Self.hasUnresolvedSend(accountId: accountId, localDraftId: localDraftId, in: db))
        }

        if let found {
            if !isWithdrawn(localDraftId), try await finalizeDraftSync(
                row,
                localDraftId: localDraftId,
                creationId: payload.creationId,
                serverEmailId: found.email.id,
                newState: found.state
            ) {
                return
            }
            // Discarded: the row goes only once the removal is queued.
            _ = try await deletePermanently(emailIds: [found.email.id], from: .drafts)
            try await deleteMutationRow(row)
        } else if isWithdrawn(localDraftId) || !draftStillExists || isBeingSent {
            // A send creates its own email.
            try await deleteMutationRow(row)
        } else {
            try await requeueDirectly(row)
        }
    }

    /// The one way a draft is uploaded. Builds it from `local_drafts` as it is now, and records the
    /// attempt before making it so that reconciliation can look it up.
    func executeDraftSync(_ row: PendingMutationRecord) async throws {
        guard let localDraftId = row.targetId ?? StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson)?.localDraftId else {
            throw SyncEngineError.invalidOperation("Corrupt DraftSyncPayload")
        }
        guard !isWithdrawn(localDraftId) else {
            try await deleteMutationRow(row)
            return
        }

        let creationId = Self.makeClientId(prefix: "draft")
        let now = configuration.now().timeIntervalSince1970
        let attempt = try await database.writer.write {
            [accountId] db -> (LocalDraftRecord, String, IdentityRecord?, ComposeThreadingContext, String)? in
            guard let draft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: localDraftId, in: db),
                  var current = try PendingMutationRecord.fetchOne(accountId: accountId, id: row.id, in: db),
                  try !Self.hasUnresolvedSend(accountId: accountId, localDraftId: localDraftId, in: db) else {
                return nil
            }
            let draftsId = try Self.requiredMailboxId(accountId: accountId, role: StorageConstants.MailboxRole.drafts, in: db)
            // Whoever it is from by now, the draft keeps the address it says. With none, it has no From.
            var sender = try SenderIdentity.find(
                accountId: accountId, chosenId: draft.identityId,
                address: SenderIdentity.address(draft.fromEmail), in: db
            )
            if let address = SenderIdentity.address(draft.fromEmail) {
                sender = sender ?? IdentityRecord(accountId: accountId, id: draft.identityId ?? "", email: address)
                sender?.email = address
            } else if sender?.isWildcard == true {
                sender = nil
            }
            var payload = Self.draftPayload(of: current, localDraftId: localDraftId)
            let threading = try payload.threading ?? DraftSyncManager.resolveThreadingContext(
                accountId: accountId,
                inReplyToEmailId: draft.inReplyToEmailId,
                in: db
            )
            let messageId = DraftSyncManager.generateMessageID(senderEmail: sender?.email)
            payload.sentRevision = payload.revision
            payload.creationId = creationId
            payload.messageIdHeader = messageId
            current.payloadJson = StorageJSON.encode(payload)
            current.messageIdHeader = SyncRecordMapper.normalizeMessageID(messageId)
            current.updatedAt = now
            try current.update(db)
            return (draft, draftsId, sender, threading, messageId)
        }
        guard let (draft, draftsMailboxId, sender, threading, messageId) = attempt else {
            // Being sent, or sent or discarded while this was waiting.
            try await deleteMutationRow(row)
            return
        }

        let messageBuilder = DraftSyncManager(
            accountId: accountId,
            client: client,
            database: database,
            outbox: self,
            configuration: configuration
        )
        let emailCreate = await messageBuilder.buildEmailCreate(
            from: draft,
            identity: sender,
            mailboxId: draftsMailboxId,
            includeBccHeader: true,
            includeDraftKeyword: true,
            threading: threading
        )

        let setArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([
                creationId: try DraftSyncManager.encodeEmailCreateWithMessageId(emailCreate, messageId: messageId),
            ]),
        ]

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let callId = builder.addRaw(method: "Email/set", arguments: setArgs)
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
            throw JMAPError.invalidRequest("Email/set draft create did not return created email")
        }

        // Discarded while the request was out?
        var isKept = false
        if !isWithdrawn(localDraftId) {
            isKept = try await finalizeDraftSync(
                row,
                localDraftId: localDraftId,
                creationId: creationId,
                serverEmailId: created.id,
                newState: response.newState
            )
        }
        if !isKept {
            try await destroyOrphanedDraft(created.id)
            try await deleteMutationRow(row)
        }
    }

    /// Destroys at once, so that it can't be synced back, falling back to the outbox. Throws if neither is
    /// done, so that the row stays and the copy is looked up again.
    private func destroyOrphanedDraft(_ emailId: String) async throws {
        try? await database.writer.write { [accountId, projector] db in
            let threads = try EmailRecord.deleteEmails(accountId: accountId, ids: [emailId], in: db)
            if !threads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: threads, in: db)
            }
        }
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let callId = builder.addRaw(
            method: "Email/set",
            arguments: ["accountId": .string(accountId), "destroy": .array([.string(emailId)])]
        )
        let response: SetResponse<Email>? = try? await client.execute(builder.build()).decodeResponse(
            SetResponse<Email>.self,
            forCallId: callId,
            expectedMethod: "Email/set"
        )
        if response?.destroyed?.contains(emailId) != true {
            _ = try await deletePermanently(emailIds: [emailId], from: .drafts)
        }
    }

    /// Records the server's copy of the draft. The row is done, unless the draft was saved since the
    /// attempt read it and is not being sent: then it is owed again.
    /// - Returns: `false`, having recorded nothing, if the draft is gone.
    private func finalizeDraftSync(
        _ attempted: PendingMutationRecord,
        localDraftId: String,
        creationId: String?,
        serverEmailId: String,
        newState: String?
    ) async throws -> Bool {
        let now = configuration.now().timeIntervalSince1970
        let (isRecorded, removesOldCopy) = try await database.writer.write { [accountId] db -> (Bool, Bool) in
            guard let draft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: localDraftId, in: db) else {
                return (false, false)
            }
            let removes = try Self.queueRemovalOfReplacedDrafts(
                of: localDraftId, replacedBy: serverEmailId, accountId: accountId, now: now, in: db
            )
            if let creationId {
                try Self.remember(.email, serverEmailId, as: creationId, accountId: accountId, now: now, in: db)
            }
            // `updatedAt` is left alone: it says when the content last changed.
            try db.execute(
                sql: "UPDATE local_drafts SET serverEmailId = ? WHERE accountId = ? AND clientId = ?",
                arguments: [serverEmailId, accountId, localDraftId]
            )

            guard var row = try Self.current(attempted, in: db) else { return (true, removes) }
            try Self.dismissUploadFailures(accountId: accountId, localDraftId: localDraftId, in: db)
            let isOutdated = Self.draftPayload(of: row, localDraftId: localDraftId).isOutdated
            if !isOutdated {
                try Self.forgetUploadedFiles(of: draft, in: db)
            }
            if try isOutdated
                && !Self.hasUnresolvedSend(accountId: accountId, localDraftId: localDraftId, in: db) {
                Self.resetForRequeue(&row, localDraftId: localDraftId, now: now)
                row.retryCount = 0
            } else {
                try Self.ack(&row, newState: newState, now: now, in: db)
            }
            row.lastError = nil
            try row.update(db)
            return (true, removes)
        }
        // For the flush under way to take it too.
        if removesOldCopy {
            isFlushRequested = true
        }
        return isRecorded
    }
}
