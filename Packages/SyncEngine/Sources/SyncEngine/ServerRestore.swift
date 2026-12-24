import Foundation
import Storage

extension MutationOutbox {
    /// Restores server truth for failed mutations, so optimistic local changes never linger.
    /// Rows stay pending until their refetch succeeds.
    func restoreFailedMutations() async {
        let rows = (try? await database.reader.read { [accountId] db in
            try PendingMutationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ? AND state = ? AND nextAttemptAt IS NOT NULL
                    ORDER BY rowid
                """,
                arguments: [accountId, PendingMutationState.failed.rawValue]
            )
        }) ?? []

        for row in rows {
            guard !Task.isCancelled, !isHaltRequested else { return }
            do {
                try await restoreServerState(for: row)
            } catch {
                switch Self.verdict(on: error) {
                case .unjudged:
                    isHeldUp = true
                    return
                case .serverTrouble:
                    await postponeRestore(of: row)
                    continue
                case .refused: break // Asking again would get the same answer.
                }
            }
            didRestore = true
            try? await database.writer.write { [accountId] db in
                try db.execute(
                    sql: "UPDATE pending_mutations SET nextAttemptAt = NULL WHERE accountId = ? AND id = ? AND state = ?",
                    arguments: [accountId, row.id, PendingMutationState.failed.rawValue]
                )
            }
        }
    }

    /// Only the retry timer reads the time: any flush tries the restore.
    private func postponeRestore(of row: PendingMutationRecord) async {
        let attempt = row.retryCount + 1
        let next = configuration.now().timeIntervalSince1970
            + retryDelay(retryCount: attempt, retryAfter: nil, countsTowardLimit: true)
        try? await database.writer.write { [accountId] db in
            try db.execute(
                sql: "UPDATE pending_mutations SET retryCount = ?, nextAttemptAt = ? WHERE accountId = ? AND id = ? AND state = ?",
                arguments: [attempt, next, accountId, row.id, PendingMutationState.failed.rawValue]
            )
        }
    }

    private func restoreServerState(for row: PendingMutationRecord) async throws {
        guard let type = MutationType(rawValue: row.mutationType) else { return }
        switch type {
        case .emailPatch:
            guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreEmails(rawIds: payload.emailIds)

        case .emailDestroy:
            guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else { return }
            try await database.writer.write { [accountId] db in
                try StaleEmails.queue(accountId: accountId, ids: Set(payload.sparedIds ?? []), in: db)
            }
            let destroyed = Set(payload.destroyedIds ?? [])
            try await refetchAndRestoreEmails(
                rawIds: payload.emailIds.filter { !destroyed.contains($0) } + (payload.restoreIds ?? [])
            )

        case .mailboxUpdate:
            guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreMailbox(rawId: payload.mailboxId)

        case .mailboxDestroy:
            guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else { return }
            try await refetchAndRestoreMailbox(rawId: payload.mailboxId)

        case .mailboxCreate, .draftSync, .submitEmail, .cancelSubmission:
            break
        }
    }

    private func refetchAndRestoreEmails(rawIds: [String]) async throws {
        let resolvedIds = try await database.reader.read { db in
            try rawIds.map { try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db) }
        }
        let limit = await maxObjectsInGet()
        try await FetchGuard.retryingWhileOvertaken(accountId: accountId, database: database) { isCurrent in
            let fetched = try await fetchEmailsChunked(ids: resolvedIds, properties: SyncEmailProperties.metadata)

            let records = fetched.list.map { SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false) }
            let goneIds = fetched.notFound.filter { !Self.isClientGeneratedId($0) }
            // Only a single request's `state` speaks for the whole list.
            let responseState = resolvedIds.count <= limit ? fetched.state : nil
            return try await database.writer.write { [accountId, projector] db in
                guard try isCurrent(db, responseState) else { return false }
                try Self.storeFetched(records, goneIds: goneIds, accountId: accountId, projector: projector, in: db)
                return true
            }
        }
    }

    /// Stores emails as just fetched, without their bodies, with the pending changes on top. Call only if
    /// `FetchGuard.isCurrent`.
    static func storeFetched(
        _ records: [EmailRecord], goneIds: [String] = [], accountId: String, projector: ThreadSummaryProjector,
        in db: Database
    ) throws {
        var affectedThreads = Set<String>()
        for record in records {
            if let threadId = try String.fetchOne(
                db,
                sql: "SELECT threadId FROM emails WHERE accountId = ? AND id = ?",
                arguments: [accountId, record.id]
            ) {
                affectedThreads.insert(threadId)
            }
            try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
            affectedThreads.insert(record.threadId)
        }
        affectedThreads.formUnion(try EmailRecord.deleteEmails(accountId: accountId, ids: goneIds, in: db))
        try MailboxCounts.serverHas(records, in: db)
        try MailboxCounts.serverDestroyed(accountId: accountId, emailIds: goneIds, in: db)
        affectedThreads.formUnion(
            try rebasePendingMutations(onto: .emails(records.map(\.id)), accountId: accountId, in: db)
        )
        if !affectedThreads.isEmpty {
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
    }

    private func refetchAndRestoreMailbox(rawId: String) async throws {
        let resolvedId = try await database.reader.read { db in
            try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: rawId, in: db)
        }
        guard !Self.isClientGeneratedId(resolvedId) else { return }

        try await FetchGuard.retryingWhileOvertaken(.mailbox, accountId: accountId, database: database) { isCurrent in
            let fetched = try await client.getMailboxes(accountId: accountId, ids: [resolvedId])

            return try await database.writer.write { [accountId, projector] db in
                guard try isCurrent(db, fetched.state) else { return false }
                let binsBefore = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
                for serverMb in fetched.list {
                    let existing = try MailboxRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                        arguments: [accountId, serverMb.id]
                    )
                    let record = SyncRecordMapper.mailboxRecord(from: serverMb, accountId: accountId, existing: existing)
                    try record.save(db)
                }
                for goneId in fetched.notFound {
                    try db.execute(
                        sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?", arguments: [accountId, goneId]
                    )
                }
                try Self.rebasePendingMutations(onto: .mailboxes([resolvedId]), accountId: accountId, in: db)
                // `/changes` brings the same mailbox again, but its role is then no longer news.
                try projector.recompute(
                    accountId: accountId,
                    threadIds: ThreadSummaryProjector.threadIds(
                        inBinsChangedSince: binsBefore, accountId: accountId, in: db
                    ),
                    in: db
                )
                return true
            }
        }
    }

    func requeueDirectly(_ row: PendingMutationRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        // Keep existing `nextAttemptAt` backoff rather than clearing it to NULL.
        try await Self.runUninterruptible { [self, database] in
            try await database.writer.write { [self] db in
                guard !isHaltRequested, var row = try Self.current(row, in: db) else { return }
                if row.mutationType == MutationType.draftSync.rawValue, let localDraftId = row.targetId {
                    Self.resetForRequeue(&row, localDraftId: localDraftId, now: now)
                } else {
                    row.state = PendingMutationState.queued.rawValue
                    row.inFlightSince = nil
                    row.updatedAt = now
                }
                try row.update(db)
            }
        }
    }
}
