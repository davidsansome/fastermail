import Foundation
import GRDB

/// The parts of a stored email that can change, its keywords and mailboxes, read and written without
/// loading or rewriting the rest of the row (bodies included).
public struct EmailFlags: Equatable, Sendable, FetchableRecord {
    public let id: String
    public let threadId: String
    public let receivedAt: Double
    public private(set) var keywordsJson: String
    public private(set) var mailboxIdsJson: String

    public var keywords: [String: Bool] { StorageJSON.parseKeywords(from: keywordsJson) }
    public var mailboxIds: Set<String> { StorageJSON.parseMailboxIDs(from: mailboxIdsJson) }

    public init(row: Row) {
        id = row["id"]
        threadId = row["threadId"]
        receivedAt = row["receivedAt"]
        keywordsJson = row["keywordsJson"]
        mailboxIdsJson = row["mailboxIdsJson"]
    }

    /// Those of `ids` that are stored.
    public static func fetch(accountId: String, ids: [String], in db: Database) throws -> [EmailFlags] {
        let statement = try db.cachedStatement(sql: """
            SELECT id, threadId, receivedAt, keywordsJson, mailboxIdsJson FROM emails
            WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
        """)
        return try fetchAll(
            statement, arguments: [accountId, String(decoding: JSONEncoder().encode(ids), as: UTF8.self)]
        )
    }

    /// Stores `keywords` and `mailboxIds`, and returns whether either differed. Nothing is written if not.
    public mutating func update(
        keywords: [String: Bool],
        mailboxIds: Set<String>,
        accountId: String,
        in db: Database
    ) throws -> Bool {
        let mailboxesChanged = self.mailboxIds != mailboxIds
        guard mailboxesChanged || self.keywords != keywords else { return false }
        keywordsJson = StorageJSON.encode(keywords)
        if mailboxesChanged {
            mailboxIdsJson = StorageJSON.encode(Dictionary(uniqueKeysWithValues: mailboxIds.map { ($0, true) }))
        }
        try db.cachedStatement(
            sql: "UPDATE emails SET keywordsJson = ?, mailboxIdsJson = ? WHERE accountId = ? AND id = ?"
        ).execute(arguments: [keywordsJson, mailboxIdsJson, accountId, id])
        if mailboxesChanged {
            try EmailRecord.syncEmailMailboxes(
                accountId: accountId, emailId: id, mailboxIds: mailboxIds, receivedAt: receivedAt, in: db
            )
        }
        return true
    }
}
