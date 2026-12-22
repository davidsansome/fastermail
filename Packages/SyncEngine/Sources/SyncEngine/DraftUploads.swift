import Foundation
import GRDB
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
    /// send waits for it.
    static func makeWayForSend(accountId: String, localDraftId: String, in db: Database) throws {
        try supersedeDraftUploads(accountId: accountId, localDraftId: localDraftId, in: db)
        try hastenDraftUpload(accountId: accountId, localDraftId: localDraftId, threading: nil, in: db)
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
