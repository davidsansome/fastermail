import Foundation
import GRDB

/// How far back each mailbox's mail has really been fetched: every email of the mailbox newer than that is
/// stored. Older ones may be stored too (search results, whole threads), with gaps between them, so the
/// oldest stored email says nothing. A mailbox without a row reaches back to the start of the rolling window.
public enum MailboxHistory {
    public enum Reach: Equatable, Sendable {
        /// Every email received since then is stored.
        case since(Double)
        /// The whole mailbox is stored.
        case everything

        /// Stored as `fetchedBackTo`, `NULL` for the whole mailbox.
        fileprivate init(_ column: Double?) {
            self = column.map(Reach.since) ?? .everything
        }

        fileprivate var column: Double? {
            if case .since(let date) = self { date } else { nil }
        }
    }

    /// `nil` before the first sync.
    public static func reach(accountId: String, mailboxId: String, in db: Database) throws -> Reach? {
        if let row = try Row.fetchOne(
            db,
            sql: "SELECT fetchedBackTo FROM mailbox_history WHERE accountId = ? AND mailboxId = ?",
            arguments: [accountId, mailboxId]
        ) {
            return Reach(row["fetchedBackTo"])
        }
        return try Double.fetchOne(
            db,
            sql: "SELECT oldestEagerSyncDate FROM sync_states WHERE accountId = ? AND dataType = 'Email'",
            arguments: [accountId]
        ).map(Reach.since)
    }

    /// The oldest email of the last page fetched, to continue after it.
    public static func lastEmailId(accountId: String, mailboxId: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT lastEmailId FROM mailbox_history WHERE accountId = ? AND mailboxId = ?",
            arguments: [accountId, mailboxId]
        )
    }

    /// The mailboxes that reach further back than the window, or were recorded.
    public static func recorded(accountId: String, in db: Database) throws -> [String: Reach] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT mailboxId, fetchedBackTo FROM mailbox_history WHERE accountId = ?",
            arguments: [accountId]
        )
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["mailboxId"] as String, Reach($0["fetchedBackTo"])) })
    }

    /// Records that the mailbox is stored back to `reach`. Never makes it reach less far.
    public static func extend(
        accountId: String,
        mailboxId: String,
        to reach: Reach,
        lastEmailId: String?,
        in db: Database
    ) throws {
        // `MIN` of anything and `NULL` is `NULL`, so a whole mailbox stays whole.
        try db.execute(
            sql: """
                INSERT INTO mailbox_history (accountId, mailboxId, fetchedBackTo, lastEmailId) VALUES (?, ?, ?, ?)
                ON CONFLICT(accountId, mailboxId) DO UPDATE SET
                    lastEmailId = CASE
                        WHEN excluded.fetchedBackTo IS NULL OR excluded.fetchedBackTo <= fetchedBackTo
                        THEN excluded.lastEmailId ELSE lastEmailId END,
                    fetchedBackTo = MIN(fetchedBackTo, excluded.fetchedBackTo)
            """,
            arguments: [accountId, mailboxId, reach.column, lastEmailId]
        )
    }

    /// An email received at `date` was left out, so these mailboxes are only complete after it. Paging
    /// starts again at the top of that second, as the email may sort before the last one fetched.
    public static func rewind(accountId: String, mailboxIds: Set<String>, to date: Double, in db: Database) throws {
        for mailboxId in mailboxIds {
            try db.execute(
                sql: """
                    UPDATE mailbox_history SET fetchedBackTo = ?, lastEmailId = NULL
                    WHERE accountId = ? AND mailboxId = ? AND (fetchedBackTo IS NULL OR fetchedBackTo <= ?)
                """,
                arguments: [date, accountId, mailboxId, date]
            )
        }
    }

    public static func forgetAll(accountId: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM mailbox_history WHERE accountId = ?", arguments: [accountId])
    }
}
