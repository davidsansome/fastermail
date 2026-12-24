import Foundation
import GRDB
import Storage

/// What the server doesn't have yet, and signing out would therefore destroy.
public struct UnsentWork: Sendable, Equatable {
    public var messages: Int
    public var drafts: Int
    public var otherChanges: Int

    public init(messages: Int = 0, drafts: Int = 0, otherChanges: Int = 0) {
        self.messages = messages
        self.drafts = drafts
        self.otherChanges = otherChanges
    }

    public var isEmpty: Bool { messages + drafts + otherChanges == 0 }

    /// What to tell the user before destroying it, or `nil` if there is nothing.
    public var warning: String? {
        let parts = [(messages, "message"), (drafts, "draft"), (otherChanges, messages + drafts == 0 ? "change" : "other change")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        guard !parts.isEmpty else { return nil }
        let list = parts.count < 3
            ? parts.joined(separator: " and ")
            : "\(parts[0]), \(parts[1]) and \(parts[2])"
        let verb = messages + drafts + otherChanges == 1 ? "hasn't" : "haven't"
        return "\(list) \(verb) been sent or saved."
    }
}

extension UnsentWork {
    /// What signing in as `accountId` would destroy: the unsent work of any other account still stored.
    public static func ofAccounts(otherThan accountId: String, in database: AppGroupDatabase) async throws -> UnsentWork {
        try await database.reader.read { db in
            let others = try String.fetchAll(
                db,
                sql: """
                    SELECT accountId FROM pending_mutations WHERE accountId < ? OR accountId > ?
                    UNION SELECT accountId FROM local_drafts WHERE accountId < ? OR accountId > ?
                """,
                arguments: [accountId, accountId, accountId, accountId]
            )
            return try others.reduce(into: UnsentWork()) { total, other in
                let work = try fetch(accountId: other, in: db)
                total.messages += work.messages
                total.drafts += work.drafts
                total.otherChanges += work.otherChanges
            }
        }
    }

    fileprivate static func fetch(accountId: String, in db: Database) throws -> UnsentWork {
        let unresolved = "state IN ('queued', 'inFlight', 'needsReconcile')"
        let sends = try Set(String.fetchAll(
            db,
            sql: """
                SELECT IFNULL(targetId, id) FROM pending_mutations
                WHERE accountId = ? AND mutationType = ? AND \(unresolved)
            """,
            arguments: [accountId, MutationType.submitEmail.rawValue]
        ))
        // Still to be uploaded, or refused and not saved since.
        let drafts = try Set(String.fetchAll(
            db,
            sql: """
                SELECT d.clientId FROM local_drafts AS d
                JOIN pending_mutations AS p ON p.accountId = d.accountId AND p.targetId = d.clientId
                WHERE d.accountId = ? AND p.mutationType IN (?, ?)
                    AND (p.\(unresolved) OR (p.state = 'failed'
                        AND (IFNULL(d.serverEmailId, '') = '' OR p.updatedAt >= d.updatedAt)))
            """,
            arguments: [accountId, MutationType.draftSync.rawValue, MutationType.submitEmail.rawValue]
        )).union(LocalDraftRecord.withLocalFiles(accountId: accountId, in: db)
            .filter(\.hasUnfinishedAttachments).map(\.clientId))
        let others = try Int.fetchOne(
            db,
            sql: """
                SELECT COUNT(*) FROM pending_mutations
                WHERE accountId = ? AND mutationType NOT IN (?, ?) AND \(unresolved)
            """,
            arguments: [accountId, MutationType.draftSync.rawValue, MutationType.submitEmail.rawValue]
        ) ?? 0
        return UnsentWork(messages: sends.count, drafts: drafts.subtracting(sends).count, otherChanges: others)
    }
}

extension SyncEngine {
    /// Throws if the database can't be read, which must not pass for "nothing unsent".
    public func unsentWork() async throws -> UnsentWork {
        try await database.reader.read { [accountId] db in
            try UnsentWork.fetch(accountId: accountId, in: db)
        }
    }
}
