import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
    // MARK: - Optimistic Local Mailbox Mutations

    /// Creates a new mailbox/label optimistically with a client-generated ID and enqueues `Mailbox/set create`.
    public func createMailbox(
        name: String,
        parentId: String? = nil,
        sortOrder: Int = 0,
        localColor: String? = nil,
        sidebarVisibility: SidebarVisibility = .alwaysShow
    ) async throws -> (mailbox: MailboxRecord, mutation: PendingMutationRecord) {
        let clientId = Self.makeClientId(prefix: "mb")
        let now = configuration.now()
        let dependsOn = parentId.flatMap { Self.isClientGeneratedId($0) ? $0 : nil }

        return try await database.writer.write { db in
            let mailbox = MailboxRecord(
                accountId: accountId,
                id: clientId,
                name: name,
                parentId: parentId,
                role: nil,
                sortOrder: sortOrder,
                localColor: localColor,
                isSubscribed: true,
                sidebarVisibility: sidebarVisibility
            )
            try mailbox.insert(db)

            let payload = MailboxCreatePayload(
                clientId: clientId,
                name: name,
                parentId: parentId,
                sortOrder: sortOrder,
                localColor: localColor,
                isSubscribed: true,
                sidebarVisibility: sidebarVisibility
            )
            let mutation = try insertMailboxChange(
                .mailboxCreate, of: clientId, payload, dependsOnClientId: dependsOn, now: now, in: db
            )
            return (mailbox, mutation)
        }
    }

    /// Renames a mailbox/label optimistically and enqueues `Mailbox/set update`.
    @discardableResult
    public func renameMailbox(mailboxId: String, newName: String) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil

        return try await database.writer.write { db in
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            try db.execute(
                sql: "UPDATE mailboxes SET name = ? WHERE accountId = ? AND id = ?",
                arguments: [newName, accountId, resolvedId]
            )

            let patch = PatchObject.mailboxUpdate(name: newName)
            let payload = MailboxUpdatePayload(mailboxId: mailboxId, patches: patch.patches)
            return try insertMailboxChange(
                .mailboxUpdate, of: mailboxId, payload,
                dependsOnClientId: resolvedId == mailboxId ? dependsOn : nil, now: now, in: db
            )
        }
    }

    /// Updates a mailbox's parent optimistically and enqueues `Mailbox/set update`.
    @discardableResult
    public func updateMailboxParent(mailboxId: String, parentId: String?) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn: String?
        if Self.isClientGeneratedId(mailboxId) {
            dependsOn = mailboxId
        } else if let parentId, Self.isClientGeneratedId(parentId) {
            dependsOn = parentId
        } else {
            dependsOn = nil
        }

        return try await database.writer.write { db in
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            let resolvedParent = try parentId.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: $0, in: db)
            }
            try db.execute(
                sql: "UPDATE mailboxes SET parentId = ? WHERE accountId = ? AND id = ?",
                arguments: [resolvedParent, accountId, resolvedId]
            )

            let patch = PatchObject.mailboxUpdate(parentId: .some(parentId))
            let payload = MailboxUpdatePayload(mailboxId: mailboxId, patches: patch.patches)
            return try insertMailboxChange(
                .mailboxUpdate, of: mailboxId, payload, dependsOnClientId: dependsOn, now: now, in: db
            )
        }
    }

    /// Deletes a mailbox/label optimistically and enqueues `Mailbox/set destroy`. All mail in it is kept, also
    /// what isn't stored here: `executeMailboxDestroy` takes it out first.
    @discardableResult
    public func deleteMailbox(mailboxId: String) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil

        return try await database.writer.write { [projector] db in
            let binsBefore = try ThreadSummaryProjector.trashAndJunkIds(accountId: accountId, in: db)
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, resolvedId]
            )
            // Another client may have made it Trash or Spam.
            try projector.recompute(
                accountId: accountId,
                threadIds: ThreadSummaryProjector.threadIds(
                    inBinsChangedSince: binsBefore, accountId: accountId, in: db
                ),
                in: db
            )

            let payload = MailboxDestroyPayload(mailboxId: mailboxId)
            return try insertMailboxChange(
                .mailboxDestroy, of: mailboxId, payload,
                dependsOnClientId: resolvedId == mailboxId ? dependsOn : nil, now: now, in: db
            )
        }
    }

    private nonisolated func insertMailboxChange(
        _ type: MutationType, of mailboxId: String, _ payload: some Encodable, dependsOnClientId: String?, now: Date,
        in db: Database
    ) throws -> PendingMutationRecord {
        let mutation = PendingMutationRecord(
            accountId: accountId,
            mutationType: type.rawValue,
            targetId: mailboxId,
            payloadJson: StorageJSON.encode(payload),
            dependsOnClientId: dependsOnClientId,
            state: .queued,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
        try mutation.insert(db)
        return mutation
    }

    func reconcileMailboxCreate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else {
            await markFailedShielded(row, error: "Corrupt MailboxCreatePayload")
            return
        }

        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .mailbox)
        let resolvedParentId = try await database.reader.read { db in
            try payload.parentId.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: $0, in: db)
            }
        }

        var candidateMailboxes: [Mailbox] = []
        var latestState: String?
        var candidateState: String?
        let stateBefore = try await database.reader.read { [accountId] db in
            try FetchGuard.stateToken(.mailbox, accountId: accountId, in: db)
        }

        if let sinceState = snapshot.state(for: .mailbox), !sinceState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .mailbox, sinceState: sinceState)
                latestState = changes.finalState
                if !changes.created.isEmpty {
                    let fetched = try await fetchMailboxesChunked(ids: changes.created)
                    candidateMailboxes = fetched.list
                    if !fetched.state.isEmpty { latestState = fetched.state }
                    // Only a single request's `state` speaks for the whole list.
                    if await changes.created.count <= maxObjectsInGet() { candidateState = fetched.state }
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let all = try await client.getMailboxes(accountId: accountId)
                candidateMailboxes = all.list
                latestState = all.state
                candidateState = all.state
            }
        } else {
            let all = try await client.getMailboxes(accountId: accountId)
            candidateMailboxes = all.list
            latestState = all.state
            candidateState = all.state
        }

        if let matched = candidateMailboxes.first(where: {
            $0.name == payload.name && $0.parentId == resolvedParentId
        }) {
            try await finalizeCreatedMailbox(
                row,
                clientId: payload.clientId,
                serverMailbox: matched,
                localColor: payload.localColor,
                sidebarVisibility: payload.sidebarVisibility,
                newState: latestState,
                stateBefore: stateBefore,
                responseState: candidateState
            )
        } else {
            try await requeueDirectly(row)
        }
    }

    func executeMailboxCreate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxCreatePayload")
        }

        let resolvedParentId = try await database.reader.read { db in
            try payload.parentId.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: $0, in: db)
            }
        }

        let createObj = MailboxCreate(
            name: payload.name,
            parentId: resolvedParentId,
            role: nil,
            sortOrder: payload.sortOrder,
            isSubscribed: payload.isSubscribed
        )

        let stateBefore = try await database.reader.read { [accountId] db in
            try FetchGuard.stateToken(.mailbox, accountId: accountId, in: db)
        }
        let response = try await client.setMailboxes(
            accountId: accountId,
            create: [payload.clientId: createObj]
        )
        try response.throwIfAnyErrors()

        guard let created = response.created?[payload.clientId] else {
            throw JMAPError.invalidRequest("Mailbox/set create succeeded without returning created mailbox")
        }

        try await finalizeCreatedMailbox(
            row,
            clientId: payload.clientId,
            serverMailbox: created,
            localColor: payload.localColor,
            sidebarVisibility: payload.sidebarVisibility,
            newState: response.newState,
            stateBefore: stateBefore,
            responseState: response.newState
        )
    }

    func executeMailboxUpdate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxUpdatePayload")
        }

        let (resolvedId, resolvedPatch) = try await database.reader.read { db -> (String, PatchObject) in
            let id = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
            var patches = payload.patches
            if case .string(let parentRef) = patches["parentId"] {
                let mappedParent = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: parentRef, in: db)
                patches["parentId"] = .string(mappedParent)
            }
            return (id, PatchObject(patches))
        }

        let response = try await client.setMailboxes(accountId: accountId, update: [resolvedId: resolvedPatch])
        if let notUpdated = response.notUpdated, !notUpdated.isEmpty {
            let nonNotFound = notUpdated.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: nonNotFound, notDestroyed: [:])
            }
        }

        try await markAcked(row, newState: response.newState)
    }

    func executeMailboxDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxDestroyPayload")
        }

        let resolvedId = try await database.reader.read { db in
            try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
        }

        // Looked at before any mail is moved: a mailbox that can't go should keep its mail.
        let mailboxes = try await client.getMailboxes(accountId: accountId).list
        guard let mailbox = mailboxes.first(where: { $0.id == resolvedId }) else {
            try await markAcked(row, newState: nil)
            return
        }
        if mailboxes.contains(where: { $0.parentId == resolvedId }) {
            throw Self.notDestroyed(resolvedId, .mailboxHasChild)
        }
        if mailbox.myRights?.mayDelete == false {
            throw Self.notDestroyed(resolvedId, .forbidden)
        }

        let archiveId = mailboxes.first { $0.role == .archive }?.id
        for _ in 0..<5 {
            try await takeAllMail(outOf: resolvedId, archiveId: archiveId)
            // With `onDestroyRemoveEmails` the server would destroy mail that is in no other mailbox. Without
            // it, it refuses if any has got there since.
            let response = try await client.setMailboxes(
                accountId: accountId, destroy: [resolvedId], onDestroyRemoveEmails: false
            )
            let refusal = response.notDestroyed?[resolvedId]
            if refusal?.type == .mailboxHasEmail { continue }
            if let refusal, refusal.type != .notFound {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: [resolvedId: refusal])
            }
            try await markAcked(row, newState: response.newState)
            return
        }
        // Some may be out of reach, and changes to other mailboxes wait for this one.
        if payload.timesOvertaken ?? 0 >= Self.maxMailboxDestroyDelays {
            throw Self.notDestroyed(resolvedId, .mailboxHasEmail)
        }
        throw LocalDeferralSignal.overtaken
    }

    private static let maxMailboxDestroyDelays = 8

    private static func notDestroyed(_ mailboxId: String, _ type: JMAPSetErrorType) -> JMAPError {
        .setErrors(notCreated: [:], notUpdated: [:], notDestroyed: [mailboxId: JMAPSetError(type: type)])
    }

    /// Takes all the server's mail out of a mailbox, moving what is in no other to Archive. Safe to repeat.
    private func takeAllMail(outOf mailboxId: String, archiveId: String?) async throws {
        let session = try await client.discoverSession()
        let limit = max(1, min(session.maxObjectsInGet, session.maxObjectsInSet))
        var overtaken = 0
        while overtaken < 5 {
            try Task.checkCancellation()
            if isHaltRequested { throw CancellationError() }
            // Always the first page, as each round empties it.
            let page = try await client.queryEmails(
                accountId: accountId,
                filter: .condition(EmailFilterCondition(inMailbox: mailboxId)),
                sort: [Comparator(property: "receivedAt", isAscending: false)],
                position: 0,
                limit: limit
            )
            guard !page.ids.isEmpty else { return }
            let check = try await client.getEmails(
                accountId: accountId, ids: page.ids, properties: [EmailProperty.id, EmailProperty.mailboxIds]
            )

            var update: [String: PatchObject] = [:]
            for email in check.list {
                let mailboxIds = Set((email.mailboxIds ?? [:]).filter(\.value).keys)
                guard mailboxIds.contains(mailboxId) else { continue }
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                if mailboxIds.count == 1 {
                    guard let archiveId, archiveId != mailboxId else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    patch.setMailbox(archiveId, included: true)
                }
                update[email.id] = patch
            }
            // The query lags behind. Whether the mailbox is empty shows when it is destroyed.
            guard !update.isEmpty else { return }

            do {
                // Mail taken out of its other mailboxes since would otherwise be left in none.
                let response = try await client.setEmails(accountId: accountId, ifInState: check.state, update: update)
                let refused = (response.notUpdated ?? [:]).filter { $0.value.type != .notFound }
                if !refused.isEmpty {
                    throw JMAPError.setErrors(notCreated: [:], notUpdated: refused, notDestroyed: [:])
                }
                overtaken = 0
            } catch JMAPError.methodError(let error) where error.type == .stateMismatch {
                overtaken += 1
            }
        }
        throw LocalDeferralSignal.overtaken
    }

    private func finalizeCreatedMailbox(
        _ row: PendingMutationRecord,
        clientId: String,
        serverMailbox: Mailbox,
        localColor: String?,
        sidebarVisibility: SidebarVisibility? = nil,
        newState: String?,
        stateBefore: String?,
        responseState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let serverId = serverMailbox.id

        try await database.writer.write { db in
            // 1. Persist clientId -> serverId mapping.
            try Self.remember(.mailbox, serverId, as: clientId, accountId: accountId, now: now, in: db)

            // 2. Replace the optimistic row, keeping its local preferences. A sync may have stored the server's
            // row meanwhile, which is newer than this response, or seen it deleted. If neither the row nor
            // the deletion has been synced yet, `/changes` from the current token still lists the creation.
            let optimistic = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, clientId]
            )
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, clientId]
            )
            let synced = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, serverId]
            )
            var record = synced
                ?? SyncRecordMapper.mailboxRecord(from: serverMailbox, accountId: accountId, existing: optimistic)
            record.localColor = optimistic?.localColor ?? record.localColor ?? localColor
            if let visibility = optimistic?.sidebarVisibility ?? sidebarVisibility {
                record.sidebarVisibility = visibility
            }
            let isCurrent = try FetchGuard.isCurrent(
                .mailbox, since: stateBefore, responseState: responseState, accountId: accountId, in: db
            )
            if synced != nil || isCurrent {
                try record.save(db)
            }

            // 3. Rewrite any local emails referencing the temporary client mailbox ID.
            let affectedEmailIds = try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, clientId]
            )
            var affectedThreads = Set<String>()
            for var email in try EmailFlags.fetch(accountId: accountId, ids: affectedEmailIds, in: db) {
                var mailboxIds = email.mailboxIds
                guard mailboxIds.remove(clientId) != nil else { continue }
                mailboxIds.insert(serverId)
                if try email.update(keywords: email.keywords, mailboxIds: mailboxIds, accountId: accountId, in: db) {
                    affectedThreads.insert(email.threadId)
                }
            }
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            // 4. Mark mutation acked.
            if var current = try Self.current(row, in: db) {
                try Self.ack(&current, newState: newState, now: now, in: db)
                try current.update(db)
            }

            // 5. Put changes still waiting to be sent back on top, all of them: any may name the mailbox by the
            // ID it had until now.
            let rebasedThreads = try Self.rebasePendingMutations(onto: .everything, accountId: accountId, in: db)
            if !rebasedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: rebasedThreads, in: db)
            }
        }
    }
}
