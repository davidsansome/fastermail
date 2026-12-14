import Foundation
import JMAPClient
import Storage

/// Local-first, idempotent JMAP mutation outbox with optimistic SQLite writes,
/// serialized flushing, crash/Jetsam recovery, state-based Message-ID reconciliation,
/// `id_mappings` client-to-server ID resolution, and anti-flicker rebase support.
public actor MutationOutbox {
    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let configuration: SyncEngineConfiguration

    private let projector = ThreadSummaryProjector()
    private var isFlushing = false

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.configuration = configuration
    }

    // MARK: - Optimistic Local Email Mutations

    /// Marks emails read (`$seen: true`) or unread (`$seen: null`).
    @discardableResult
    public func markRead(emailIds: [String], isRead: Bool) async throws -> PendingMutationRecord? {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.seen, present: isRead)
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch)
    }

    /// Marks all emails in a thread read or unread.
    @discardableResult
    public func markThreadRead(threadId: String, isRead: Bool) async throws -> PendingMutationRecord? {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await markRead(emailIds: emailIds, isRead: isRead)
    }

    /// Pins (`$flagged: true`) or unpins (`$flagged: null`) emails.
    @discardableResult
    public func setPinned(emailIds: [String], isPinned: Bool) async throws -> PendingMutationRecord? {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.flagged, present: isPinned)
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch)
    }

    /// Pins or unpins all emails in a thread.
    @discardableResult
    public func setThreadPinned(threadId: String, isPinned: Bool) async throws -> PendingMutationRecord? {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await setPinned(emailIds: emailIds, isPinned: isPinned)
    }

    /// Archives emails: removes `inbox` mailbox via patch path, and adds `archive` role mailbox
    /// whenever removing `inbox` would leave an email with zero mailboxes (JMAP at-least-one-mailbox rule).
    @discardableResult
    public func archive(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            guard let inboxId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.inbox)
            }
            let archiveId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.archive, in: db)

            var needsArchiveIds: [String] = []
            var removeInboxOnlyIds: [String] = []
            var affectedThreads = Set<String>()

            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                let remaining = email.parsedMailboxIds.subtracting([inboxId])
                if remaining.isEmpty {
                    guard archiveId != nil else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    needsArchiveIds.append(emailId)
                } else {
                    removeInboxOnlyIds.append(emailId)
                }
                affectedThreads.insert(email.threadId)
            }

            var records: [PendingMutationRecord] = []

            if !needsArchiveIds.isEmpty, let archiveId {
                var patch = PatchObject()
                patch.setMailbox(inboxId, included: false)
                patch.setMailbox(archiveId, included: true)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: needsArchiveIds,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(rec)
            }

            if !removeInboxOnlyIds.isEmpty {
                var patch = PatchObject()
                patch.setMailbox(inboxId, included: false)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: removeInboxOnlyIds,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(rec)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Archives all emails in a thread.
    @discardableResult
    public func archiveThread(threadId: String) async throws -> [PendingMutationRecord] {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await archive(emailIds: emailIds)
    }

    /// Moves emails to Trash using strictly patch paths (`mailboxIds/<old>: null`, `mailboxIds/<trash>: true`).
    @discardableResult
    public func moveToTrash(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let trashId = try await database.reader.read { db -> String in
            guard let id = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.trash, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.trash)
            }
            return id
        }
        return try await moveToMailbox(emailIds: emailIds, toMailboxId: trashId, fromMailboxId: nil)
    }

    /// Moves all emails in a thread to Trash.
    @discardableResult
    public func moveThreadToTrash(threadId: String) async throws -> [PendingMutationRecord] {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await moveToTrash(emailIds: emailIds)
    }

    /// Permanently deletes emails locally and enqueues `Email/set destroy`.
    @discardableResult
    public func deletePermanently(emailIds: [String]) async throws -> PendingMutationRecord? {
        let uniqueIds = Array(Set(emailIds)).sorted()
        guard !uniqueIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { db in
            let affectedThreads = try EmailRecord.deleteEmails(accountId: accountId, ids: uniqueIds, in: db)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            let payload = EmailDestroyPayload(emailIds: uniqueIds)
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.emailDestroy.rawValue,
                targetId: uniqueIds.count == 1 ? uniqueIds[0] : nil,
                payloadJson: StorageJSON.encode(payload),
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            return record
        }
    }

    /// Reports emails as spam: moves to `junk` role mailbox, sets `$junk: true`, clears `$notjunk`.
    @discardableResult
    public func reportSpam(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            guard let junkId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.junk, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.junk)
            }

            var records: [PendingMutationRecord] = []
            var affectedThreads = Set<String>()

            // Group emails with identical patch sets for compact batching.
            var grouped: [PatchObject: [String]] = [:]
            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                var patch = PatchObject()
                for existingMb in email.parsedMailboxIds where existingMb != junkId {
                    patch.setMailbox(existingMb, included: false)
                }
                patch.setMailbox(junkId, included: true)
                patch.setKeyword(EmailKeyword.junk, present: true)
                patch.setKeyword(EmailKeyword.notJunk, present: false)
                grouped[patch, default: []].append(emailId)
                affectedThreads.insert(email.threadId)
            }

            for (patch, ids) in grouped {
                let record = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: ids,
                    patch: patch,
                    dependsOnClientId: nil,
                    now: now,
                    in: db
                )
                records.append(record)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Marks emails as not spam: moves from `junk` to `inbox`, sets `$notjunk: true`, clears `$junk`.
    @discardableResult
    public func markNotSpam(emailIds: [String]) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { db in
            guard let inboxId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.inbox)
            }
            let junkId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.junk, in: db)

            var patch = PatchObject()
            if let junkId {
                patch.setMailbox(junkId, included: false)
            }
            patch.setMailbox(inboxId, included: true)
            patch.setKeyword(EmailKeyword.notJunk, present: true)
            patch.setKeyword(EmailKeyword.junk, present: false)

            let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: emailIds, in: db)
            let record = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: emailIds,
                patch: patch,
                dependsOnClientId: nil,
                now: now,
                in: db
            )
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return record
        }
    }

    /// Adds a mailbox/label to emails using patch path `mailboxIds/<mailboxId>: true`.
    @discardableResult
    public func addLabel(emailIds: [String], mailboxId: String) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty else { return nil }
        var patch = PatchObject()
        patch.setMailbox(mailboxId, included: true)
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch, dependsOnClientId: dependsOn)
    }

    /// Removes a mailbox/label from emails using patch paths.
    /// Enforces JMAP's at-least-one-mailbox invariant: if removing `mailboxId` would leave an email
    /// with zero mailboxes, atomically adds the `archive` role mailbox in the same patch.
    @discardableResult
    public func removeLabel(emailIds: [String], mailboxId: String) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            let archiveId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.archive, in: db)

            var needsArchiveIds: [String] = []
            var simpleRemoveIds: [String] = []
            var affectedThreads = Set<String>()

            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                let remaining = email.parsedMailboxIds.subtracting([mailboxId])
                if remaining.isEmpty {
                    guard let archiveId, archiveId != mailboxId else {
                        throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                    }
                    needsArchiveIds.append(emailId)
                } else {
                    simpleRemoveIds.append(emailId)
                }
                affectedThreads.insert(email.threadId)
            }

            let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil
            var records: [PendingMutationRecord] = []

            if !needsArchiveIds.isEmpty, let archiveId {
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                patch.setMailbox(archiveId, included: true)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: needsArchiveIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(rec)
            }

            if !simpleRemoveIds.isEmpty {
                var patch = PatchObject()
                patch.setMailbox(mailboxId, included: false)
                let rec = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: simpleRemoveIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(rec)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Moves emails to `toMailboxId` using individual `mailboxIds/<id>` patch paths (never full-object replacement).
    /// When `fromMailboxId` is nil, removes all current mailboxes other than `toMailboxId`.
    @discardableResult
    public func moveToMailbox(
        emailIds: [String],
        toMailboxId: String,
        fromMailboxId: String? = nil
    ) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            let dependsOn = Self.isClientGeneratedId(toMailboxId) ? toMailboxId : nil

            if let fromMailboxId {
                var patch = PatchObject()
                if fromMailboxId != toMailboxId {
                    patch.setMailbox(fromMailboxId, included: false)
                }
                patch.setMailbox(toMailboxId, included: true)
                let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: emailIds, in: db)
                let record = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: emailIds,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                if !affectedThreads.isEmpty {
                    try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
                }
                return [record]
            }

            var grouped: [PatchObject: [String]] = [:]
            var affectedThreads = Set<String>()

            for emailId in emailIds {
                guard let email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
                    continue
                }
                var patch = PatchObject()
                for currentMb in email.parsedMailboxIds where currentMb != toMailboxId {
                    patch.setMailbox(currentMb, included: false)
                }
                patch.setMailbox(toMailboxId, included: true)
                grouped[patch, default: []].append(emailId)
                affectedThreads.insert(email.threadId)
            }

            var records: [PendingMutationRecord] = []
            for (patch, ids) in grouped {
                let record = try Self.applyAndInsertEmailPatch(
                    accountId: accountId,
                    emailIds: ids,
                    patch: patch,
                    dependsOnClientId: dependsOn,
                    now: now,
                    in: db
                )
                records.append(record)
            }

            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return records
        }
    }

    /// Empties a `trash` or `junk` mailbox by permanently destroying all emails inside it in batches.
    @discardableResult
    public func emptyMailbox(role: String) async throws -> [PendingMutationRecord] {
        let lowerRole = role.lowercased()
        guard lowerRole == StorageConstants.MailboxRole.trash || lowerRole == StorageConstants.MailboxRole.junk else {
            throw SyncEngineError.emptyMailboxForbidden(role)
        }
        let mailboxId = try await database.reader.read { db -> String in
            guard let id = try Self.mailboxId(accountId: accountId, role: lowerRole, in: db) else {
                throw SyncEngineError.mailboxNotFound(lowerRole)
            }
            return id
        }
        return try await emptyMailbox(mailboxId: mailboxId)
    }

    /// Empties the specified mailbox after verifying its role is `trash` or `junk`.
    @discardableResult
    public func emptyMailbox(mailboxId: String) async throws -> [PendingMutationRecord] {
        let now = configuration.now()

        return try await database.writer.write { db in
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

            let emailIds = try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, mailboxId]
            )
            guard !emailIds.isEmpty else { return [] }

            let affectedThreads = try EmailRecord.deleteEmails(accountId: accountId, ids: emailIds, in: db)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            // Chunk destroys into safe batch sizes (<= 250 per Email/set call).
            let chunks = JMAPRequestChunker.chunkIDs(emailIds, maxObjectsInGet: 250)
            var records: [PendingMutationRecord] = []
            for chunk in chunks where !chunk.isEmpty {
                let payload = EmailDestroyPayload(emailIds: chunk)
                let record = PendingMutationRecord(
                    accountId: accountId,
                    mutationType: MutationType.emailDestroy.rawValue,
                    targetId: mailboxId,
                    payloadJson: StorageJSON.encode(payload),
                    state: .queued,
                    createdAt: now.timeIntervalSince1970,
                    updatedAt: now.timeIntervalSince1970
                )
                try record.insert(db)
                records.append(record)
            }
            return records
        }
    }

    /// Enqueues a custom patch-path mutation on one or more emails (e.g., scheduled-send finalized move).
    @discardableResult
    public func enqueueEmailPatch(
        emailIds: [String],
        patch: PatchObject,
        dependsOnClientId: String? = nil
    ) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty, !patch.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { db in
            let affectedThreads = try Self.fetchThreadIds(accountId: accountId, emailIds: emailIds, in: db)
            let record = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: emailIds,
                patch: patch,
                dependsOnClientId: dependsOnClientId,
                now: now,
                in: db
            )
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            return record
        }
    }

    // MARK: - Optimistic Local Mailbox Mutations

    /// Creates a new mailbox/label optimistically with a client-generated ID and enqueues `Mailbox/set create`.
    public func createMailbox(
        name: String,
        parentId: String? = nil,
        sortOrder: Int = 0,
        localColor: String? = nil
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
                isSubscribed: true
            )
            try mailbox.insert(db)

            let payload = MailboxCreatePayload(
                clientId: clientId,
                name: name,
                parentId: parentId,
                sortOrder: sortOrder,
                localColor: localColor,
                isSubscribed: true
            )
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxCreate.rawValue,
                targetId: clientId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: dependsOn,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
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
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxUpdate.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: resolvedId == mailboxId ? dependsOn : nil,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return mutation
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
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxUpdate.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: dependsOn,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return mutation
        }
    }

    /// Deletes a mailbox/label optimistically and enqueues `Mailbox/set destroy`.
    @discardableResult
    public func deleteMailbox(mailboxId: String, onDestroyRemoveEmails: Bool = false) async throws -> PendingMutationRecord {
        let now = configuration.now()
        let dependsOn = Self.isClientGeneratedId(mailboxId) ? mailboxId : nil

        return try await database.writer.write { db in
            let resolvedId = try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: mailboxId, in: db)
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, resolvedId]
            )

            let payload = MailboxDestroyPayload(
                mailboxId: mailboxId,
                onDestroyRemoveEmails: onDestroyRemoveEmails
            )
            let mutation = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.mailboxDestroy.rawValue,
                targetId: mailboxId,
                payloadJson: StorageJSON.encode(payload),
                dependsOnClientId: resolvedId == mailboxId ? dependsOn : nil,
                state: .queued,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try mutation.insert(db)
            return mutation
        }
    }

    // MARK: - Enqueue Draft Sync & Submit Email Mutations

    /// Enqueues a `draftSync` mutation in `pending_mutations`.
    @discardableResult
    public func enqueueDraftSync(
        payload: DraftSyncPayload,
        nextAttemptAt: Date? = nil
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { db in
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.draftSync.rawValue,
                targetId: payload.localDraftId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                state: .queued,
                nextAttemptAt: nextAttemptAt?.timeIntervalSince1970,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            return record
        }
    }

    /// Enqueues a `submitEmail` mutation (e.g. for offline send or deferred submission).
    @discardableResult
    public func enqueueSubmitEmail(
        payload: SubmitEmailPayload,
        nextAttemptAt: Date? = nil
    ) async throws -> PendingMutationRecord {
        let now = configuration.now()
        return try await database.writer.write { db in
            let record = PendingMutationRecord(
                accountId: accountId,
                mutationType: MutationType.submitEmail.rawValue,
                targetId: payload.localDraftId ?? payload.existingServerEmailId ?? payload.emailCreationId,
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: SyncRecordMapper.normalizeMessageID(payload.messageIdHeader),
                state: .queued,
                nextAttemptAt: nextAttemptAt?.timeIntervalSince1970,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try record.insert(db)
            return record
        }
    }

    /// Cancels a locally queued (not yet sent) `submitEmail` mutation during an offline undo window.
    /// Returns `true` if the mutation was found in `.queued` state and removed before network submission.
    public func cancelQueuedSubmission(mutationId: String) async throws -> Bool {
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    DELETE FROM pending_mutations
                    WHERE accountId = ?
                      AND id = ?
                      AND mutationType = ?
                      AND state = ?
                """,
                arguments: [
                    accountId,
                    mutationId,
                    MutationType.submitEmail.rawValue,
                    PendingMutationState.queued.rawValue,
                ]
            )
            return db.changesCount > 0
        }
    }

    // MARK: - Crash / Jetsam Recovery

    /// Transitions all `inFlight` mutations to `needsReconcile` on startup after a crash or Jetsam kill.
    @discardableResult
    public func recoverFromCrash() async throws -> Int {
        let now = configuration.now().timeIntervalSince1970
        return try await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, inFlightSince = NULL, updatedAt = ?
                    WHERE accountId = ? AND state = ?
                """,
                arguments: [
                    PendingMutationState.needsReconcile.rawValue,
                    now,
                    accountId,
                    PendingMutationState.inFlight.rawValue,
                ]
            )
            return db.changesCount
        }
    }

    // MARK: - Serialized Flush Loop

    /// Reconciles any `needsReconcile` mutations and flushes all eligible `queued` mutations sequentially.
    @discardableResult
    public func flush() async throws -> OutboxFlushResult {
        guard !isFlushing else { return OutboxFlushResult() }
        isFlushing = true
        defer { isFlushing = false }

        var processedCount = 0
        var ackedCount = 0
        var reconciledCount = 0
        var retriedCount = 0
        var failedCount = 0

        // 1. Reconcile any `needsReconcile` rows before dequeuing new work.
        let reconciled = try await reconcileAllPending()
        reconciledCount += reconciled

        // 2. Drain eligible `queued` mutations one by one in FIFO order.
        while let inFlight = try await dequeueNextToInFlight() {
            processedCount += 1
            let outcome = await executeInFlightMutation(inFlight)
            switch outcome {
            case .acked:
                ackedCount += 1
            case .retrying:
                retriedCount += 1
                // Stop draining on transport/rate-limit failure to preserve ordering and avoid hammering offline servers.
                return OutboxFlushResult(
                    processedCount: processedCount,
                    ackedCount: ackedCount,
                    reconciledCount: reconciledCount,
                    retriedCount: retriedCount,
                    failedCount: failedCount
                )
            case .failed:
                failedCount += 1
            }
        }

        return OutboxFlushResult(
            processedCount: processedCount,
            ackedCount: ackedCount,
            reconciledCount: reconciledCount,
            retriedCount: retriedCount,
            failedCount: failedCount
        )
    }

    // MARK: - Reconciliation of `needsReconcile` Rows

    private func reconcileAllPending() async throws -> Int {
        let rows = try await database.reader.read { db in
            try PendingMutationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ? AND state = ?
                    ORDER BY createdAt ASC, rowid ASC
                """,
                arguments: [accountId, PendingMutationState.needsReconcile.rawValue]
            )
        }

        var count = 0
        for row in rows {
            guard let type = MutationType(rawValue: row.mutationType) else {
                try await markFailed(mutationId: row.id, error: "Unknown mutationType \(row.mutationType)")
                continue
            }

            if type.isIdempotentPatchOrDestroy {
                // Plain patches & destroys are safely idempotent in JMAP: re-queue directly.
                try await requeueDirectly(mutationId: row.id)
                count += 1
                continue
            }

            switch type {
            case .mailboxCreate:
                try await reconcileMailboxCreate(row)
                count += 1
            case .draftSync:
                try await reconcileDraftSync(row)
                count += 1
            case .submitEmail:
                try await reconcileSubmitEmail(row)
                count += 1
            default:
                try await requeueDirectly(mutationId: row.id)
                count += 1
            }
        }
        return count
    }

    private func reconcileMailboxCreate(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else {
            try await markFailed(mutationId: row.id, error: "Corrupt MailboxCreatePayload")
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

        if let sinceState = snapshot.state(for: .mailbox), !sinceState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .mailbox, sinceState: sinceState)
                latestState = changes.finalState
                if !changes.created.isEmpty {
                    let fetched = try await client.getMailboxes(accountId: accountId, ids: changes.created)
                    candidateMailboxes = fetched.list
                    if !fetched.state.isEmpty { latestState = fetched.state }
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let all = try await client.getMailboxes(accountId: accountId)
                candidateMailboxes = all.list
                latestState = all.state
            }
        } else {
            let all = try await client.getMailboxes(accountId: accountId)
            candidateMailboxes = all.list
            latestState = all.state
        }

        if let matched = candidateMailboxes.first(where: {
            $0.name == payload.name && $0.parentId == resolvedParentId
        }) {
            try await finalizeCreatedMailbox(
                mutationId: row.id,
                clientId: payload.clientId,
                serverMailbox: matched,
                localColor: payload.localColor,
                newState: latestState
            )
        } else {
            try await requeueDirectly(mutationId: row.id)
        }
    }

    private func reconcileDraftSync(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson) else {
            try await markFailed(mutationId: row.id, error: "Corrupt DraftSyncPayload")
            return
        }

        let normalizedMsgId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader)
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .email)

        if let found = try await findServerEmail(
            messageId: normalizedMsgId,
            sinceEmailState: snapshot.state(for: .email)
        ) {
            try await finalizeDraftSync(
                mutationId: row.id,
                localDraftId: payload.localDraftId,
                creationId: payload.creationId,
                serverEmailId: found.email.id,
                newState: found.state
            )
        } else {
            try await requeueDirectly(mutationId: row.id)
        }
    }

    /// Reconciles an uncertain `submitEmail` mutation using `EmailSubmission/changes` and `Email/changes`
    /// from `preRequestState` (falling back to `Email/query` ONLY if `preRequestState` is absent or
    /// the server returns `cannotCalculateChanges`). Guarantees ZERO double-sends!
    private func reconcileSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard var payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            try await markFailed(mutationId: row.id, error: "Corrupt SubmitEmailPayload")
            return
        }

        let normalizedMsgId = SyncRecordMapper.normalizeMessageID(row.messageIdHeader ?? payload.messageIdHeader)
        let snapshot = PreRequestStateSnapshot.decode(from: row.preRequestState, fallbackType: .emailSubmission)

        // 1. Primary path: inspect `EmailSubmission/changes` from preRequestState.
        if let sinceSubState = snapshot.state(for: .emailSubmission), !sinceSubState.isEmpty {
            do {
                let subChanges = try await collectAllChanges(for: .emailSubmission, sinceState: sinceSubState)
                let candidateIds = Array(Set(subChanges.created + subChanges.updated))
                if !candidateIds.isEmpty {
                    let subResp = try await client.getEmailSubmissions(accountId: accountId, ids: candidateIds)
                    if let matched = try await matchSubmission(
                        submissions: subResp.list,
                        expectedEmailId: payload.existingServerEmailId,
                        normalizedMessageId: normalizedMsgId
                    ) {
                        try await recordReconciledSubmission(
                            mutationId: row.id,
                            payload: payload,
                            submission: matched,
                            newState: subChanges.finalState ?? subResp.state
                        )
                        return
                    }
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                // Fall through to Email/changes + fallback query below.
            }
        }

        // 2. Check `Email/changes` from preRequestState (or secondary fallback `Email/query`) for the email by Message-ID.
        let foundEmail: (email: Email, state: String?)?
        if let existingId = payload.existingServerEmailId {
            let getResp = try await client.getEmails(
                accountId: accountId,
                ids: [existingId],
                properties: [EmailProperty.id, EmailProperty.messageId, EmailProperty.threadId]
            )
            foundEmail = getResp.list.first.map { ($0, getResp.state) }
        } else {
            foundEmail = try await findServerEmail(
                messageId: normalizedMsgId,
                sinceEmailState: snapshot.state(for: .email)
            )
        }

        if let foundEmail {
            // Check whether an EmailSubmission already exists for this server emailId!
            let subQuery = try await client.queryEmailSubmissions(
                accountId: accountId,
                filter: .condition(EmailSubmissionFilterCondition(emailIds: [foundEmail.email.id])),
                limit: 10
            )
            if !subQuery.ids.isEmpty {
                let subGet = try await client.getEmailSubmissions(accountId: accountId, ids: subQuery.ids)
                if let matched = subGet.list.first {
                    try await recordReconciledSubmission(
                        mutationId: row.id,
                        payload: payload,
                        submission: matched,
                        newState: subGet.state
                    )
                    return
                }
            }

            // Email was created on the server, but submission never happened!
            // Update payload to reuse the already-created serverEmailId so we don't duplicate the draft email.
            payload = SubmitEmailPayload(
                localDraftId: payload.localDraftId,
                emailCreationId: payload.emailCreationId,
                existingServerEmailId: foundEmail.email.id,
                previousDraftServerEmailId: nil,
                emailCreate: nil,
                identityId: payload.identityId,
                identityEmail: payload.identityEmail,
                rcptTo: payload.rcptTo,
                messageIdHeader: payload.messageIdHeader,
                sendMode: payload.sendMode,
                draftsMailboxId: payload.draftsMailboxId,
                sentMailboxId: payload.sentMailboxId,
                scheduledMailboxId: payload.scheduledMailboxId
            )
            try await updatePayloadAndRequeue(mutationId: row.id, payloadJson: StorageJSON.encode(payload))
            return
        }

        // Neither submission nor email exists on server: safe to re-queue.
        try await requeueDirectly(mutationId: row.id)
    }

    private func findServerEmail(
        messageId normalizedMessageId: String,
        sinceEmailState: String?
    ) async throws -> (email: Email, state: String?)? {
        // Primary: Email/changes from preRequestState.
        if let sinceEmailState, !sinceEmailState.isEmpty {
            do {
                let changes = try await collectAllChanges(for: .email, sinceState: sinceEmailState)
                let candidateIds = Array(Set(changes.created + changes.updated))
                if !candidateIds.isEmpty {
                    let fetched = try await client.getEmails(
                        accountId: accountId,
                        ids: candidateIds,
                        properties: [EmailProperty.id, EmailProperty.messageId, EmailProperty.threadId]
                    )
                    if let matched = fetched.list.first(where: { emailMatchesMessageId($0, normalizedMessageId) }) {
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
        let fetched = try await client.getEmails(
            accountId: accountId,
            ids: queryResp.ids,
            properties: [EmailProperty.id, EmailProperty.messageId, EmailProperty.threadId]
        )
        if let matched = fetched.list.first(where: { emailMatchesMessageId($0, normalizedMessageId) }) {
            return (matched, fetched.state)
        }
        return nil
    }

    private func matchSubmission(
        submissions: [EmailSubmission],
        expectedEmailId: String?,
        normalizedMessageId: String
    ) async throws -> EmailSubmission? {
        if let expectedEmailId,
           let direct = submissions.first(where: { $0.emailId == expectedEmailId }) {
            return direct
        }
        let emailIds = Array(Set(submissions.compactMap(\.emailId)))
        guard !emailIds.isEmpty else { return nil }
        let emailsResp = try await client.getEmails(
            accountId: accountId,
            ids: emailIds,
            properties: [EmailProperty.id, EmailProperty.messageId]
        )
        let matchingEmailIds = Set(
            emailsResp.list
                .filter { emailMatchesMessageId($0, normalizedMessageId) }
                .map(\.id)
        )
        return submissions.first { sub in
            guard let eid = sub.emailId else { return false }
            return matchingEmailIds.contains(eid)
        }
    }

    private func emailMatchesMessageId(_ email: Email, _ normalizedTarget: String) -> Bool {
        guard let ids = email.messageId else { return false }
        return ids.contains { SyncRecordMapper.normalizeMessageID($0).caseInsensitiveCompare(normalizedTarget) == .orderedSame }
    }

    private func collectAllChanges(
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

    // MARK: - Atomic Dequeue & Execution

    private enum ExecutionOutcome {
        case acked
        case retrying
        case failed
    }

    /// Atomically selects the next eligible queued mutation, marks it `inFlight` with `inFlightSince`,
    /// `attemptId`, and snapshots `preRequestState` before any network `await`.
    private func dequeueNextToInFlight() async throws -> PendingMutationRecord? {
        let now = configuration.now().timeIntervalSince1970
        let attemptId = UUID().uuidString

        return try await database.writer.write { db in
            let candidates = try PendingMutationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ?
                      AND state = ?
                      AND (nextAttemptAt IS NULL OR nextAttemptAt <= ?)
                    ORDER BY createdAt ASC, rowid ASC
                """,
                arguments: [accountId, PendingMutationState.queued.rawValue, now]
            )

            // Pick the first candidate whose dependency (if any) is already resolved in id_mappings.
            guard var chosen = try candidates.first(where: { row in
                guard let dep = row.dependsOnClientId, !dep.isEmpty else { return true }
                let mapped = try String.fetchOne(
                    db,
                    sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, dep]
                )
                return mapped != nil
            }) else {
                return nil
            }

            // Snapshot current sync_states tokens BEFORE any network await.
            let stateRows = try SyncStateRecord.fetchAll(
                db,
                sql: "SELECT * FROM sync_states WHERE accountId = ?",
                arguments: [accountId]
            )
            var stateDict: [String: String] = [:]
            for s in stateRows {
                if let token = s.stateToken, !token.isEmpty {
                    stateDict[s.dataType] = token
                }
            }

            let preSnapshot: String?
            if let mutType = MutationType(rawValue: chosen.mutationType) {
                switch mutType {
                case .submitEmail:
                    var subDict: [String: String] = [:]
                    if let emailState = stateDict[SyncDataType.email.rawValue] {
                        subDict[SyncDataType.email.rawValue] = emailState
                    }
                    if let subState = stateDict[SyncDataType.emailSubmission.rawValue] {
                        subDict[SyncDataType.emailSubmission.rawValue] = subState
                    }
                    preSnapshot = PreRequestStateSnapshot(subDict).encodeToString()
                default:
                    preSnapshot = stateDict[mutType.syncDataType.rawValue]
                }
            } else {
                preSnapshot = nil
            }

            chosen.state = PendingMutationState.inFlight.rawValue
            chosen.inFlightSince = now
            chosen.attemptId = attemptId
            chosen.preRequestState = preSnapshot
            chosen.updatedAt = now

            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, inFlightSince = ?, attemptId = ?, preRequestState = ?, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    chosen.state,
                    chosen.inFlightSince,
                    chosen.attemptId,
                    chosen.preRequestState,
                    chosen.updatedAt,
                    accountId,
                    chosen.id,
                ]
            )
            return chosen
        }
    }

    private func executeInFlightMutation(_ row: PendingMutationRecord) async -> ExecutionOutcome {
        guard let type = MutationType(rawValue: row.mutationType) else {
            try? await markFailed(mutationId: row.id, error: "Unknown mutationType: \(row.mutationType)")
            return .failed
        }

        do {
            switch type {
            case .emailPatch:
                try await executeEmailPatch(row)
            case .emailDestroy:
                try await executeEmailDestroy(row)
            case .mailboxCreate:
                try await executeMailboxCreate(row)
            case .mailboxUpdate:
                try await executeMailboxUpdate(row)
            case .mailboxDestroy:
                try await executeMailboxDestroy(row)
            case .draftSync:
                try await executeDraftSync(row)
            case .submitEmail:
                try await executeSubmitEmail(row)
            }
            return .acked
        } catch let error as JMAPError {
            return await handleJMAPError(error, row: row, type: type)
        } catch {
            return await handleTransientOrUncertainError(
                message: error.localizedDescription,
                retryAfter: nil,
                row: row,
                type: type
            )
        }
    }

    private func executeEmailPatch(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt EmailPatchPayload")
        }

        let (resolvedIds, resolvedPatch) = try await database.reader.read { db -> ([String], PatchObject) in
            let ids = try payload.emailIds.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
            }
            let patch = try Self.resolvePatchObjectMailboxIds(
                accountId: accountId,
                patches: payload.patches,
                in: db
            )
            return (ids, patch)
        }

        var updateMap: [String: PatchObject] = [:]
        for id in resolvedIds {
            updateMap[id] = resolvedPatch
        }

        let response = try await client.setEmails(accountId: accountId, update: updateMap)
        if let notUpdated = response.notUpdated, !notUpdated.isEmpty {
            let nonNotFound = notUpdated.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: nonNotFound, notDestroyed: [:])
            }
        }

        try await markAcked(mutationId: row.id, newState: response.newState)
    }

    private func executeEmailDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt EmailDestroyPayload")
        }

        let resolvedIds = try await database.reader.read { db in
            try payload.emailIds.map {
                try Self.resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
            }
        }

        let response = try await client.setEmails(accountId: accountId, destroy: resolvedIds)
        if let notDestroyed = response.notDestroyed, !notDestroyed.isEmpty {
            let nonNotFound = notDestroyed.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: nonNotFound)
            }
        }

        try await markAcked(mutationId: row.id, newState: response.newState)
    }

    private func executeMailboxCreate(_ row: PendingMutationRecord) async throws {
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

        let response = try await client.setMailboxes(
            accountId: accountId,
            create: [payload.clientId: createObj]
        )
        try response.throwIfAnyErrors()

        guard let created = response.created?[payload.clientId] else {
            throw JMAPError.invalidRequest("Mailbox/set create succeeded without returning created mailbox")
        }

        try await finalizeCreatedMailbox(
            mutationId: row.id,
            clientId: payload.clientId,
            serverMailbox: created,
            localColor: payload.localColor,
            newState: response.newState
        )
    }

    private func executeMailboxUpdate(_ row: PendingMutationRecord) async throws {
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

        try await markAcked(mutationId: row.id, newState: response.newState)
    }

    private func executeMailboxDestroy(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt MailboxDestroyPayload")
        }

        let resolvedId = try await database.reader.read { db in
            try Self.resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
        }

        let response = try await client.setMailboxes(
            accountId: accountId,
            destroy: [resolvedId],
            onDestroyRemoveEmails: payload.onDestroyRemoveEmails
        )
        if let notDestroyed = response.notDestroyed, !notDestroyed.isEmpty {
            let nonNotFound = notDestroyed.filter { $0.value.type != .notFound }
            if !nonNotFound.isEmpty {
                throw JMAPError.setErrors(notCreated: [:], notUpdated: [:], notDestroyed: nonNotFound)
            }
        }

        try await markAcked(mutationId: row.id, newState: response.newState)
    }

    private func executeDraftSync(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt DraftSyncPayload")
        }

        let createJSON = try DraftSyncManager.encodeEmailCreateWithMessageId(
            payload.emailCreate,
            messageId: payload.messageIdHeader
        )
        var setArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "create": .object([payload.creationId: createJSON]),
        ]
        if let prevId = payload.previousServerEmailId {
            setArgs["destroy"] = .array([.string(prevId)])
        }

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
        guard let created = response.created?[payload.creationId] else {
            throw JMAPError.invalidRequest("Email/set draft create did not return created email")
        }

        try await finalizeDraftSync(
            mutationId: row.id,
            localDraftId: payload.localDraftId,
            creationId: payload.creationId,
            serverEmailId: created.id,
            newState: response.newState
        )
    }

    private func executeSubmitEmail(_ row: PendingMutationRecord) async throws {
        guard let payload = StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson) else {
            throw SyncEngineError.invalidOperation("Corrupt SubmitEmailPayload")
        }

        let now = configuration.now()
        let session = try await client.discoverSession()
        let maxDelayedSend = session.maxDelayedSend(for: accountId)

        let envelope: Envelope
        let isScheduled: Bool
        switch payload.sendMode {
        case .immediate:
            envelope = try Envelope.validated(
                mailFrom: EnvelopeAddress(email: payload.identityEmail),
                rcptTo: payload.rcptTo.map { .rcptTo($0) }
            )
            isScheduled = false

        case .undoSend(let undoDeadline, _):
            let remaining = Int(ceil(undoDeadline.timeIntervalSince(now)))
            if remaining > 0 {
                let clamped = maxDelayedSend > 0 ? min(remaining, maxDelayedSend) : remaining
                envelope = try Envelope.holdFor(
                    seconds: clamped,
                    mailFrom: payload.identityEmail,
                    rcptTo: payload.rcptTo
                )
            } else {
                // Undo window already elapsed while offline and was not canceled -> send immediately.
                envelope = try Envelope.validated(
                    mailFrom: EnvelopeAddress(email: payload.identityEmail),
                    rcptTo: payload.rcptTo.map { .rcptTo($0) }
                )
            }
            isScheduled = false

        case .scheduled(let targetDate):
            if targetDate > now {
                guard maxDelayedSend > 0 else {
                    throw SyncEngineError.delayedSendNotSupported
                }
                let maxDate = now.addingTimeInterval(TimeInterval(maxDelayedSend))
                let clampedDate = min(targetDate, maxDate)
                envelope = try Envelope.holdUntil(
                    date: clampedDate,
                    mailFrom: payload.identityEmail,
                    rcptTo: payload.rcptTo
                )
                isScheduled = true
            } else {
                envelope = try Envelope.validated(
                    mailFrom: EnvelopeAddress(email: payload.identityEmail),
                    rcptTo: payload.rcptTo.map { .rcptTo($0) }
                )
                isScheduled = false
            }
        }

        let subCreationId = "sub-\(row.id.prefix(8))"
        let onSuccessPatch: PatchObject
        if isScheduled {
            var patch = PatchObject()
            if let scheduledMb = payload.scheduledMailboxId {
                patch.setMailbox(payload.draftsMailboxId, included: false)
                patch.setMailbox(scheduledMb, included: true)
            }
            onSuccessPatch = patch
        } else {
            var patch = PatchObject()
            patch.setMailbox(payload.draftsMailboxId, included: false)
            patch.setMailbox(payload.sentMailboxId, included: true)
            patch.setKeyword(EmailKeyword.draft, present: false)
            onSuccessPatch = patch
        }

        let submissionCreate: EmailSubmissionCreate
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        var emailCallId: String?

        if let existingEmailId = payload.existingServerEmailId {
            submissionCreate = EmailSubmissionCreate(
                identityId: payload.identityId,
                emailId: existingEmailId,
                envelope: envelope
            )
        } else if let emailCreate = payload.emailCreate {
            let createJSON = try DraftSyncManager.encodeEmailCreateWithMessageId(
                emailCreate,
                messageId: payload.messageIdHeader
            )
            var emailSetArgs: [String: JSONValue] = [
                "accountId": .string(accountId),
                "create": .object([payload.emailCreationId: createJSON]),
            ]
            if let oldDraftId = payload.previousDraftServerEmailId {
                emailSetArgs["destroy"] = .array([.string(oldDraftId)])
            }
            emailCallId = builder.addRaw(method: "Email/set", arguments: emailSetArgs)
            submissionCreate = EmailSubmissionCreate(
                identityId: payload.identityId,
                emailId: JMAPCreationId.reference(payload.emailCreationId),
                envelope: envelope
            )
        } else {
            throw SyncEngineError.invalidOperation("SubmitEmailPayload missing both existingServerEmailId and emailCreate")
        }

        let subSetReq = EmailSubmissionSetRequest(
            accountId: accountId,
            create: [subCreationId: submissionCreate],
            onSuccessUpdateEmail: onSuccessPatch.isEmpty
                ? nil
                : [JMAPCreationId.reference(subCreationId): onSuccessPatch]
        )
        let subCallId = try builder.add(method: "EmailSubmission/set", arguments: subSetReq)

        let batchResponse = try await client.execute(builder.build())

        var createdServerEmailId = payload.existingServerEmailId
        if let emailCallId {
            let emailResp: SetResponse<Email> = try batchResponse.decodeResponse(
                SetResponse<Email>.self,
                forCallId: emailCallId,
                expectedMethod: "Email/set"
            )
            if let notCreated = emailResp.notCreated, !notCreated.isEmpty {
                throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
            }
            createdServerEmailId = emailResp.created?[payload.emailCreationId]?.id ?? createdServerEmailId
        }

        let subResp: SetResponse<EmailSubmission> = try batchResponse.decodeResponse(
            SetResponse<EmailSubmission>.self,
            forCallId: subCallId,
            expectedMethod: "EmailSubmission/set"
        )
        try subResp.throwIfAnyErrors()

        guard let createdSub = subResp.created?[subCreationId] else {
            throw JMAPError.invalidRequest("EmailSubmission/set create returned no created object")
        }

        let resolvedSub = EmailSubmission(
            id: createdSub.id,
            identityId: createdSub.identityId ?? payload.identityId,
            emailId: createdSub.emailId ?? createdServerEmailId,
            threadId: createdSub.threadId,
            envelope: createdSub.envelope ?? envelope,
            sendAt: createdSub.sendAt ?? now,
            undoStatus: createdSub.undoStatus ?? (isScheduled ? .pending : .final),
            deliveryStatus: createdSub.deliveryStatus,
            dsnBlobIds: createdSub.dsnBlobIds,
            mdnBlobIds: createdSub.mdnBlobIds
        )

        try await recordReconciledSubmission(
            mutationId: row.id,
            payload: payload,
            submission: resolvedSub,
            newState: subResp.newState
        )
    }

    // MARK: - Error Classification & State Updates

    private func handleJMAPError(
        _ error: JMAPError,
        row: PendingMutationRecord,
        type: MutationType
    ) async -> ExecutionOutcome {
        switch error {
        case .transportError(let desc):
            return await handleTransientOrUncertainError(message: desc, retryAfter: nil, row: row, type: type)

        case .rateLimited(let retryAfter):
            return await handleTransientOrUncertainError(
                message: "HTTP 429 rate limited",
                retryAfter: retryAfter,
                row: row,
                type: type
            )

        case .httpStatus(let code, let body) where code >= 500 || code == 408:
            return await handleTransientOrUncertainError(
                message: "HTTP \(code): \(body ?? "")",
                retryAfter: nil,
                row: row,
                type: type
            )

        case .methodError(let methodErr)
            where methodErr.type == .serverUnavailable || methodErr.type == .serverFail || methodErr.type == .serverPartialFail:
            return await handleTransientOrUncertainError(
                message: "JMAP \(methodErr.type.rawValue): \(methodErr.description ?? "")",
                retryAfter: nil,
                row: row,
                type: type
            )

        default:
            try? await markFailed(mutationId: row.id, error: String(describing: error))
            return .failed
        }
    }

    private func handleTransientOrUncertainError(
        message: String,
        retryAfter: TimeInterval?,
        row: PendingMutationRecord,
        type: MutationType
    ) async -> ExecutionOutcome {
        let now = configuration.now().timeIntervalSince1970
        let nextRetryCount = row.retryCount + 1

        if nextRetryCount > configuration.outboxMaxRetryCount && type.isIdempotentPatchOrDestroy {
            try? await markFailed(mutationId: row.id, error: message)
            return .failed
        }

        let backoff = min(
            configuration.outboxMaxRetryDelay,
            configuration.outboxBaseRetryDelay * pow(2.0, Double(max(0, nextRetryCount - 1)))
        )
        let delay = max(retryAfter ?? 0, backoff)

        // CRITICAL: For non-idempotent creates & submitEmail, a transport/5xx error may have occurred
        // AFTER the server committed (e.g. commitThenDrop). Transition to `needsReconcile` so the
        // next flush checks server state before ever retrying!
        let nextState: PendingMutationState = type.isIdempotentPatchOrDestroy ? .queued : .needsReconcile

        try? await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, inFlightSince = NULL, retryCount = ?, nextAttemptAt = ?, lastError = ?, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    nextState.rawValue,
                    nextRetryCount,
                    now + delay,
                    message,
                    now,
                    accountId,
                    row.id,
                ]
            )
        }
        return .retrying
    }

    private func markAcked(mutationId: String, newState: String?) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.acked.rawValue,
                    newState,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func markFailed(mutationId: String, error: String) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, inFlightSince = NULL, lastError = ?, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.failed.rawValue,
                    error,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func requeueDirectly(mutationId: String) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, inFlightSince = NULL, nextAttemptAt = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.queued.rawValue,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func updatePayloadAndRequeue(mutationId: String, payloadJson: String) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET payloadJson = ?, state = ?, inFlightSince = NULL, nextAttemptAt = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    payloadJson,
                    PendingMutationState.queued.rawValue,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func finalizeCreatedMailbox(
        mutationId: String,
        clientId: String,
        serverMailbox: Mailbox,
        localColor: String?,
        newState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        let serverId = serverMailbox.id

        try await database.writer.write { db in
            // 1. Persist clientId -> serverId mapping.
            let mapping = IDMappingRecord(
                accountId: accountId,
                entityType: IDMappingEntityType.mailbox.rawValue,
                clientId: clientId,
                serverId: serverId,
                createdAt: now
            )
            try mapping.save(db)

            // 2. Replace optimistic mailbox row with server ID (preserving localColor).
            let existing = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, clientId]
            )
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, clientId]
            )
            var record = SyncRecordMapper.mailboxRecord(from: serverMailbox, accountId: accountId, existing: existing)
            if record.localColor == nil {
                record.localColor = localColor
            }
            try record.save(db)

            // 3. Rewrite any local emails referencing the temporary client mailbox ID.
            let affectedEmailIds = try String.fetchAll(
                db,
                sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, clientId]
            )
            var affectedThreads = Set<String>()
            for emailId in affectedEmailIds {
                if var email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) {
                    var mbMap = StorageJSON.parseKeywords(from: email.mailboxIdsJson)
                    if mbMap.removeValue(forKey: clientId) != nil {
                        mbMap[serverId] = true
                        email.mailboxIdsJson = StorageJSON.encode(mbMap)
                        try email.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                        affectedThreads.insert(email.threadId)
                    }
                }
            }
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }

            // 4. Mark mutation acked.
            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.acked.rawValue,
                    newState,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func finalizeDraftSync(
        mutationId: String,
        localDraftId: String,
        creationId: String,
        serverEmailId: String,
        newState: String?
    ) async throws {
        let now = configuration.now().timeIntervalSince1970
        try await database.writer.write { db in
            let mapping = IDMappingRecord(
                accountId: accountId,
                entityType: IDMappingEntityType.email.rawValue,
                clientId: creationId,
                serverId: serverEmailId,
                createdAt: now
            )
            try mapping.save(db)

            try db.execute(
                sql: "UPDATE local_drafts SET serverEmailId = ?, updatedAt = ? WHERE accountId = ? AND clientId = ?",
                arguments: [serverEmailId, now, accountId, localDraftId]
            )

            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.acked.rawValue,
                    newState,
                    now,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    private func recordReconciledSubmission(
        mutationId: String,
        payload: SubmitEmailPayload,
        submission: EmailSubmission,
        newState: String?
    ) async throws {
        let now = configuration.now()
        try await database.writer.write { db in
            let record = SyncRecordMapper.submissionRecord(from: submission, accountId: accountId, now: now)
            try record.save(db)

            if let emailId = submission.emailId, !emailId.isEmpty {
                let emailMapping = IDMappingRecord(
                    accountId: accountId,
                    entityType: IDMappingEntityType.email.rawValue,
                    clientId: payload.emailCreationId,
                    serverId: emailId,
                    createdAt: now.timeIntervalSince1970
                )
                try emailMapping.save(db)
            }

            if let localDraftId = payload.localDraftId {
                try db.execute(
                    sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                    arguments: [accountId, localDraftId]
                )
            }

            try db.execute(
                sql: """
                    UPDATE pending_mutations
                    SET state = ?, ackedNewState = ?, inFlightSince = NULL, lastError = NULL, updatedAt = ?
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [
                    PendingMutationState.acked.rawValue,
                    newState,
                    now.timeIntervalSince1970,
                    accountId,
                    mutationId,
                ]
            )
        }
    }

    // MARK: - Rebase & Acked Mutation Pruning (Called Inside DeltaSync Write Transactions)

    /// Prunes `acked` mutations for `dataType` whose server state has now been observed in `sync_states`,
    /// keeping un-caught-up `acked` mutations alive so rebase prevents optimistic UI flicker.
    public static func pruneCaughtUpAckedMutations(
        accountId: String,
        dataType: SyncDataType,
        previousSyncState: String?,
        currentSyncState: String?,
        deltaRequestStartedAt: Double?,
        isFullReconcile: Bool = false,
        in db: Database
    ) throws {
        let ackedRows = try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ? AND state = ?
            """,
            arguments: [accountId, PendingMutationState.acked.rawValue]
        )

        for row in ackedRows {
            guard let type = MutationType(rawValue: row.mutationType), type.syncDataType == dataType else {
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
                    isCaughtUp = true
                } else if let startedAt = deltaRequestStartedAt,
                          startedAt >= row.updatedAt,
                          let currentSyncState,
                          !currentSyncState.isEmpty,
                          currentSyncState != row.preRequestState
                {
                    // Delta sync started AFTER this mutation was acked and advanced past preRequestState,
                    // meaning the server's newState necessarily incorporates this mutation even if
                    // intermediate state tokens were skipped.
                    isCaughtUp = true
                } else {
                    isCaughtUp = false
                }
            } else {
                // No ackedNewState recorded; prune once any delta sync started after ack finishes.
                if let startedAt = deltaRequestStartedAt {
                    isCaughtUp = startedAt >= row.updatedAt
                } else {
                    isCaughtUp = true
                }
            }

            if isCaughtUp {
                try db.execute(
                    sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id = ?",
                    arguments: [accountId, row.id]
                )
            }
        }
    }

    /// Re-applies all active pending mutations (`queued`, `inFlight`, `needsReconcile`, and un-caught-up `acked`)
    /// onto local SQLite tables inside the caller's write transaction, returning all affected `threadId`s
    /// so `ThreadSummaryProjector.recompute(...)` can update projections atomically.
    @discardableResult
    public static func rebasePendingMutations(
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        let activeStates = [
            PendingMutationState.queued.rawValue,
            PendingMutationState.inFlight.rawValue,
            PendingMutationState.needsReconcile.rawValue,
            PendingMutationState.acked.rawValue,
        ]
        let placeholders = Array(repeating: "?", count: activeStates.count).joined(separator: ", ")
        var args: [any DatabaseValueConvertible] = [accountId]
        args.append(contentsOf: activeStates)

        let rows = try PendingMutationRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM pending_mutations
                WHERE accountId = ? AND state IN (\(placeholders))
                ORDER BY createdAt ASC, rowid ASC
            """,
            arguments: StatementArguments(args)
        )

        var affectedThreads = Set<String>()

        for row in rows {
            guard let type = MutationType(rawValue: row.mutationType) else { continue }
            switch type {
            case .emailPatch:
                guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) else { continue }
                let resolvedPatch = try resolvePatchObjectMailboxIds(
                    accountId: accountId,
                    patches: payload.patches,
                    in: db
                )
                for rawId in payload.emailIds {
                    let emailId = try resolveMappedId(accountId: accountId, entityType: .email, id: rawId, in: db)
                    if let threadId = try applyPatchLocally(
                        accountId: accountId,
                        emailId: emailId,
                        patch: resolvedPatch,
                        in: db
                    ) {
                        affectedThreads.insert(threadId)
                    }
                }

            case .emailDestroy:
                guard let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) else { continue }
                let resolvedIds = try payload.emailIds.map {
                    try resolveMappedId(accountId: accountId, entityType: .email, id: $0, in: db)
                }
                let threads = try EmailRecord.deleteEmails(accountId: accountId, ids: resolvedIds, in: db)
                affectedThreads.formUnion(threads)

            case .mailboxCreate:
                guard let payload = StorageJSON.decode(MailboxCreatePayload.self, from: row.payloadJson) else { continue }
                // If already mapped to server ID, server row takes precedence; otherwise ensure optimistic row exists.
                let mapped = try String.fetchOne(
                    db,
                    sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = ? AND clientId = ?",
                    arguments: [accountId, IDMappingEntityType.mailbox.rawValue, payload.clientId]
                )
                if mapped == nil {
                    let exists = try Int.fetchOne(
                        db,
                        sql: "SELECT 1 FROM mailboxes WHERE accountId = ? AND id = ?",
                        arguments: [accountId, payload.clientId]
                    ) != nil
                    if !exists {
                        let mb = MailboxRecord(
                            accountId: accountId,
                            id: payload.clientId,
                            name: payload.name,
                            parentId: payload.parentId,
                            role: nil,
                            sortOrder: payload.sortOrder ?? 0,
                            localColor: payload.localColor,
                            isSubscribed: payload.isSubscribed
                        )
                        try mb.insert(db)
                    }
                }

            case .mailboxUpdate:
                guard let payload = StorageJSON.decode(MailboxUpdatePayload.self, from: row.payloadJson) else { continue }
                let resolvedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
                if case .string(let name) = payload.patches["name"] {
                    try db.execute(
                        sql: "UPDATE mailboxes SET name = ? WHERE accountId = ? AND id = ?",
                        arguments: [name, accountId, resolvedId]
                    )
                }
                if let parentVal = payload.patches["parentId"] {
                    let newParent: String?
                    if case .string(let p) = parentVal {
                        newParent = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: p, in: db)
                    } else {
                        newParent = nil
                    }
                    try db.execute(
                        sql: "UPDATE mailboxes SET parentId = ? WHERE accountId = ? AND id = ?",
                        arguments: [newParent, accountId, resolvedId]
                    )
                }

            case .mailboxDestroy:
                guard let payload = StorageJSON.decode(MailboxDestroyPayload.self, from: row.payloadJson) else { continue }
                let resolvedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: payload.mailboxId, in: db)
                try db.execute(
                    sql: "DELETE FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, resolvedId]
                )

            case .draftSync, .submitEmail:
                break
            }
        }

        return affectedThreads
    }

    // MARK: - Shared Internal SQLite Patch Helpers

    @discardableResult
    static func applyAndInsertEmailPatch(
        accountId: String,
        emailIds: [String],
        patch: PatchObject,
        dependsOnClientId: String?,
        now: Date,
        in db: Database
    ) throws -> PendingMutationRecord {
        let resolvedPatch = try resolvePatchObjectMailboxIds(
            accountId: accountId,
            patches: patch.patches,
            in: db
        )
        for emailId in emailIds {
            _ = try applyPatchLocally(
                accountId: accountId,
                emailId: emailId,
                patch: resolvedPatch,
                in: db
            )
        }

        let payload = EmailPatchPayload(emailIds: emailIds, patches: patch.patches)
        let record = PendingMutationRecord(
            accountId: accountId,
            mutationType: MutationType.emailPatch.rawValue,
            targetId: emailIds.count == 1 ? emailIds[0] : nil,
            payloadJson: StorageJSON.encode(payload),
            dependsOnClientId: dependsOnClientId,
            state: .queued,
            createdAt: now.timeIntervalSince1970,
            updatedAt: now.timeIntervalSince1970
        )
        try record.insert(db)
        return record
    }

    /// Applies RFC 6901 JSON Pointer patch paths (`keywords/<k>`, `mailboxIds/<id>`) to a local `EmailRecord`.
    @discardableResult
    static func applyPatchLocally(
        accountId: String,
        emailId: String,
        patch: PatchObject,
        in db: Database
    ) throws -> String? {
        guard var email = try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db) else {
            return nil
        }

        var keywords = email.parsedKeywords
        var mailboxMap: [String: Bool] = [:]
        for mbId in email.parsedMailboxIds {
            mailboxMap[mbId] = true
        }
        var mailboxesChanged = false
        var keywordsChanged = false

        for (rawPath, value) in patch.patches {
            let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                unescapeJSONPointer(String($0))
            }
            guard segments.count == 2 else { continue }
            let root = segments[0]
            let key = segments[1]

            if root == "keywords" {
                keywordsChanged = true
                if value == .bool(true) {
                    keywords[key] = true
                } else {
                    keywords.removeValue(forKey: key)
                }
            } else if root == "mailboxIds" {
                mailboxesChanged = true
                if value == .bool(true) {
                    mailboxMap[key] = true
                } else {
                    mailboxMap.removeValue(forKey: key)
                }
            }
        }

        if keywordsChanged {
            email.keywordsJson = StorageJSON.encode(keywords)
        }
        if mailboxesChanged {
            email.mailboxIdsJson = StorageJSON.encode(mailboxMap)
        }

        if keywordsChanged || mailboxesChanged {
            try email.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: mailboxesChanged)
        }
        return email.threadId
    }

    static func resolvePatchObjectMailboxIds(
        accountId: String,
        patches: [String: JSONValue],
        in db: Database
    ) throws -> PatchObject {
        var resolved: [String: JSONValue] = [:]
        for (rawPath, value) in patches {
            let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                unescapeJSONPointer(String($0))
            }
            if segments.count == 2, segments[0] == "mailboxIds" {
                let mappedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: segments[1], in: db)
                let newPath = JSONPointer.patchPath("mailboxIds", mappedId)
                resolved[newPath] = value
            } else {
                resolved[rawPath] = value
            }
        }
        return PatchObject(resolved)
    }

    static func resolveMappedId(
        accountId: String,
        entityType: IDMappingEntityType,
        id: String,
        in db: Database
    ) throws -> String {
        if let mapped = try String.fetchOne(
            db,
            sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = ? AND clientId = ?",
            arguments: [accountId, entityType.rawValue, id]
        ) {
            return mapped
        }
        return id
    }

    static func mailboxId(accountId: String, role: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(COALESCE(role, '')) = LOWER(?) LIMIT 1",
            arguments: [accountId, role]
        )
    }

    static func fetchThreadIds(accountId: String, emailIds: [String], in db: Database) throws -> Set<String> {
        guard !emailIds.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: emailIds.count).joined(separator: ", ")
        var args: [any DatabaseValueConvertible] = [accountId]
        args.append(contentsOf: emailIds)
        let threads = try String.fetchAll(
            db,
            sql: "SELECT DISTINCT threadId FROM emails WHERE accountId = ? AND id IN (\(placeholders))",
            arguments: StatementArguments(args)
        )
        return Set(threads)
    }

    private func fetchThreadEmailIds(threadId: String) throws -> [String] {
        try database.reader.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT id FROM emails WHERE accountId = ? AND threadId = ?",
                arguments: [accountId, threadId]
            )
        }
    }

    static func makeClientId(prefix: String) -> String {
        "c-\(prefix)-\(UUID().uuidString.lowercased())"
    }

    static func isClientGeneratedId(_ id: String) -> Bool {
        id.hasPrefix("c-")
    }

    static func unescapeJSONPointer(_ token: String) -> String {
        token
            .replacingOccurrences(of: "~1", with: "/")
            .replacingOccurrences(of: "~0", with: "~")
    }

    private func isCannotCalculateChanges(_ error: JMAPError) -> Bool {
        if case .methodError(let methodError) = error {
            return methodError.type == .cannotCalculateChanges
        }
        return false
    }
}
