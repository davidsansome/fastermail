import Foundation
import GRDB

/// How many threads each mailbox holds, and how many of them are unread.
///
/// The phone stores only part of the mail, so stored mail can't be counted: the figures are the server's
/// (`mailboxes.unreadThreads` / `totalThreads`), plus what the user's changes that the server may not have
/// counted yet do to them: how the stored mail counts now, less how it counted as the server last had it
/// (`mutation_email_bases`). Nothing is kept up to date, so a change the server turns out to have, or
/// refuses, or mail arriving in the same conversation, needs no correction. Drafts and Scheduled are stored whole, and
/// are counted here once their history says so. Everything that shows a count reads it from here.
public enum MailboxCounts {
    public typealias Counts = MailboxHierarchy.MailboxCounts

    /// What one change adds to a mailbox's figures.
    public struct Change: Codable, Equatable, Sendable {
        public var unread: Int
        public var total: Int

        public init(unread: Int = 0, total: Int = 0) {
            self.unread = unread
            self.total = total
        }
    }

    /// The counts of `mailboxes`, by id.
    public static func load(
        accountId: String,
        of mailboxes: [MailboxRecord],
        in db: Database
    ) throws -> [String: Counts] {
        var (pending, emptying) = try pendingChanges(accountId: accountId, in: db)
        // Mail can be moved to a label before the server has given it its ID.
        for clientId in pending.keys where !mailboxes.contains(where: { $0.id == clientId }) {
            guard let serverId = try String.fetchOne(
                db,
                sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = 'Mailbox' AND clientId = ?",
                arguments: [accountId, clientId]
            ), let change = pending.removeValue(forKey: clientId) else { continue }
            pending[serverId, default: Change()].unread += change.unread
            pending[serverId, default: Change()].total += change.total
        }

        var result: [String: Counts] = [:]
        for mailbox in mailboxes {
            let change = pending[mailbox.id] ?? Change()
            var counts = Counts(
                unreadCount: max(0, mailbox.unreadThreads + change.unread),
                totalCount: max(0, mailbox.totalThreads + change.total)
            )
            let role = mailbox.role?.lowercased()
            let isStoredWhole = try (role == StorageConstants.MailboxRole.drafts
                || role == StorageConstants.MailboxRole.scheduled)
                && MailboxHistory.reach(accountId: accountId, mailboxId: mailbox.id, in: db) == .everything
            // While a mailbox is being emptied, all there is to it is what has arrived since.
            if isStoredWhole || emptying.contains(mailbox.id) {
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*), COALESCE(SUM(isUnread), 0) FROM thread_mailbox_summaries
                        WHERE accountId = ? AND mailboxId = ?
                    """,
                    arguments: [accountId, mailbox.id]
                )
                counts = Counts(unreadCount: row?[1] ?? 0, totalCount: row?[0] ?? 0)
            }
            result[mailbox.id] = counts
        }
        return result
    }

    // MARK: - Pending Changes

    /// Notes how `emailIds` are before the change of `mutationId` is applied to them. Call before applying.
    public static func remember(accountId: String, mutationId: String, emailIds: [String], in db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO mutation_email_bases
                SELECT accountId, ?, id, threadId, keywordsJson, mailboxIdsJson FROM emails
                WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [mutationId, accountId, StorageJSON.encode(emailIds)]
        )
    }

    /// `mutationId` is part of emptying `mailboxId`, every email of which is to go.
    public static func markEmptying(accountId: String, mailboxId: String, mutationId: String, in db: Database) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO mutation_email_bases VALUES (?, ?, '', '', '{}', ?)",
            arguments: [accountId, mutationId, StorageJSON.encode([mailboxId: true])]
        )
    }

    /// The server's state of these emails has been stored, along with its mailbox figures.
    public static func serverHas(_ records: [EmailRecord], in db: Database) throws {
        guard try Int.fetchOne(db, sql: "SELECT 1 FROM mutation_email_bases LIMIT 1") != nil else { return }
        for record in records {
            try db.execute(
                sql: """
                    UPDATE mutation_email_bases SET threadId = ?, keywordsJson = ?, mailboxIdsJson = ?
                    WHERE accountId = ? AND emailId = ?
                """,
                arguments: [record.threadId, record.keywordsJson, record.mailboxIdsJson, record.accountId, record.id]
            )
        }
    }

    public static func serverDestroyed(accountId: String, emailIds: [String], in db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM mutation_email_bases
                WHERE accountId = ? AND emailId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(emailIds)]
        )
    }

    /// Figures asked for at `requestedAt` have been stored: they include every change the server had
    /// accepted by then.
    public static func serverCounted(accountId: String, requestedAt: Double, in db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM mutation_email_bases
                WHERE accountId = ?1 AND mutationId IN (
                    SELECT id FROM pending_mutations WHERE accountId = ?1 AND state = 'acked' AND updatedAt <= ?2
                )
            """,
            arguments: [accountId, requestedAt]
        )
    }

    /// What the pending changes add to the server's figures, by mailbox id, and which mailboxes are being
    /// emptied.
    private static func pendingChanges(
        accountId: String, in db: Database
    ) throws -> (changes: [String: Change], emptying: Set<String>) {
        // A refused change counts for nothing. Where several touch an email, the first knows what the
        // server has.
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT b.emailId, b.threadId, b.keywordsJson, b.mailboxIdsJson
                FROM mutation_email_bases b
                JOIN pending_mutations m ON m.accountId = b.accountId AND m.id = b.mutationId
                WHERE b.accountId = ? AND m.state IN ('queued', 'inFlight', 'needsReconcile', 'acked')
                ORDER BY m.rowid
            """,
            arguments: [accountId]
        )
        var bases: [String: StoredEmail] = [:]
        var emptying = Set<String>()
        while let row = try rows.next() {
            let email = StoredEmail(row)
            if email.id.isEmpty {
                emptying.formUnion(StorageJSON.parseMailboxIDs(from: email.mailboxIdsJson))
            } else if bases[email.id] == nil {
                bases[email.id] = email
            }
        }
        guard !bases.isEmpty else { return ([:], emptying) }

        var now: [String: StoredEmail] = [:]
        let stored = try Row.fetchCursor(
            db,
            sql: """
                SELECT id AS emailId, threadId, keywordsJson, mailboxIdsJson FROM emails
                WHERE accountId = ? AND threadId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(Array(Set(bases.values.map(\.threadId))))]
        )
        while let row = try stored.next() {
            let email = StoredEmail(row)
            now[email.id] = email
        }
        let trashId = try String.fetchOne(
            db,
            sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) = ?",
            arguments: [accountId, StorageConstants.MailboxRole.trash]
        )
        let after = count(now.values, trashId: trashId)
        let before = count(now.merging(bases) { _, base in base }.values, trashId: trashId)

        var changes: [String: Change] = [:]
        for mailboxId in Set(before.keys).union(after.keys) {
            changes[mailboxId] = Change(
                unread: (after[mailboxId]?.unread ?? 0) - (before[mailboxId]?.unread ?? 0),
                total: (after[mailboxId]?.total ?? 0) - (before[mailboxId]?.total ?? 0)
            )
        }
        return (changes, emptying)
    }

    private struct StoredEmail {
        let id: String
        let threadId: String
        let keywordsJson: String
        let mailboxIdsJson: String

        init(_ row: Row) {
            id = row["emailId"]
            threadId = row["threadId"]
            keywordsJson = row["keywordsJson"]
            mailboxIdsJson = row["mailboxIdsJson"]
        }
    }

    /// Where the threads of `emails` count, by mailbox.
    private static func count(_ emails: some Sequence<StoredEmail>, trashId: String?) -> [String: Change] {
        var threads: [String: (mailboxIds: Set<String>, isUnread: Bool, isUnreadInTrash: Bool)] = [:]
        for email in emails {
            let keywords = StorageJSON.parseKeywords(from: email.keywordsJson)
            let mailboxIds = StorageJSON.parseMailboxIDs(from: email.mailboxIdsJson)
            var thread = threads[email.threadId] ?? ([], false, false)
            thread.mailboxIds.formUnion(mailboxIds)
            if keywords["$seen"] != true && keywords["$draft"] != true {
                // RFC 8621 §2: unread mail only in Trash counts for Trash alone, and other mail not for it.
                if let trashId, mailboxIds.contains(trashId) {
                    thread.isUnreadInTrash = true
                    if mailboxIds.count > 1 { thread.isUnread = true }
                } else {
                    thread.isUnread = true
                }
            }
            threads[email.threadId] = thread
        }

        var counts: [String: Change] = [:]
        for thread in threads.values {
            for mailboxId in thread.mailboxIds {
                let isUnread = mailboxId == trashId ? thread.isUnreadInTrash : thread.isUnread
                counts[mailboxId, default: Change()].total += 1
                counts[mailboxId, default: Change()].unread += isUnread ? 1 : 0
            }
        }
        return counts
    }
}
