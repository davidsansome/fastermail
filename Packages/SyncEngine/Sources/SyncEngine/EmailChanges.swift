import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
    // MARK: - Optimistic Local Email Mutations

    /// Marks emails read (`$seen: true`) or unread (`$seen: null`).
    @discardableResult
    public func markRead(emailIds: [String], isRead: Bool) async throws -> PendingMutationRecord? {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.seen, present: isRead)
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch)
    }

    /// Marks emails in a thread read or unread, patching ONLY messages whose current `$seen`
    /// keyword actually differs from `isRead`. Returns `nil` with zero SQLite writes when no
    /// messages need updating.
    @discardableResult
    public func markThreadRead(threadId: String, isRead: Bool) async throws -> PendingMutationRecord? {
        let t0 = PerfLogger.now()
        let tFetch = PerfLogger.now()
        let (targetIds, totalInThread) = try fetchThreadEmailIdsNeedingReadState(threadId: threadId, isRead: isRead)
        let fetchIdsMs = PerfLogger.elapsedMs(since: tFetch)
        guard !targetIds.isEmpty else {
            PerfLogger.log(
                "[ThreadPerf] MutationOutbox.markThreadRead isRead=\(isRead) totalInThread=\(totalInThread) changed=0 fetchIdsMs=\(PerfLogger.formatMs(fetchIdsMs)) enqueueMs=0.00 totalMs=\(PerfLogger.formatMs(PerfLogger.elapsedMs(since: t0)))"
            )
            return nil
        }
        let tEnqueue = PerfLogger.now()
        let result = try await markRead(emailIds: targetIds, isRead: isRead)
        let enqueueMs = PerfLogger.elapsedMs(since: tEnqueue)
        let totalMs = PerfLogger.elapsedMs(since: t0)
        PerfLogger.log(
            "[ThreadPerf] MutationOutbox.markThreadRead isRead=\(isRead) totalInThread=\(totalInThread) changed=\(targetIds.count) fetchIdsMs=\(PerfLogger.formatMs(fetchIdsMs)) enqueueMs=\(PerfLogger.formatMs(enqueueMs)) totalMs=\(PerfLogger.formatMs(totalMs))"
        )
        return result
    }

    /// Pins (`$flagged: true`) or unpins (`$flagged: null`) emails.
    @discardableResult
    public func setPinned(emailIds: [String], isPinned: Bool) async throws -> PendingMutationRecord? {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.flagged, present: isPinned)
        return try await enqueueEmailPatch(emailIds: emailIds, patch: patch)
    }

    /// Archives emails: removes `inbox` mailbox via patch path, and adds `archive` role mailbox
    /// whenever removing `inbox` would leave an email with zero mailboxes (JMAP at-least-one-mailbox rule).
    @discardableResult
    public func archive(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            let inboxId = try Self.requiredMailboxId(accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db)
            return try remove(inboxId, from: emailIds, now: now, in: db)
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
        let trashId = try await database.reader.read { db in
            try Self.requiredMailboxId(accountId: accountId, role: StorageConstants.MailboxRole.trash, in: db)
        }
        return try await moveToMailbox(emailIds: emailIds, toMailboxId: trashId, fromMailboxId: nil)
    }

    /// Moves all emails in a thread to Trash.
    @discardableResult
    public func moveThreadToTrash(threadId: String) async throws -> [PendingMutationRecord] {
        let emailIds = try fetchThreadEmailIds(threadId: threadId)
        return try await moveToTrash(emailIds: emailIds)
    }

    /// Reports emails as spam: moves to `junk` role mailbox, sets `$junk: true`, clears `$notjunk`.
    @discardableResult
    public func reportSpam(emailIds: [String]) async throws -> [PendingMutationRecord] {
        guard !emailIds.isEmpty else { return [] }
        let now = configuration.now()

        return try await database.writer.write { db in
            let junkId = try Self.requiredMailboxId(accountId: accountId, role: StorageConstants.MailboxRole.junk, in: db)

            // Group emails with identical patch sets for compact batching.
            var grouped: [PatchObject: [String]] = [:]
            for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
                var patch = PatchObject()
                for existingMb in email.mailboxIds where existingMb != junkId {
                    patch.setMailbox(existingMb, included: false)
                }
                patch.setMailbox(junkId, included: true)
                patch.setKeyword(EmailKeyword.junk, present: true)
                patch.setKeyword(EmailKeyword.notJunk, present: false)
                grouped[patch, default: []].append(email.id)
            }

            return try insertPatches(
                grouped.map { ($0.key, $0.value) }, dependsOnClientId: nil, now: now, in: db
            )
        }
    }

    /// Marks emails as not spam: moves from `junk` to `inbox`, sets `$notjunk: true`, clears `$junk`.
    @discardableResult
    public func markNotSpam(emailIds: [String]) async throws -> PendingMutationRecord? {
        guard !emailIds.isEmpty else { return nil }
        let now = configuration.now()

        return try await database.writer.write { db in
            let inboxId = try Self.requiredMailboxId(accountId: accountId, role: StorageConstants.MailboxRole.inbox, in: db)
            let junkId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.junk, in: db)

            var patch = PatchObject()
            if let junkId {
                patch.setMailbox(junkId, included: false)
            }
            patch.setMailbox(inboxId, included: true)
            patch.setKeyword(EmailKeyword.notJunk, present: true)
            patch.setKeyword(EmailKeyword.junk, present: false)

            return try insertPatches([(patch, emailIds)], dependsOnClientId: nil, now: now, in: db).first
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
            try remove(mailboxId, from: emailIds, now: now, in: db)
        }
    }

    private nonisolated func remove(
        _ mailboxId: String, from emailIds: [String], now: Date, in db: Database
    ) throws -> [PendingMutationRecord] {
        let archiveId = try Self.mailboxId(accountId: accountId, role: StorageConstants.MailboxRole.archive, in: db)
        var needsArchiveIds: [String] = []
        var simpleRemoveIds: [String] = []
        for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
            if email.mailboxIds.subtracting([mailboxId]).isEmpty {
                guard let archiveId, archiveId != mailboxId else {
                    throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                }
                needsArchiveIds.append(email.id)
            } else {
                simpleRemoveIds.append(email.id)
            }
        }

        var removal = PatchObject()
        removal.setMailbox(mailboxId, included: false)
        var archival = removal
        if let archiveId {
            archival.setMailbox(archiveId, included: true)
        }
        return try insertPatches(
            [(archival, needsArchiveIds), (removal, simpleRemoveIds)],
            dependsOnClientId: Self.isClientGeneratedId(mailboxId) ? mailboxId : nil, now: now, in: db
        )
    }

    /// Applies and queues each patch that has emails.
    private nonisolated func insertPatches(
        _ patches: [(patch: PatchObject, emailIds: [String])], dependsOnClientId: String?, now: Date, in db: Database
    ) throws -> [PendingMutationRecord] {
        var affectedThreads = Set<String>()
        let patches = try patches.flatMap { try Self.keepingOutOfDrafts($0.patch, $0.emailIds, accountId: accountId, in: db) }
        let records = try patches.filter { !$0.emailIds.isEmpty }.map { patch, emailIds in
            let (record, threads) = try Self.applyAndInsertEmailPatch(
                accountId: accountId, emailIds: emailIds, patch: patch, dependsOnClientId: dependsOnClientId,
                now: now, in: db
            )
            affectedThreads.formUnion(threads)
            return record
        }
        if !affectedThreads.isEmpty {
            try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
        }
        return records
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
                return try insertPatches([(patch, emailIds)], dependsOnClientId: dependsOn, now: now, in: db)
            }

            var grouped: [PatchObject: [String]] = [:]
            for email in try Self.storedFlags(accountId: accountId, ids: emailIds, in: db) {
                var patch = PatchObject()
                for currentMb in email.mailboxIds where currentMb != toMailboxId {
                    patch.setMailbox(currentMb, included: false)
                }
                patch.setMailbox(toMailboxId, included: true)
                grouped[patch, default: []].append(email.id)
            }

            return try insertPatches(
                grouped.map { ($0.key, $0.value) }, dependsOnClientId: dependsOn, now: now, in: db
            )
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
        let t0 = PerfLogger.now()

        let outcome = try await database.writer.write { db -> (record: PendingMutationRecord, applyMs: Double, projectorMs: Double) in
            let tApply = PerfLogger.now()
            let (record, affectedThreads) = try Self.applyAndInsertEmailPatch(
                accountId: accountId,
                emailIds: emailIds,
                patch: patch,
                dependsOnClientId: dependsOnClientId,
                now: now,
                in: db
            )
            let applyMs = PerfLogger.elapsedMs(since: tApply)

            let tProj = PerfLogger.now()
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
            let projectorMs = PerfLogger.elapsedMs(since: tProj)
            return (record, applyMs, projectorMs)
        }
        let totalMs = PerfLogger.elapsedMs(since: t0)
        PerfLogger.log(
            "[ThreadPerf] MutationOutbox.enqueueEmailPatch emails=\(emailIds.count) patchKeys=\(patch.patches.count) applyMs=\(PerfLogger.formatMs(outcome.applyMs)) projectorMs=\(PerfLogger.formatMs(outcome.projectorMs)) totalWriteMs=\(PerfLogger.formatMs(totalMs))"
        )
        return outcome.record
    }

    func executeEmailPatch(_ row: PendingMutationRecord) async throws {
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

        try await markAcked(row, newState: response.newState)
    }

    // MARK: - Shared Internal SQLite Patch Helpers

    /// Returns the threads of the emails it changes here too, for their summaries.
    static func applyAndInsertEmailPatch(
        accountId: String,
        emailIds: [String],
        patch: PatchObject,
        dependsOnClientId: String?,
        now: Date,
        in db: Database
    ) throws -> (record: PendingMutationRecord, affectedThreads: Set<String>) {
        let resolvedPatch = try resolvePatchObjectMailboxIds(
            accountId: accountId,
            patches: patch.patches,
            in: db
        )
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
        let resolvedIds = try resolveMappedIds(accountId: accountId, entityType: .email, ids: emailIds, in: db)
        try MailboxCounts.remember(accountId: accountId, mutationId: record.id, emailIds: resolvedIds, in: db)
        let threads = try applyPatchLocally(
            accountId: accountId, emailIds: resolvedIds, patch: resolvedPatch, in: db
        )
        return (record, threads)
    }

    /// What a pending change does to a stored email.
    enum FlagChange {
        case patch(keywords: [String: Bool], mailboxIds: [String: Bool])
        /// A destroy: an email that is nowhere else goes, one also filed elsewhere only leaves these
        /// mailboxes, and one no longer in any of them stays as it is.
        case leave(Set<String>)

        /// From RFC 6901 JSON Pointer patch paths (`keywords/<k>`, `mailboxIds/<id>`).
        init(_ patch: PatchObject) {
            var keywords: [String: Bool] = [:]
            var mailboxIds: [String: Bool] = [:]
            for (rawPath, value) in patch.patches {
                let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                    unescapeJSONPointer(String($0))
                }
                guard segments.count == 2 else { continue }
                if segments[0] == "keywords" {
                    keywords[segments[1]] = value == .bool(true)
                } else if segments[0] == "mailboxIds" {
                    mailboxIds[segments[1]] = value == .bool(true)
                }
            }
            self = .patch(keywords: keywords, mailboxIds: mailboxIds)
        }

        /// Returns whether the email is still there.
        func apply(to keywords: inout [String: Bool], _ mailboxIds: inout Set<String>) -> Bool {
            switch self {
            case .patch(let keywordChanges, let mailboxChanges):
                for (keyword, isSet) in keywordChanges {
                    keywords[keyword] = isSet ? true : nil
                }
                for (mailboxId, isSet) in mailboxChanges {
                    if isSet { mailboxIds.insert(mailboxId) } else { mailboxIds.remove(mailboxId) }
                }
                return true
            case .leave(let sources):
                // In none at all, a later change has taken it out of the rest: see `destroyIfStillThere`.
                if !mailboxIds.isEmpty, mailboxIds.isSubset(of: sources) { return false }
                mailboxIds.subtract(sources)
                return true
            }
        }
    }

    /// Applies `patch` to those of `emailIds` that are stored, returning their thread ids.
    @discardableResult
    static func applyPatchLocally(
        accountId: String,
        emailIds: [String],
        patch: PatchObject,
        in db: Database
    ) throws -> Set<String> {
        try applyLocally([(FlagChange(patch), emailIds)], accountId: accountId, in: db)
    }

    /// Applies `changes` in order to those emails that are stored, returning their thread ids. Only their flags
    /// are read, and each email is written once, if it ends up different.
    static func applyLocally(
        _ changes: [(change: FlagChange, emailIds: [String])],
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        let ids = Array(Set(changes.flatMap(\.emailIds)))
        guard !ids.isEmpty else { return [] }
        let stored = try EmailFlags.fetch(accountId: accountId, ids: ids, in: db)
        var changed = Dictionary(uniqueKeysWithValues: stored.map {
            ($0.id, (keywords: $0.keywords, mailboxIds: $0.mailboxIds))
        })
        for (change, emailIds) in changes {
            for id in emailIds {
                guard var email = changed[id] else { continue }
                changed[id] = change.apply(to: &email.keywords, &email.mailboxIds) ? email : nil
            }
        }

        var gone: [String] = []
        for var email in stored {
            guard let (keywords, mailboxIds) = changed[email.id] else {
                gone.append(email.id)
                continue
            }
            _ = try email.update(keywords: keywords, mailboxIds: mailboxIds, accountId: accountId, in: db)
        }
        try EmailRecord.deleteEmails(accountId: accountId, ids: gone, in: db)
        return Set(stored.map(\.threadId))
    }

    /// The flags of those of `ids` that are stored, in the order of `ids`.
    private static func storedFlags(accountId: String, ids: [String], in db: Database) throws -> [EmailFlags] {
        let stored = try EmailFlags.fetch(accountId: accountId, ids: ids, in: db)
        let byId = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        return ids.compactMap { byId[$0] }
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

    /// Lightweight 2-column query (`id`, `keywordsJson`) returning only the emails in `threadId`
    /// whose current `$seen` keyword differs from `isRead` (avoiding reading large body columns or
    /// re-upserting already-read rows on multi-message thread open).
    private func fetchThreadEmailIdsNeedingReadState(
        threadId: String,
        isRead: Bool
    ) throws -> (targetIds: [String], totalCount: Int) {
        try database.reader.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, keywordsJson FROM emails WHERE accountId = ? AND threadId = ?",
                arguments: [accountId, threadId]
            )
            var targets: [String] = []
            targets.reserveCapacity(rows.count)
            for row in rows {
                let id: String = row["id"]
                let keywordsJson: String = row["keywordsJson"]
                let currentlyRead = StorageJSON.parseKeywords(from: keywordsJson)[EmailKeyword.seen] == true
                if currentlyRead != isRead {
                    targets.append(id)
                }
            }
            return (targets, rows.count)
        }
    }
}
