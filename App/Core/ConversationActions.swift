import Foundation
import GRDB
import JMAPClient
import Storage
import SyncEngine

/// What "Archive" takes a conversation's messages out of. Their other labels stay.
enum ArchiveSource: Sendable {
    /// For an open conversation, wherever it was opened from.
    case inbox
    /// For the list, the mailbox it shows.
    case mailbox(id: String)
}

/// The actions on whole conversations that can be started from more than one place.
extension AppRouter {
    /// The one way to archive, for the list, the open conversation's toolbar and the keyboard; the caller
    /// says what the mail leaves. Does nothing, and says nothing, if there is nothing to archive: a banner
    /// would replace the last action's Undo.
    ///
    /// - Parameter closesOpenThread: whether to close the open conversation if it is one of these.
    @discardableResult
    func archive(
        threadIds: [String],
        from source: ArchiveSource,
        engine: SyncEngine,
        closesOpenThread: Bool
    ) async -> Bool {
        let selection: Result<ArchiveSelection?, any Error>
        do {
            selection = .success(try await ArchiveSelection.read(threadIds: threadIds, from: source, engine: engine))
        } catch {
            selection = .failure(error)
        }
        if case .success(nil) = selection { return false }

        let count = threadIds.count
        return await performMove(
            count == 1 ? "archive the conversation" : "archive the conversations",
            banner: count == 1 ? "Archived conversation" : "Archived \(count) conversations",
            systemImage: "archivebox",
            engine: engine,
            emailIds: { try selection.get()?.emailIds ?? [] },
            write: { outbox, emailIds in
                guard let selected = try selection.get() else { return [] }
                if selected.mailbox.role?.lowercased() == StorageConstants.MailboxRole.inbox {
                    return try await outbox.archive(emailIds: emailIds)
                }
                guard let archiveId = selected.archiveId else {
                    throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
                }
                return try await outbox.moveToMailbox(
                    emailIds: emailIds, toMailboxId: archiveId, fromMailboxId: selected.mailbox.id
                )
            }
        ) {
            if closesOpenThread, let open = selectedThreadID, threadIds.contains(open) {
                selectedThreadID = nil
            }
        }
    }

    /// For the toolbar and the keyboard, which act on the open conversation. A second tap or key press
    /// before the first is done is ignored.
    @discardableResult
    func archiveOpenThread(engine: SyncEngine?, closesOpenThread: Bool) -> Task<Bool, Never>? {
        guard let engine, let threadId = selectedThreadID, archivingThreadId != threadId else { return nil }
        archivingThreadId = threadId
        return Task {
            defer { if archivingThreadId == threadId { archivingThreadId = nil } }
            return await archive(
                threadIds: [threadId], from: .inbox, engine: engine, closesOpenThread: closesOpenThread
            )
        }
    }

    /// Pins or unpins a conversation. Undo only touches the messages this changed.
    ///
    /// - Parameter isPinned: what the user asked for, or `nil` for the opposite of what it is.
    func setPinned(_ isPinned: Bool?, threadId: String, engine: SyncEngine) async {
        var pin = true
        var changedIds: [String] = []
        await perform("change the pin", engine: engine, write: { outbox in
            let pinnedById = try await engine.database.reader.read { [accountId = engine.accountId] db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT id, keywordsJson FROM emails WHERE accountId = ? AND threadId = ?",
                    arguments: [accountId, threadId]
                ).map { row -> (id: String, isPinned: Bool) in
                    let keywords = StorageJSON.parseKeywords(from: row["keywordsJson"])
                    return (row["id"], keywords["$flagged"] == true || keywords["$pinned"] == true)
                }
            }
            pin = isPinned ?? !pinnedById.contains(where: \.isPinned)
            changedIds = pinnedById.filter { $0.isPinned != pin }.map(\.id)
            return [try await outbox.setPinned(emailIds: changedIds, isPinned: pin)]
        }) {
            showUndoBanner(
                message: pin ? "Conversation pinned" : "Conversation unpinned",
                systemImage: pin ? "pin.fill" : "pin.slash",
                duration: 3.0,
                onUndo: { [self, pin, changedIds] in
                    Task {
                        await perform("undo", engine: engine, write: {
                            [try await $0.setPinned(emailIds: changedIds, isPinned: !pin)]
                        })
                    }
                }
            )
        }
    }

    /// `perform` for an action that moves messages, with a banner whose Undo reverses what the action changed
    /// on each message. Labels changed since, here or on another device, stay as they are.
    ///
    /// - Parameters:
    ///   - emailIds: the messages `write` is given.
    ///   - onRecorded: runs after the banner is up.
    @discardableResult
    func performMove(
        _ action: String,
        banner message: String,
        systemImage: String,
        engine: SyncEngine,
        emailIds: @MainActor () async throws -> [String],
        write: @MainActor (MutationOutbox, [String]) async throws -> [PendingMutationRecord?],
        onRecorded: @MainActor () -> Void = {},
        onRestored: @escaping @MainActor @Sendable () -> Void = {}
    ) async -> Bool {
        var reversal = MoveReversal()
        return await perform(action, engine: engine, write: { outbox in
            let ids = try await emailIds()
            let before = try await engine.database.reader.read { [accountId = engine.accountId] db in
                try EmailFlags.fetch(accountId: accountId, ids: ids, in: db)
            }
            let records = try await write(outbox, ids)
            reversal = MoveReversal(of: records.compactMap { $0 }, before: before)
            return records
        }) {
            let undoGuard = OneShotUndoGuard()
            showUndoBanner(
                message: message,
                systemImage: systemImage,
                onUndo: { [self, reversal] in
                    guard undoGuard.tryInvoke() else { return }
                    Task {
                        await perform(
                            "undo everything", engine: engine,
                            write: { try await reversal.record(in: $0, engine: engine) },
                            onRecorded: onRestored
                        )
                    }
                }
            )
            onRecorded()
        }
    }
}

/// The opposite of what an action changed, by message.
private struct MoveReversal: Sendable {
    private var emailIdsByPatch: [PatchObject: [String]] = [:]

    init() {}

    init(of records: [PendingMutationRecord], before: [EmailFlags]) {
        var patchesByEmailId: [String: [String: JSONValue]] = [:]
        for record in records {
            guard let payload = StorageJSON.decode(EmailPatchPayload.self, from: record.payloadJson) else { continue }
            for id in payload.emailIds {
                patchesByEmailId[id, default: [:]].merge(payload.patches) { $1 }
            }
        }
        // Mail that was in no mailbox can't be put back there.
        for email in before where !email.mailboxIds.isEmpty {
            let wasSet = Set(
                email.mailboxIds.map { JSONPointer.patchPath("mailboxIds", $0) }
                    + email.keywords.filter(\.value).keys.map { JSONPointer.patchPath("keywords", $0) }
            )
            var reversed = PatchObject()
            for (path, value) in patchesByEmailId[email.id] ?? [:]
            where wasSet.contains(path) != (value == .bool(true)) {
                reversed[path] = wasSet.contains(path) ? .bool(true) : .null
            }
            if !reversed.isEmpty {
                emailIdsByPatch[reversed, default: []].append(email.id)
            }
        }
    }

    /// Leaves out mail deleted since.
    func record(in outbox: MutationOutbox, engine: SyncEngine) async throws -> [PendingMutationRecord?] {
        let ids = StorageJSON.encode(emailIdsByPatch.values.flatMap { $0 })
        let stored = try await engine.database.reader.read { [accountId = engine.accountId] db in
            // A draft may have got its server id since.
            try String.fetchSet(
                db,
                sql: """
                    SELECT value FROM json_each(?) WHERE EXISTS (
                        SELECT 1 FROM emails WHERE accountId = ? AND id IN (value, (
                            SELECT serverId FROM id_mappings
                            WHERE accountId = ? AND entityType = 'Email' AND clientId = value
                        ))
                    )
                """,
                arguments: [ids, accountId, accountId]
            )
        }
        var records: [PendingMutationRecord?] = []
        for (patch, emailIds) in emailIdsByPatch {
            records.append(try await outbox.enqueueEmailPatch(emailIds: emailIds.filter(stored.contains), patch: patch))
        }
        return records
    }
}

/// The messages that archiving some conversations moves.
private struct ArchiveSelection: Sendable {
    let mailbox: MailboxRecord
    let archiveId: String?
    let emailIds: [String]

    /// `nil` if there is nothing to archive.
    static func read(
        threadIds: [String],
        from source: ArchiveSource,
        engine: SyncEngine
    ) async throws -> ArchiveSelection? {
        let accountId = engine.accountId
        let reader = engine.database.reader
        let mailboxes = try await reader.read { db in
            try MailboxRecord.fetchAll(db, sql: "SELECT * FROM mailboxes WHERE accountId = ?", arguments: [accountId])
        }
        let mailbox = switch source {
        case .inbox: mailboxes.first { $0.role?.lowercased() == StorageConstants.MailboxRole.inbox }
        case .mailbox(let id): mailboxes.first { $0.id == id }
        }
        guard let mailbox else { return nil }
        let emailIds = try await ThreadListDataLoader.snapshotEmails(
            accountId: accountId, threadIds: threadIds, inMailboxId: mailbox.id, from: reader
        ).map(\.emailId)
        guard !emailIds.isEmpty else { return nil }
        let archive = mailboxes.first { $0.role?.lowercased() == StorageConstants.MailboxRole.archive }
        return ArchiveSelection(mailbox: mailbox, archiveId: archive?.id, emailIds: emailIds)
    }
}

/// Prevents double-invocation of an Undo action (e.g., tapping banner and shaking simultaneously).
@MainActor
private final class OneShotUndoGuard {
    private var invoked = false

    func tryInvoke() -> Bool {
        guard !invoked else { return false }
        invoked = true
        return true
    }
}
