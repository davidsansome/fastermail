import Foundation
import Storage
@testable import SyncEngine

/// Inserts `draftSync` rows in a given state, several for one draft included, as ordering tests and
/// installs from before rows were kept to one per draft need.
extension MutationOutbox {
    @discardableResult
    func enqueueDraftSync(payload: DraftSyncPayload) async throws -> PendingMutationRecord {
        let now = configuration.now().timeIntervalSince1970
        return try await database.writer.write { [accountId] db in
            try MutationOutbox.supersedeDraftUploads(accountId: accountId, localDraftId: payload.localDraftId, in: db)
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.draftSync.rawValue,
                targetId: payload.localDraftId,
                payloadJson: StorageJSON.encode(payload),
                createdAt: now,
                updatedAt: now
            )
            try record.insert(db)
            return record
        }
    }

    @discardableResult
    func enqueueDraftSyncNeedsReconcile(
        payload: DraftSyncPayload,
        preRequestState: String?,
        errorDescription: String
    ) async throws -> PendingMutationRecord {
        let now = configuration.now().timeIntervalSince1970
        return try await database.writer.write { [accountId] db in
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.draftSync.rawValue,
                targetId: payload.localDraftId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: payload.messageIdHeader,
                preRequestState: preRequestState,
                state: .needsReconcile,
                lastError: errorDescription,
                createdAt: now,
                updatedAt: now
            )
            try record.insert(db)
            return record
        }
    }
}
