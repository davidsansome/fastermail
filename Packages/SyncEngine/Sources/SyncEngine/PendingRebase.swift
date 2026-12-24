import Foundation
import Storage

extension MutationOutbox {
    // MARK: - Rebase & Acked Mutation Pruning (Called Inside DeltaSync Write Transactions)

    /// Prunes `acked` mutations for `dataType` whose server state has now been observed in `sync_states`,
    /// keeping un-caught-up `acked` mutations alive so rebase prevents optimistic UI flicker.
    /// Time-based pruning only runs when `isFinalPage == true` (`!changes.hasMoreChanges`) so mid-pagination
    /// pages never prematurely prune an acked row and cause UI flicker.
    ///
    /// A state that has a change also has every change acknowledged before that one was sent (`ackedOrder`,
    /// `sentAfter`), so those go with it. Left behind, one of them would be put back on top of its successor:
    /// read, then unread, both sent during one sync, would end as read, for good once `/changes` has nothing
    /// more to say about the email.
    ///
    /// Returns the stored emails (for `.mailbox`, the mailboxes) that rows of any type touched and that may be out
    /// of date, as those rows went without the state being known to be the one right after them. If another client
    /// undid such a change before an earlier sync heard of either, it was put back on top of what that sync brought.
    /// So one that this sync doesn't bring has to be asked for again.
    @discardableResult
    public static func pruneCaughtUpAckedMutations(
        accountId: String,
        dataType: SyncDataType,
        previousSyncState: String?,
        currentSyncState: String?,
        deltaRequestStartedAt: Double?,
        isFullReconcile: Bool = false,
        isFinalPage: Bool = true,
        now: Date = Date(),
        in db: Database
    ) throws -> Set<String> {
        let ackedRows = try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ? AND state = ?
            """,
            arguments: [accountId, PendingMutationState.acked.rawValue]
        ).filter { MutationType(rawValue: $0.mutationType)?.syncDataType == dataType }
        var caughtUp = Set<String>()
        /// The state has everything acknowledged up to here.
        var reached: Int64 = 0

        for row in ackedRows {
            // A send's row is what Undo goes by, so it stays until the mail is really released.
            if row.mutationType == MutationType.submitEmail.rawValue, try isStillHeld(row, now: now, in: db) {
                continue
            }

            let isCaughtUp: Bool
            if isFullReconcile {
                if let startedAt = deltaRequestStartedAt {
                    isCaughtUp = startedAt >= row.updatedAt
                } else {
                    isCaughtUp = true
                }
            } else if let acked = row.ackedNewState, !acked.isEmpty {
                if currentSyncState == acked || previousSyncState == acked {
                    // Exact state token match is safe to prune on any page.
                    isCaughtUp = true
                } else if isFinalPage,
                          let startedAt = deltaRequestStartedAt,
                          startedAt >= row.updatedAt,
                          let currentSyncState,
                          !currentSyncState.isEmpty,
                          currentSyncState != row.preRequestState
                {
                    // Delta sync started AFTER this mutation was acked, reached the final page,
                    // and advanced past preRequestState.
                    isCaughtUp = true
                } else {
                    isCaughtUp = false
                }
            } else if isFinalPage {
                // No ackedNewState recorded; prune once the final page of a delta sync started after ack finishes.
                if let startedAt = deltaRequestStartedAt {
                    isCaughtUp = startedAt >= row.updatedAt
                } else {
                    isCaughtUp = true
                }
            } else {
                isCaughtUp = false
            }

            guard isCaughtUp else { continue }
            caughtUp.insert(row.id)
            // One acknowledged without a state changed nothing, and proves nothing about the others.
            if row.ackedNewState?.isEmpty == false, let sentAfter = row.sentAfter {
                reached = max(reached, sentAfter)
            }
        }

        var unsure = Set<String>()
        for row in ackedRows {
            // Sends aren't put back on top of anything, and stay while they can be undone.
            let isReached = dataType != .emailSubmission && row.ackedOrder.map { $0 <= reached } ?? false
            guard isReached || caughtUp.contains(row.id) else { continue }
            try db.execute(
                sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            )
            let isExact = row.ackedNewState.map { $0 == currentSyncState || $0 == previousSyncState } ?? false
            let footprint = MutationFootprint(type: MutationType(rawValue: row.mutationType), payloadJson: row.payloadJson)
            // A deletion may take several requests, and the state is that of the last.
            for object in (isExact ? [] : footprint.changes) + footprint.spared {
                switch object {
                case .email(let id) where dataType == .email:
                    unsure.insert(try resolveMappedId(accountId: accountId, entityType: .email, id: id, in: db))
                case .mailbox(let id) where dataType == .mailbox:
                    unsure.insert(try resolveMappedId(accountId: accountId, entityType: .mailbox, id: id, in: db))
                default:
                    // Nothing is put on top of the server's copy of a draft.
                    break
                }
            }
        }
        guard !unsure.isEmpty else { return [] }
        return try String.fetchSet(
            db,
            sql: """
                SELECT id FROM \(dataType == .mailbox ? "mailboxes" : "emails")
                WHERE accountId = ? AND id NOT GLOB 'c-*' AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(Array(unsure))]
        )
    }

    private static func isStillHeld(_ row: PendingMutationRecord, now: Date, in db: Database) throws -> Bool {
        guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson),
              let releaseAt = payload.sendMode.releaseAt, releaseAt > now,
              let submissionId = payload.serverSubmissionId
        else { return false }
        let status = try String.fetchOne(
            db,
            sql: "SELECT undoStatus FROM email_submissions WHERE accountId = ? AND id = ?",
            arguments: [row.accountId, submissionId]
        )
        return status == nil || status == SubmissionUndoStatus.pending.rawValue
    }

    /// The rows a write has just replaced with the server's, and so need the pending changes put back on top.
    public enum RebaseScope: Sendable {
        case everything
        case emails([String])
        case mailboxes([String])
    }

    /// Puts the pending changes (`queued`, `inFlight`, `needsReconcile`, and un-caught-up `acked`) back on top of
    /// what the caller's write transaction has stored, and returns the `threadId`s of the emails concerned, for
    /// `ThreadSummaryProjector.recompute(...)`. Only what comes out different is written.
    ///
    /// A pending change is applied in the write that queues it, and again in every write that replaces a row it
    /// touches. So at each commit all stored rows have all pending changes on them, and only the rows just
    /// written can lack any: `scope` need name no others. That holds for mail that arrives late, whose first row
    /// is such a write, but not once an ID in the pending changes means something else, as when a new mailbox
    /// gets its server ID: that takes `.everything`.
    @discardableResult
    public static func rebasePendingMutations(
        onto scope: RebaseScope,
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        switch scope {
        case .everything:
            let threads = try rebaseEmails(nil, accountId: accountId, in: db)
            try rebaseMailboxes(nil, accountId: accountId, in: db)
            return threads
        case .emails(let ids):
            return try rebaseEmails(ids, accountId: accountId, in: db)
        case .mailboxes(let ids):
            try rebaseMailboxes(Set(ids), accountId: accountId, in: db)
            return []
        }
    }

    private static let activeStatesSQL = [PendingMutationState.queued, .inFlight, .needsReconcile, .acked]
        .map { "'\($0.rawValue)'" }.joined(separator: ", ")

    /// `written`: `nil` for all stored mail.
    private static func rebaseEmails(_ written: [String]?, accountId: String, in db: Database) throws -> Set<String> {
        var arguments: StatementArguments = [
            accountId, MutationType.emailPatch.rawValue, MutationType.emailDestroy.rawValue,
        ]
        var namesWritten = ""
        if let written {
            guard !written.isEmpty else { return [] }
            // A row may name an email by the ID it had before the server gave it one.
            let clientIds = try String.fetchAll(
                db,
                sql: """
                    SELECT clientId FROM id_mappings
                    WHERE accountId = ? AND entityType = ? AND serverId IN (SELECT value FROM json_each(?))
                """,
                arguments: [accountId, IDMappingEntityType.email.rawValue, StorageJSON.encode(written)]
            )
            // Looked for by SQLite, as decoding hundreds of payloads for each page of a sync takes longer.
            namesWritten = """
                AND CASE WHEN json_valid(payloadJson) THEN EXISTS (
                    SELECT value FROM json_each(payloadJson, '$.emailIds') WHERE value IN (SELECT value FROM json_each(?))
                    UNION ALL
                    SELECT value FROM json_each(payloadJson, '$.sparedIds') WHERE value IN (SELECT value FROM json_each(?))
                ) END
            """
            let names = StorageJSON.encode(written + clientIds)
            arguments += [names, names]
        }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT mutationType, targetId, payloadJson FROM pending_mutations
                WHERE accountId = ? AND state IN (\(activeStatesSQL)) AND mutationType IN (?, ?)
                \(namesWritten)
                ORDER BY rowid
            """,
            arguments: arguments
        )

        let writtenIds = written.map(Set.init)
        var changes: [(change: FlagChange, emailIds: [String])] = []
        func add(_ change: FlagChange, to rawIds: [String]) throws {
            let ids = try resolveMappedIds(accountId: accountId, entityType: .email, ids: rawIds, in: db)
            changes.append((change, writtenIds.map { ids.filter($0.contains) } ?? ids))
        }
        for row in rows {
            switch MutationType(rawValue: row["mutationType"]) {
            case .emailPatch:
                guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row["payloadJson"]) else { continue }
                let patch = try resolvePatchObjectMailboxIds(accountId: accountId, patches: payload.patches, in: db)
                try add(FlagChange(patch), to: payload.emailIds)
            case .emailDestroy:
                guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row["payloadJson"]) else { continue }
                let sources = try destroySources(payload, targetId: row["targetId"], accountId: accountId, in: db)
                try add(.leave(sources), to: payload.emailIds)
                // For these it has come down to an ordinary change of mailboxes.
                let left = Dictionary(uniqueKeysWithValues: sources.map { ($0, false) })
                try add(.patch(keywords: [:], mailboxIds: left), to: payload.sparedIds ?? [])
            default:
                continue
            }
        }
        return try applyLocally(changes, accountId: accountId, in: db)
    }

    /// `written`: `nil` for all stored mailboxes.
    private static func rebaseMailboxes(_ written: Set<String>?, accountId: String, in db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT mutationType, payloadJson FROM pending_mutations
                WHERE accountId = ? AND state IN (\(activeStatesSQL)) AND mutationType IN (?, ?, ?)
                ORDER BY rowid
            """,
            arguments: [
                accountId, MutationType.mailboxCreate.rawValue, MutationType.mailboxUpdate.rawValue,
                MutationType.mailboxDestroy.rawValue,
            ]
        )
        var created: [MailboxCreatePayload] = []
        // The last change to each wins.
        var names: [String: String] = [:]
        var parents: [String: String?] = [:]
        var destroyed = Set<String>()
        func resolve(_ id: String) throws -> String {
            try resolveMappedId(accountId: accountId, entityType: .mailbox, id: id, in: db)
        }

        for row in rows {
            switch MutationType(rawValue: row["mutationType"]) {
            case .mailboxCreate:
                guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row["payloadJson"]) else { continue }
                // Once it has a server ID, the server's row takes its place.
                if try resolve(payload.clientId) == payload.clientId {
                    created.append(payload)
                }
            case .mailboxUpdate:
                guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row["payloadJson"]) else { continue }
                let id = try resolve(payload.mailboxId)
                guard written?.contains(id) ?? true else { continue }
                if case .string(let name) = payload.patches["name"] {
                    names[id] = name
                }
                if let parent = payload.patches["parentId"] {
                    if case .string(let parentId) = parent {
                        parents[id] = .some(try resolve(parentId))
                    } else {
                        parents[id] = .some(nil)
                    }
                }
            case .mailboxDestroy:
                guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row["payloadJson"]) else { continue }
                destroyed.insert(try resolve(payload.mailboxId))
            default:
                continue
            }
        }

        for payload in created where !destroyed.contains(payload.clientId) {
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT 1 FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, payload.clientId]
            ) != nil
            guard !exists else { continue }
            try MailboxRecord(
                accountId: accountId,
                id: payload.clientId,
                name: payload.name,
                parentId: payload.parentId,
                role: nil,
                sortOrder: payload.sortOrder ?? 0,
                localColor: payload.localColor,
                isSubscribed: payload.isSubscribed,
                sidebarVisibility: payload.sidebarVisibility ?? .alwaysShow
            ).insert(db)
        }
        for (id, name) in names {
            try db.execute(
                sql: "UPDATE mailboxes SET name = ?1 WHERE accountId = ?2 AND id = ?3 AND name IS NOT ?1",
                arguments: [name, accountId, id]
            )
        }
        for (id, parentId) in parents {
            try db.execute(
                sql: "UPDATE mailboxes SET parentId = ?1 WHERE accountId = ?2 AND id = ?3 AND parentId IS NOT ?1",
                arguments: [parentId, accountId, id]
            )
        }
        for id in destroyed {
            try db.execute(sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?", arguments: [accountId, id])
        }
    }
}
