import Foundation
import GRDB
import JMAPClient
import Storage

/// A draft that owes the server an upload has one unresolved `draftSync` row, which the outbox sends
/// from `local_drafts` as it then is. Direct, queued and relaunched uploads are all that row.
extension MutationOutbox {
    /// Records, in the transaction that saves it, that the draft has content the server lacks.
    static func oweDraftUpload(
        accountId: String,
        localDraftId: String,
        threading: ComposeThreadingContext? = nil,
        notBefore: Double?,
        now: Double,
        in db: Database
    ) throws {
        let rows = try unresolvedDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db)
        for var row in rows {
            var payload = draftPayload(of: row, localDraftId: localDraftId)
            payload.revision = (payload.revision ?? 0) + 1
            payload.threading = threading ?? payload.threading
            row.payloadJson = StorageJSON.encode(payload)
            // A lookup keeps its backoff.
            if row.parsedState != .needsReconcile {
                row.nextAttemptAt = notBefore
                row.lastError = nil
            }
            row.updatedAt = now
            try row.update(db)
        }
        guard rows.isEmpty else { return }
        try PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.draftSync.rawValue,
            targetId: localDraftId,
            payloadJson: StorageJSON.encode(DraftSyncPayload(localDraftId: localDraftId, threading: threading)),
            state: .queued,
            nextAttemptAt: notBefore,
            createdAt: now,
            updatedAt: now
        ).insert(db)
    }

    /// Stores a draft put together outside the database: by a save, a send, or the undo or failure of one.
    /// What the engine decides itself is kept as it is now: the server copy, and which blob each file has.
    /// - Parameter replacedClientId: The draft it is a copy of, if it is not stored itself yet.
    /// - Returns: what was stored; `nil` if a later snapshot of the draft was stored before.
    nonisolated func storeDraft(
        _ snapshot: LocalDraftRecord, replacing replacedClientId: String? = nil, in db: Database
    ) throws -> LocalDraftRecord? {
        var draft = snapshot
        draft.revision = nil
        draft.accountId = accountId
        var stored = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: draft.clientId, in: db)
        if let serverEmailId = stored?.serverEmailId, !serverEmailId.isEmpty {
            draft.serverEmailId = serverEmailId
        }
        if stored == nil, let replacedClientId {
            stored = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: replacedClientId, in: db)
        }
        let revision = snapshot.revision ?? LocalDraftRecord.nextRevision()
        guard draftSnapshots.withLock({ revision >= $0[draft.clientId, default: 0] }) else { return nil }
        // Not before, or a save that fails would shut out the earlier snapshot. The next write begins after.
        db.afterNextTransaction(onCommit: { [self, clientId = draft.clientId] _ in
            draftSnapshots.withLock { $0[clientId] = max($0[clientId, default: 0], revision) }
        })

        var attachments = draft.parsedAttachments
        for index in attachments.indices where attachments[index].localFile != nil {
            attachments[index] = withLatestBlob(attachments[index], stored: stored)
        }
        draft.attachmentsJson = StorageJSON.encode(attachments)
        try draft.save(db)
        return draft
    }

    /// Whether a later snapshot of the draft than this one has been stored.
    nonisolated func isOvertaken(_ snapshot: LocalDraftRecord) -> Bool {
        guard let revision = snapshot.revision else { return false }
        return draftSnapshots.withLock { revision < $0[snapshot.clientId, default: 0] }
    }

    /// The attachment with the latest blob known for its file, or without one if that was lost. Snapshots
    /// are behind, and the stored draft forgets its files once the server has it; `uploadedFiles` doesn't.
    nonisolated func withLatestBlob(
        _ attachment: EmailAttachmentValue, stored: LocalDraftRecord?
    ) -> EmailAttachmentValue {
        guard let file = attachment.localFile else { return attachment }
        var result = attachment
        let others = [
            stored?.parsedAttachments.first { $0.localFile == file }, uploadedFiles.withLock { $0[file] },
        ]
        // A blob is lost before the next one is uploaded.
        for other in others.compactMap({ $0 })
        where ((other.lostBlobs ?? 0), other.isUploaded ? 1 : 0) > ((result.lostBlobs ?? 0), result.isUploaded ? 1 : 0) {
            result.blobId = other.blobId
            result.lostBlobs = other.lostBlobs
            result.size = other.size
        }
        return result
    }

    /// The blobs for whose absence an email was refused. A server may drop an uploaded file once it has been
    /// in no email for an hour.
    static func lostBlobs(in error: any Error) -> Set<String> {
        guard case .setErrors(let notCreated, _, _) = error as? JMAPError else { return [] }
        return Set(notCreated.values.filter { $0.type.rawValue == "blobNotFound" }.flatMap { $0.notFound ?? [] })
    }

    /// Notes that the server has dropped `blobIds`. Those with a file here are uploaded once more, and the
    /// draft after them; if that blob is lost too, the attachment waits for the user, and the failure that
    /// told us stands. Those without one are left as they are.
    static func handleLostBlobs(
        _ blobIds: Set<String>, ofDraft localDraftId: String, accountId: String, now: Double, in db: Database
    ) throws {
        guard !blobIds.isEmpty,
              let draft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: localDraftId, in: db)
        else { return }
        var attachments = draft.parsedAttachments
        let lost = attachments.indices.filter {
            attachments[$0].localFile != nil && blobIds.contains(attachments[$0].blobId)
        }
        guard !lost.isEmpty else { return }
        for index in lost {
            attachments[index].blobId = ""
            attachments[index].lostBlobs = (attachments[index].lostBlobs ?? 0) + 1
        }
        try LocalDraftRecord.setAttachments(attachments, accountId: accountId, clientId: localDraftId, in: db)
        guard !lost.contains(where: { attachments[$0].awaitsRetry }) else { return }
        try oweDraftUpload(accountId: accountId, localDraftId: localDraftId, notBefore: nil, now: now, in: db)
        try dismissUploadFailures(accountId: accountId, localDraftId: localDraftId, in: db)
    }

    /// The server has a copy of the draft as it is stored, so the files of its attachments may go.
    static func forgetUploadedFiles(of draft: LocalDraftRecord, in db: Database) throws {
        var attachments = draft.parsedAttachments
        guard attachments.contains(where: { $0.localFile != nil && $0.isUploaded }) else { return }
        for index in attachments.indices where attachments[index].isUploaded {
            attachments[index].localFile = nil
            attachments[index].lostBlobs = nil
        }
        try LocalDraftRecord.setAttachments(attachments, accountId: draft.accountId, clientId: draft.clientId, in: db)
    }

    /// Makes what the draft owes due at once.
    static func hastenDraftUpload(
        accountId: String,
        localDraftId: String,
        threading: ComposeThreadingContext?,
        in db: Database
    ) throws {
        for var row in try unresolvedDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db) {
            if let threading {
                var payload = draftPayload(of: row, localDraftId: localDraftId)
                payload.threading = threading
                row.payloadJson = StorageJSON.encode(payload)
            }
            row.nextAttemptAt = nil
            try row.update(db)
        }
    }

    /// Puts an upload back in the queue as if it had never been attempted, so that nothing of the old
    /// attempt is taken for the next one's.
    static func resetForRequeue(_ row: inout PendingMutationRecord, localDraftId: String, now: Double) {
        var payload = draftPayload(of: row, localDraftId: localDraftId)
        payload.sentRevision = nil
        payload.creationId = nil
        payload.messageIdHeader = nil
        row.payloadJson = StorageJSON.encode(payload)
        row.messageIdHeader = nil
        row.preRequestState = nil
        row.attemptId = nil
        row.inFlightSince = nil
        row.state = PendingMutationState.queued.rawValue
        row.updatedAt = now
    }

    /// Whether a send of the draft is yet to be resolved. It carries the draft, so no upload may start.
    static func hasUnresolvedSend(accountId: String, localDraftId: String, in db: Database) throws -> Bool {
        try Int.fetchOne(
            db,
            sql: """
                SELECT 1 FROM pending_mutations
                WHERE accountId = ? AND targetId = ? AND mutationType = ? AND state IN (?, ?, ?)
            """,
            arguments: [
                accountId,
                localDraftId,
                MutationType.submitEmail.rawValue,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        ) != nil
    }

    /// For a send just recorded: drops the queued uploads, and has one in doubt looked up at once, as the
    /// send waits for it. That an earlier one failed is no news any more: `failures`, which this send is made
    /// for, one of the draft, or one of its server copy.
    static func makeWayForSend(
        accountId: String, localDraftId: String, instead failures: Set<String> = [], in db: Database
    ) throws {
        try supersedeDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db)
        try hastenDraftUpload(accountId: accountId, localDraftId: localDraftId, threading: nil, in: db)
        try db.execute(
            sql: "UPDATE pending_mutations SET attemptId = NULL WHERE \(failedSends) AND attemptId = ?",
            arguments: [accountId, StorageJSON.encode([localDraftId]), unreportedFailureMarker]
        )
        let serverEmailId = try LocalDraftRecord.serverEmailId(accountId: accountId, clientId: localDraftId, in: db)
        if let serverEmailId, !serverEmailId.isEmpty {
            try forgetUnsent(emailIds: [serverEmailId], accountId: accountId, in: db)
        }
        try db.execute(
            sql: """
                DELETE FROM pending_mutations
                WHERE accountId = ? AND state = 'failed' AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(failures.sorted())]
        )
    }

    /// That these emails on the server weren't sent is no news any more, nor if the cancel that would record it is
    /// still to be finished.
    static func forgetUnsent(emailIds: [String], accountId: String, in db: Database) throws {
        let ids = StorageJSON.encode(emailIds)
        try db.execute(sql: "DELETE FROM pending_mutations WHERE \(failedSends)", arguments: [accountId, ids])
        try db.execute(
            sql: """
                UPDATE pending_mutations SET payloadJson = json_set(payloadJson, '$.isUnsentSettled', json('true'))
                WHERE \(cancelsOfEmails)
            """,
            arguments: [accountId, ids]
        )
    }

    /// Drops the uploads a send or discard makes pointless, and those done with. One that may have reached
    /// the server stays, to be looked up, or its copy would be left in Drafts.
    static func supersedeDraftUploads(accountId: String, localDraftId: String, in db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM pending_mutations
                WHERE accountId = ? AND mutationType = ? AND targetId = ?
                  AND (state IN (?, ?) OR (state = ? AND messageIdHeader IS NULL))
            """,
            arguments: [
                accountId,
                MutationType.draftSync.rawValue,
                localDraftId,
                PendingMutationState.queued.rawValue,
                PendingMutationState.acked.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        )
        try dismissUploadFailures(accountId: accountId, localDraftId: localDraftId, in: db)
    }

    /// An earlier upload's failure is no news once something newer has taken its place.
    static func dismissUploadFailures(accountId: String, localDraftId: String, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE pending_mutations SET attemptId = NULL
                WHERE accountId = ? AND mutationType = ? AND targetId = ? AND state = ? AND attemptId = ?
            """,
            arguments: [
                accountId,
                MutationType.draftSync.rawValue,
                localDraftId,
                PendingMutationState.failed.rawValue,
                unreportedFailureMarker,
            ]
        )
    }

    /// Hands an upload in doubt to the draft that replaces this one: the lookup then finds its server copy,
    /// which the new draft's upload replaces.
    static func moveUploadsInDoubt(accountId: String, from oldId: String, to newId: String, in db: Database) throws {
        for var row in try unresolvedDraftUploads(accountId: accountId, localDraftId: oldId, in: db)
        where row.parsedState == .needsReconcile && row.messageIdHeader != nil {
            var payload = draftPayload(of: row, localDraftId: oldId)
            payload.localDraftId = newId
            row.targetId = newId
            row.payloadJson = StorageJSON.encode(payload)
            try row.update(db)
        }
    }

    static func unresolvedDraftUploads(
        accountId: String,
        localDraftId: String,
        in db: Database
    ) throws -> [PendingMutationRecord] {
        try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ? AND mutationType = ? AND targetId = ? AND state IN (?, ?, ?)
                ORDER BY rowid
            """,
            arguments: [
                accountId,
                MutationType.draftSync.rawValue,
                localDraftId,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        )
    }

    static func draftPayload(of row: PendingMutationRecord, localDraftId: String) -> DraftSyncPayload {
        StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson)
            ?? DraftSyncPayload(localDraftId: localDraftId)
    }
}
