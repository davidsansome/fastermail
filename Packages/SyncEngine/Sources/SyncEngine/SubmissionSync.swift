import Foundation
import JMAPClient
import Storage

extension DeltaSyncCoordinator {
    func syncSubmissionChanges(
        syncStartedAt: Double,
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<EmailSubmission>?
    ) async throws -> (updated: Int, scheduledFinalized: Int, recalculated: Bool) {
        guard var sinceState = try await readStateToken(for: .emailSubmission), !sinceState.isEmpty else {
            return try await syncAllSubmissions(syncStartedAt: syncStartedAt, maxObjectsInGet: maxObjectsInGet)
        }

        var totalUpdated = 0
        var totalFinalized = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil

        while true {
            let page = next
            next = nil
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getEmailSubmissionChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                var all = try await syncAllSubmissions(syncStartedAt: syncStartedAt, maxObjectsInGet: maxObjectsInGet)
                all.scheduledFinalized += totalFinalized
                return all
            }

            let fetchIds = page?.fetched == nil ? Array(Set(changes.created + changes.updated)) : []
            var fetched: [EmailSubmission] = page?.fetched?.list ?? []
            var goneIds: [String] = page?.fetched?.notFound ?? []
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let resp = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
                fetched.append(contentsOf: resp.list)
                goneIds.append(contentsOf: resp.notFound)
            }

            let isFinalPage = !changes.hasMoreChanges || changes.newState == sinceState
            let finalized = try await applySubmissions(
                fetched,
                destroyedIds: changes.destroyed + goneIds,
                previousState: sinceState,
                newState: changes.newState,
                syncStartedAt: syncStartedAt,
                isFullReconcile: false,
                isFinalPage: isFinalPage
            )
            totalUpdated += fetched.count
            totalFinalized += finalized

            if isFinalPage {
                break
            }
            sinceState = changes.newState
        }

        totalFinalized += try await reconcilePendingSubmissions(
            onlyOverdue: true,
            syncStartedAt: syncStartedAt,
            maxObjectsInGet: maxObjectsInGet
        )
        return (totalUpdated, totalFinalized, false)
    }

    /// For when there is no state to ask for changes since.
    private func syncAllSubmissions(
        syncStartedAt: Double, maxObjectsInGet: Int
    ) async throws -> (updated: Int, scheduledFinalized: Int, recalculated: Bool) {
        let all = try await fetchAllSubmissions()
        let finalized = try await applySubmissions(
            all.list,
            destroyedIds: [],
            previousState: nil,
            newState: all.state,
            syncStartedAt: syncStartedAt,
            isFullReconcile: true,
            isFinalPage: true
        )
        let reconciled = try await reconcilePendingSubmissions(
            onlyOverdue: false,
            syncStartedAt: syncStartedAt,
            maxObjectsInGet: maxObjectsInGet
        )
        return (all.list.count, finalized + reconciled, true)
    }

    /// Re-checks locally `pending` submissions with the server, deleting those it no longer has.
    ///
    /// Servers may destroy a submission once it is sent. If it was created and destroyed between two syncs,
    /// `EmailSubmission/changes` can omit it entirely, which would leave the row written by `send` pending forever.
    /// `onlyOverdue` limits the check to rows whose send time has passed, so most syncs make no extra request.
    /// Returns the number of submissions found to be finalized.
    private func reconcilePendingSubmissions(
        onlyOverdue: Bool,
        syncStartedAt: Double,
        maxObjectsInGet: Int
    ) async throws -> Int {
        let cutoff = onlyOverdue ? configuration.now().timeIntervalSince1970 : Double.greatestFiniteMagnitude
        let ids = try await database.reader.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM email_submissions
                    WHERE accountId = ? AND undoStatus = ? AND COALESCE(sendAt, updatedAt) <= ?
                """,
                arguments: [accountId, SubmissionUndoStatus.pending.rawValue, cutoff]
            )
        }
        guard !ids.isEmpty else { return 0 }

        var changed: [EmailSubmission] = []
        var goneIds: [String] = []
        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: maxObjectsInGet) {
            let resp = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
            changed.append(contentsOf: resp.list.filter { $0.undoStatus != .pending })
            goneIds.append(contentsOf: resp.notFound)
        }
        guard !changed.isEmpty || !goneIds.isEmpty else { return 0 }

        return try await applySubmissions(
            changed,
            destroyedIds: goneIds,
            previousState: nil,
            newState: nil,
            syncStartedAt: syncStartedAt,
            isFullReconcile: false,
            isFinalPage: false
        )
    }

    /// Applies fetched `EmailSubmission` updates and detects scheduled submissions that transitioned
    /// to `undoStatus == .final`, enqueueing a patch moving the email out of `scheduled`, adding `sent`,
    /// and clearing `$draft`.
    func applySubmissions(
        _ submissions: [EmailSubmission],
        destroyedIds: [String],
        previousState: String?,
        newState: String?,
        syncStartedAt: Double,
        isFullReconcile: Bool,
        isFinalPage: Bool
    ) async throws -> Int {
        // The state token and the moves it calls for are separate writes; cancelling between them
        // would lose the moves.
        try await MutationOutbox.runUninterruptible {
            try await self.storeSubmissions(
                submissions,
                destroyedIds: destroyedIds,
                previousState: previousState,
                newState: newState,
                syncStartedAt: syncStartedAt,
                isFullReconcile: isFullReconcile,
                isFinalPage: isFinalPage
            )
        }
    }

    private func storeSubmissions(
        _ submissions: [EmailSubmission],
        destroyedIds: [String],
        previousState: String?,
        newState: String?,
        syncStartedAt: Double,
        isFullReconcile: Bool,
        isFinalPage: Bool
    ) async throws -> Int {
        let now = configuration.now()

        let emailsNeedingFinalizedMove: [(emailId: String, scheduledId: String?, draftsId: String?, sentId: String)] =
            try await database.writer.write { db in
                let scheduledId = try MutationOutbox.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.scheduled, in: db)
                let draftsId = try MutationOutbox.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.drafts, in: db)
                let sentId = try MutationOutbox.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.sent, in: db)

                var toFinalize: [(String, String?, String?, String)] = []

                for sub in submissions {
                    let existing = try EmailSubmissionRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM email_submissions WHERE accountId = ? AND id = ?",
                        arguments: [accountId, sub.id]
                    )

                    let newRecord = SyncRecordMapper.submissionRecord(from: sub, accountId: accountId, now: now)
                    try newRecord.save(db)

                    // Check if a scheduled submission transitioned to `undoStatus == "final"`.
                    if sub.undoStatus == .final, let emailId = sub.emailId, !emailId.isEmpty, let sentId {
                        let wasPending = existing?.parsedUndoStatus == .pending
                        let email = try EmailFlags.fetch(accountId: accountId, ids: [emailId], in: db).first
                        let inScheduled = scheduledId.map { email?.mailboxIds.contains($0) == true } ?? false
                        let inDrafts = draftsId.map { email?.mailboxIds.contains($0) == true } ?? false
                        let isDraftKeyword = email?.keywords[EmailKeyword.draft] == true
                        let notYetSent = email?.mailboxIds.contains(sentId) != true

                        if wasPending || inScheduled || (inDrafts && isDraftKeyword && notYetSent) {
                            // Only enqueue if email still needs moving out of scheduled/drafts into sent or clearing $draft.
                            // Merely not being in Sent isn't enough: the user may have trashed or archived it since.
                            if inScheduled || inDrafts || isDraftKeyword {
                                toFinalize.append((emailId, inScheduled ? scheduledId : nil, inDrafts ? draftsId : nil, sentId))
                            }
                        }
                    }
                }

                // While those destroyed are still stored.
                try MutationOutbox.noteSubmissionsOfUnresolvedSends(accountId: accountId, now: now, in: db)
                for destroyedId in destroyedIds {
                    try db.execute(
                        sql: "DELETE FROM email_submissions WHERE accountId = ? AND id = ?",
                        arguments: [accountId, destroyedId]
                    )
                }

                if let newState, !newState.isEmpty {
                    try Self.saveSyncState(
                        accountId: accountId,
                        dataType: .emailSubmission,
                        stateToken: newState,
                        oldestEagerSyncDate: nil,
                        now: now,
                        in: db
                    )
                }

                try MutationOutbox.pruneCaughtUpAckedMutations(
                    accountId: accountId,
                    dataType: .emailSubmission,
                    previousSyncState: previousState,
                    currentSyncState: newState,
                    deltaRequestStartedAt: syncStartedAt,
                    isFullReconcile: isFullReconcile,
                    isFinalPage: isFinalPage,
                    now: now,
                    in: db
                )

                return toFinalize
            }

        var finalizedCount = 0
        for item in emailsNeedingFinalizedMove {
            var patch = PatchObject()
            if let scheduledId = item.scheduledId {
                patch.setMailbox(scheduledId, included: false)
            }
            if let draftsId = item.draftsId {
                patch.setMailbox(draftsId, included: false)
            }
            patch.setMailbox(item.sentId, included: true)
            patch.setKeyword(EmailKeyword.draft, present: false)

            _ = try await outbox.enqueueEmailPatch(emailIds: [item.emailId], patch: patch)
            finalizedCount += 1
        }

        return finalizedCount
    }

    func fetchAllSubmissions() async throws -> GetResponse<EmailSubmission> {
        do {
            return try await client.getEmailSubmissions(accountId: accountId, ids: nil)
        } catch JMAPError.methodError {
            // Some servers reject ids: null on EmailSubmission/get; fall back to query + get. The state is read
            // first, so that `/changes` reports whatever happens meanwhile.
            let state = try await client.getEmailSubmissions(accountId: accountId, ids: []).state
            let ids = try await client.listSubmissionIds(accountId: accountId)
            let list = ids.isEmpty ? [] : try await client.getEmailSubmissions(accountId: accountId, ids: ids).list
            return GetResponse(accountId: accountId, state: state, list: list)
        }
    }
}
