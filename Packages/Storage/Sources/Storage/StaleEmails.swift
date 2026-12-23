import Foundation
import GRDB

/// Stored emails whose `mailboxIds` and `keywords` may be out of date, or which the server may no longer
/// have, because changes were missed. Each is checked against the server, then removed from here.
public enum StaleEmails {
    /// Queues every stored email but `current`, which the server has just returned, replacing what was
    /// queued before. Those on show first: received since `recentSince`, in the Inbox, or pinned.
    public static func queueAll(accountId: String, except current: [String], recentSince: Double, in db: Database) throws {
        try db.execute(sql: "DELETE FROM stale_emails WHERE accountId = ?", arguments: [accountId])
        // `c-` IDs exist only on this phone.
        try db.execute(
            sql: """
                INSERT INTO stale_emails (accountId, priority, emailId)
                SELECT e.accountId,
                    CASE WHEN e.receivedAt >= ?
                        OR json_extract(e.keywordsJson, '$."$flagged"')
                        OR json_extract(e.keywordsJson, '$."$pinned"')
                        OR EXISTS (
                            SELECT 1 FROM email_mailboxes AS em
                            JOIN mailboxes AS m ON m.accountId = em.accountId AND m.id = em.mailboxId
                            WHERE em.accountId = e.accountId AND em.emailId = e.id AND m.role = 'inbox'
                        )
                    THEN 0 ELSE 1 END,
                    e.id
                FROM emails AS e
                WHERE e.accountId = ? AND e.id NOT GLOB 'c-*' AND e.id NOT IN (SELECT value FROM json_each(?))
            """,
            arguments: [recentSince, accountId, String(decoding: JSONEncoder().encode(current), as: UTF8.self)]
        )
    }

    /// Queues those of `ids` that are stored, to be checked with what is on show.
    public static func queue(accountId: String, ids: Set<String>, in db: Database) throws {
        guard !ids.isEmpty else { return }
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO stale_emails (accountId, priority, emailId)
                SELECT accountId, 0, id FROM emails
                WHERE accountId = ? AND id NOT GLOB 'c-*' AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(Array(ids))]
        )
    }

    /// Up to `limit` queued IDs of one kind: those on show while there are any, then the rest.
    public static func next(accountId: String, limit: Int, in db: Database) throws -> (ids: [String], onShow: Bool) {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT priority, emailId FROM stale_emails WHERE accountId = ? ORDER BY priority, emailId LIMIT ?",
            arguments: [accountId, limit]
        )
        let priority: Int = rows.first?["priority"] ?? 0
        return (rows.filter { $0["priority"] == priority }.map { $0["emailId"] }, priority == 0)
    }

    public static func remove(accountId: String, ids: [String], in db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM stale_emails
                WHERE accountId = ? AND priority IN (0, 1) AND emailId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, String(decoding: JSONEncoder().encode(ids), as: UTF8.self)]
        )
    }
}
