import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
    /// Permanently deletes emails locally and enqueues `Email/set destroy`.
    @discardableResult
    public func deletePermanently(emailIds: [String], from source: DeletionSource) async throws -> PendingMutationRecord? {
        let uniqueIds = Array(Set(emailIds)).sorted()
        guard !uniqueIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { [accountId, projector] db in
            try Self.applyAndInsertEmailDestroy(
                accountId: accountId, emailIds: uniqueIds, from: source, now: now, projector: projector, in: db
            )
        }
    }

    @discardableResult
    static func applyAndInsertEmailDestroy(
        accountId: String,
        emailIds: [String],
        from source: DeletionSource,
        now: Date,
        projector: ThreadSummaryProjector,
        in db: Database
    ) throws -> PendingMutationRecord {
        let sources: Set<String> = switch source {
        case .mailbox(let mailboxId): [mailboxId]
        case .trashAndSpam: try discardMailboxIds(accountId: accountId, roles: binRoles, in: db)
        case .drafts: try discardMailboxIds(accountId: accountId, roles: [draftsRole], in: db)
        }
        let resolvedIds = try resolveMappedIds(accountId: accountId, entityType: .email, ids: emailIds, in: db)

        let record = PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.emailDestroy.rawValue,
            targetId: emailIds.count == 1 ? emailIds[0] : nil,
            payloadJson: StorageJSON.encode(
                EmailDestroyPayload(emailIds: emailIds, fromMailboxIds: sources.sorted())
            ),
            state: .queued,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
        try MailboxCounts.remember(accountId: accountId, mutationId: record.id, emailIds: resolvedIds, in: db)
        // Whoever deletes it need not hear that it wasn't sent.
        try forgetUnsent(emailIds: resolvedIds, accountId: accountId, in: db)
        let affectedThreads = try applyDestroyLocally(accountId: accountId, ids: resolvedIds, from: sources, in: db)
        if !affectedThreads.isEmpty {
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }

        try record.insert(db)
        return record
    }

    static let binRoles = [StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
    static let draftsRole = StorageConstants.MailboxRole.drafts

    static func discardMailboxIds(accountId: String, roles: [String], in db: Database) throws -> Set<String> {
        Set(try roles.compactMap { try mailboxId(accountId: accountId, role: $0, in: db) })
    }

    /// Where a destroy row's mail is being deleted from, also for rows that don't say.
    static func destroySources(
        _ payload: EmailDestroyPayload, targetId: String?, accountId: String, in db: Database
    ) throws -> Set<String> {
        if let from = payload.fromMailboxIds { return Set(from) }
        // Older "empty" rows name their mailbox in `targetId`. An email's ID may equal some other
        // mailbox's, so only Trash and Spam count.
        if let targetId, try discardMailboxIds(accountId: accountId, roles: binRoles, in: db).contains(targetId) {
            return [targetId]
        }
        return try discardMailboxIds(accountId: accountId, roles: binRoles + [draftsRole], in: db)
    }

    /// The local half of a destroy (`FlagChange.leave`), returning the threads of the stored emails.
    private static func applyDestroyLocally(
        accountId: String, ids: [String], from sources: Set<String>, in db: Database
    ) throws -> Set<String> {
        try applyLocally([(.leave(sources), ids)], accountId: accountId, in: db)
    }

    /// Empties a `trash` or `junk` mailbox by permanently destroying all emails inside it in batches.
    @discardableResult
    public func emptyMailbox(role: String) async throws -> [PendingMutationRecord] {
        let lowerRole = role.lowercased()
        guard lowerRole == StorageConstants.MailboxRole.trash || lowerRole == StorageConstants.MailboxRole.junk else {
            throw SyncEngineError.emptyMailboxForbidden(role)
        }
        let mailboxId = try await database.reader.read { db in
            try Self.requiredMailboxId(accountId: accountId, role: lowerRole, in: db)
        }
        return try await emptyMailbox(mailboxId: mailboxId)
    }

    /// Empties the specified mailbox after verifying its role is `trash` or `junk`.
    /// The stored mail leaves the list at once. Then the server is asked (best effort) for the rest, so that
    /// mail older than the stored window is purged too. Nothing is destroyed without the check in
    /// `executeEmailDestroy`.
    @discardableResult
    public func emptyMailbox(mailboxId: String) async throws -> [PendingMutationRecord] {
        let now = configuration.now()

        let (localIds, held) = try await database.writer.write { db -> ([String], [PendingMutationRecord]) in
            guard let mailbox = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, mailboxId]
            ) else {
                throw SyncEngineError.mailboxNotFound(mailboxId)
            }
            guard mailbox.isTrashOrJunk else {
                throw SyncEngineError.emptyMailboxForbidden(mailbox.role ?? mailbox.name)
            }
            let ids = try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, mailboxId]
            )
            // Held while the server is asked: destroying meanwhile would shift the pages of its answer.
            // The hold is renewed with each page, and runs out by itself if the app dies here.
            let records = try Self.insertEmptyRows(
                accountId: accountId, mailboxId: mailboxId, ids: ids, now: now,
                notBefore: now.addingTimeInterval(Self.emptyHold), projector: projector, in: db
            )
            return (ids, records)
        }

        let listed = try? await listServerEmails(inMailbox: mailboxId, before: now) {
            await self.renewHold(of: held)
        }
        let serverIds = listed?.ids ?? []

        return try await database.writer.write { db in
            let known = Set(localIds).union(try Self.idsBeingRemoved(from: mailboxId, accountId: accountId, in: db))
            let records = try Self.insertEmptyRows(
                accountId: accountId, mailboxId: mailboxId, ids: serverIds.filter { !known.contains($0) },
                now: now, notBefore: nil, isServerOnly: true, projector: projector, in: db
            )
            for record in held {
                try db.execute(
                    sql: "UPDATE pending_mutations SET nextAttemptAt = NULL WHERE accountId = ? AND id = ? AND state = ?",
                    arguments: [accountId, record.id, PendingMutationState.queued.rawValue]
                )
            }
            // Only if all of it was listed is all of it to go.
            if listed?.isAll == true {
                for record in held + records {
                    try MailboxCounts.markEmptying(accountId: accountId, mailboxId: mailboxId, mutationId: record.id, in: db)
                }
            }
            return held + records
        }
    }

    private static func insertEmptyRows(
        accountId: String,
        mailboxId: String,
        ids: [String],
        now: Date,
        notBefore: Date?,
        isServerOnly: Bool = false,
        projector: ThreadSummaryProjector,
        in db: Database
    ) throws -> [PendingMutationRecord] {
        guard !ids.isEmpty else { return [] }
        var affectedThreads = Set<String>()
        let records = try JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: 250).map { chunk in
            var payload = EmailDestroyPayload(emailIds: chunk, fromMailboxIds: [mailboxId])
            payload.isServerOnly = isServerOnly ? true : nil
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.emailDestroy.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                state: .queued,
                nextAttemptAt: notBefore?.timeIntervalSince1970,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            try MailboxCounts.remember(accountId: accountId, mutationId: record.id, emailIds: chunk, in: db)
            affectedThreads.formUnion(
                try applyDestroyLocally(accountId: accountId, ids: chunk, from: [mailboxId], in: db)
            )
            return record
        }
        if !affectedThreads.isEmpty {
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
        return records
    }

    /// Longer than one request can take.
    private static let emptyHold: TimeInterval = 120

    private func renewHold(of rows: [PendingMutationRecord]) async {
        let until = configuration.now().addingTimeInterval(Self.emptyHold).timeIntervalSince1970
        try? await database.writer.write { [accountId] db in
            for row in rows {
                try db.execute(
                    sql: "UPDATE pending_mutations SET nextAttemptAt = ? WHERE accountId = ? AND id = ? AND state = ?",
                    arguments: [until, accountId, row.id, PendingMutationState.queued.rawValue]
                )
            }
        }
    }

    /// Mail that changes not yet sent take out of `mailboxId`. They win over what the server lists.
    private static func idsBeingRemoved(from mailboxId: String, accountId: String, in db: Database) throws -> Set<String> {
        let payloads = try String.fetchAll(
            db,
            sql: """
                SELECT payloadJson FROM pending_mutations
                WHERE accountId = ? AND mutationType = ? AND state IN (?, ?, ?, ?)
                ORDER BY rowid
            """,
            arguments: [
                accountId,
                MutationType.emailPatch.rawValue,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
                PendingMutationState.acked.rawValue,
            ]
        )
        var removed = Set<String>()
        for json in payloads {
            guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: json),
                  let value = try resolvePatchObjectMailboxIds(accountId: accountId, patches: payload.patches, in: db)
                      .patches["mailboxIds/\(mailboxId)"]
            else { continue }
            let ids = try resolveMappedIds(accountId: accountId, entityType: .email, ids: payload.emailIds, in: db)
            if value == .bool(true) {
                removed.subtract(ids)
            } else {
                removed.formUnion(ids)
            }
        }
        return removed
    }

    /// The server's mail in `mailboxId`, without what got there after the user asked, at `before`: mail received
    /// since, and older mail moved there while the pages were asked for. `isAll` is `false` if mail may have
    /// been left out for that.
    private func listServerEmails(
        inMailbox mailboxId: String,
        before: Date,
        beforeEachPage: () async -> Void
    ) async throws -> (ids: [String], isAll: Bool) {
        func query(after anchor: String?) -> EmailQueryRequest {
            EmailQueryRequest(
                accountId: accountId,
                filter: .condition(EmailFilterCondition(inMailbox: mailboxId, before: before)),
                sort: [Comparator(property: "receivedAt", isAscending: false)],
                position: anchor == nil ? 0 : nil,
                anchor: anchor,
                anchorOffset: anchor == nil ? nil : 1,
                limit: max(50, configuration.bootstrapQueryPageSize),
                calculateTotal: true
            )
        }
        func request(after anchor: String?, withState: Bool) async throws -> (page: QueryResponse, state: String?) {
            await beforeEachPage()
            var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
            let stateCall = withState ? builder.addRaw(method: "Email/get", arguments: [
                "accountId": .string(accountId), "ids": .array([]), "properties": .array([.string(EmailProperty.id)]),
            ]) : nil
            let queryCall = try builder.add(method: "Email/query", arguments: query(after: anchor))
            let response = try await client.execute(builder.build())
            return (
                try response.decodeResponse(QueryResponse.self, forCallId: queryCall),
                try stateCall.map { try response.decodeResponse(GetResponse<Email>.self, forCallId: $0).state }
            )
        }

        // The state is read ahead of the first page, to ask later what has changed since.
        let (first, state) = try await request(after: nil, withState: true)
        let listing = try await QueryListing.complete(startingWith: first) { anchor in
            try await request(after: anchor, withState: false).page
        }
        guard !listing.isUnchanged, let state else { return (listing.ids, true) }

        // What was on the first page was there when the user asked. Of the rest, anything changed since may
        // have been moved there since.
        let changes = try await collectAllChanges(for: .email, sinceState: state)
        let suspects = Set(changes.created + changes.updated).subtracting(first.ids)
        let ids = listing.ids.filter { !suspects.contains($0) }
        return (ids, ids.count == listing.ids.count)
    }

    func executeEmailDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt EmailDestroyPayload")
        }

        let session = try await client.discoverSession()
        let limit = min(session.maxObjectsInGet, session.maxObjectsInSet)
        let (ids, sources) = try await database.reader.read { [accountId] db in
            (
                try Self.resolveMappedIds(accountId: accountId, entityType: .email, ids: payload.emailIds, in: db),
                try Self.destroySources(payload, targetId: row.targetId, accountId: accountId, in: db)
            )
        }
        let destroyed = Set(payload.destroyedIds ?? [])
        var newState: String?
        var refused: [String: JMAPSetError] = [:]
        // A refusal in one chunk doesn't hold back the others.
        for chunk in JMAPRequestChunker.chunkIDs(ids.filter { !destroyed.contains($0) }, maxObjectsInGet: limit)
        where !chunk.isEmpty {
            let outcome = try await destroyIfStillThere(chunk, from: sources)
            // What the server has done is noted at once, whatever happens next.
            try await record(outcome, of: row)
            newState = outcome.newState ?? newState
            refused.merge(outcome.refused) { $1 }
        }
        try await restoreSpared(of: row, limit: limit)
        if !refused.isEmpty {
            throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: refused)
        }

        try await markAcked(row, newState: newState)
    }

    private struct DestroyOutcome {
        var newState: String?
        var destroyed: [String] = []
        /// Kept, each as the server has it after the change.
        var spared: [(email: Email, mailboxIds: Set<String>)] = []
        var refused: [String: JMAPSetError] = [:]
    }

    /// Destroys those of `ids` still only where they were deleted from. One also filed elsewhere is only
    /// taken out of there, and one moved away is left alone. `ifInState` closes the gap between check and
    /// change. Safe to repeat.
    private func destroyIfStillThere(_ ids: [String], from sources: Set<String>) async throws -> DestroyOutcome {
        for _ in 0..<5 {
            let check = try await client.getEmails(
                accountId: accountId,
                ids: ids,
                properties: [EmailProperty.id, EmailProperty.mailboxIds, EmailProperty.keywords, EmailProperty.receivedAt]
            )

            var outcome = DestroyOutcome()
            var destroy: [String] = []
            var unfile: [String: PatchObject] = [:]
            for email in check.list {
                let mailboxIds = Set((email.mailboxIds ?? [:]).filter(\.value).keys)
                if !mailboxIds.isEmpty, mailboxIds.isSubset(of: sources) {
                    destroy.append(email.id)
                    continue
                }
                let leaving = mailboxIds.intersection(sources)
                if !leaving.isEmpty {
                    var patch = PatchObject()
                    for mailboxId in leaving {
                        patch.setMailbox(mailboxId, included: false)
                    }
                    unfile[email.id] = patch
                }
                outcome.spared.append((email, mailboxIds.subtracting(leaving)))
            }

            if !destroy.isEmpty || !unfile.isEmpty {
                do {
                    let response = try await client.setEmails(
                        accountId: accountId,
                        ifInState: check.state,
                        update: unfile.isEmpty ? nil : unfile,
                        destroy: destroy.isEmpty ? nil : destroy
                    )
                    outcome.newState = response.newState
                    outcome.refused = (response.notDestroyed ?? [:])
                        .merging(response.notUpdated ?? [:]) { $1 }
                        .filter { $0.value.type != .notFound }
                } catch JMAPError.methodError(let error) where error.type == .stateMismatch {
                    continue
                }
            }

            // A refused one is still to be done.
            outcome.destroyed = destroy.filter { outcome.refused[$0] == nil } + check.notFound
            outcome.spared.removeAll { outcome.refused[$0.email.id] != nil }
            return outcome
        }
        throw LocalDeferralSignal.overtaken
    }

    /// Writes down what was destroyed, and drops the spared from what the row deletes locally, noting
    /// which of them have to be stored again.
    private func record(_ outcome: DestroyOutcome, of row: PendingMutationRecord) async throws {
        let now = configuration.now().timeIntervalSince1970
        let window = configuration.rollingWindowSeconds
        try await Self.runUninterruptible { [database, accountId] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db),
                      var payload = StorageJSON.decode(EmailDestroyPayload.self, from: current.payloadJson)
                else { return }
                let spared = Set(outcome.spared.map(\.email.id))
                let resolved = try Self.resolveMappedIds(
                    accountId: accountId, entityType: .email, ids: payload.emailIds, in: db
                )
                payload.emailIds = zip(payload.emailIds, resolved).filter { !spared.contains($0.1) }.map(\.0)
                payload.destroyedIds = (payload.destroyedIds ?? []) + outcome.destroyed
                payload.sparedIds = Array(Set(payload.sparedIds ?? []).union(spared))

                if !spared.isEmpty {
                    let stored = Dictionary(uniqueKeysWithValues: try EmailFlags.fetch(
                        accountId: accountId, ids: Array(spared), in: db
                    ).map { ($0.id, StorageJSON.parseMailboxIDs(from: $0.mailboxIdsJson)) })
                    // Mail that was never here is only stored if it would have been anyway.
                    var policy: EagerSyncPolicy?
                    if payload.isServerOnly == true {
                        let cutoff = try Double.fetchOne(
                            db,
                            sql: "SELECT oldestEagerSyncDate FROM sync_states WHERE accountId = ? AND dataType = ?",
                            arguments: [accountId, SyncDataType.email.rawValue]
                        ) ?? now - window
                        policy = try EagerSyncPolicy(accountId: accountId, cutoff: cutoff, in: db)
                    }
                    var restoreIds = payload.restoreIds ?? []
                    for (email, mailboxIds) in outcome.spared {
                        let isWanted: Bool
                        if let storedIds = stored[email.id] {
                            isWanted = storedIds != mailboxIds
                        } else if let policy {
                            let keywords = email.keywords ?? [:]
                            isWanted = policy.includes(
                                receivedAt: email.receivedAt?.timeIntervalSince1970 ?? 0,
                                mailboxIds: mailboxIds,
                                isPinned: keywords[EmailKeyword.flagged] == true || keywords["$pinned"] == true
                            )
                        } else {
                            isWanted = true
                        }
                        if isWanted {
                            restoreIds.append(email.id)
                        }
                    }
                    payload.restoreIds = restoreIds
                }
                current.payloadJson = StorageJSON.encode(payload)
                current.updatedAt = now
                try current.update(db)
            }
        }
    }

    /// Stores the spared mail that isn't stored as it now is. A sync overtaking the response only has it
    /// asked for again: what was destroyed stays done.
    private func restoreSpared(of row: PendingMutationRecord, limit: Int) async throws {
        let ids = try await database.reader.read { [accountId] db in
            try String.fetchOne(
                db,
                sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, row.id]
            ).flatMap { StorageJSON.decode(EmailDestroyPayload.self, from: $0)?.restoreIds }
        } ?? []

        for chunk in JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: limit) where !chunk.isEmpty {
            var isStored = false
            for _ in 0..<5 where !isStored {
                let syncedState = try await database.reader.read { [accountId] db in
                    try FetchGuard.stateToken(accountId: accountId, in: db)
                }
                let fetched = try await client.getEmails(
                    accountId: accountId, ids: chunk, properties: SyncEmailProperties.metadata
                )
                let records = fetched.list.map {
                    SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false)
                }
                isStored = try await database.writer.write { [accountId, projector] db in
                    guard try FetchGuard.isCurrent(
                        since: syncedState, responseState: fetched.state, accountId: accountId, in: db
                    ) else { return false }
                    var affectedThreads = Set<String>()
                    for record in records {
                        try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                        affectedThreads.insert(record.threadId)
                    }
                    try MailboxCounts.serverHas(records, in: db)
                    if var current = try Self.current(row, in: db),
                       var payload = StorageJSON.decode(EmailDestroyPayload.self, from: current.payloadJson) {
                        let done = Set(chunk)
                        payload.restoreIds?.removeAll(where: done.contains)
                        current.payloadJson = StorageJSON.encode(payload)
                        try current.update(db)
                    }
                    if !affectedThreads.isEmpty {
                        affectedThreads.formUnion(try Self.rebasePendingMutations(
                            onto: .emails(records.map(\.id)), accountId: accountId, in: db
                        ))
                        try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                    }
                    return true
                }
            }
            guard isStored else { throw LocalDeferralSignal.overtaken }
        }
    }

    func postponeOvertaken(_ row: PendingMutationRecord) async {
        let now = configuration.now().timeIntervalSince1970
        try? await Self.runUninterruptible { [database, configuration] in
            try await database.writer.write { db in
                guard var current = try Self.current(row, in: db) else { return }
                let times: Int
                if var payload = StorageJSON.decode(EmailDestroyPayload.self, from: current.payloadJson) {
                    times = (payload.timesOvertaken ?? 0) + 1
                    payload.timesOvertaken = times
                    current.payloadJson = StorageJSON.encode(payload)
                } else if var payload = StorageJSON.decode(MailboxDestroyPayload.self, from: current.payloadJson) {
                    times = (payload.timesOvertaken ?? 0) + 1
                    payload.timesOvertaken = times
                    current.payloadJson = StorageJSON.encode(payload)
                } else {
                    return
                }
                current.state = PendingMutationState.queued.rawValue
                current.inFlightSince = nil
                current.nextAttemptAt = now + min(
                    configuration.outboxMaxRetryDelay,
                    configuration.outboxBaseRetryDelay * pow(2.0, Double(times - 1))
                )
                current.lastError = "Mail kept changing"
                current.updatedAt = now
                try current.update(db)
            }
        }
    }
}
