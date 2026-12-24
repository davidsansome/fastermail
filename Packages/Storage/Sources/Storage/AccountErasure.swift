import Foundation
import GRDB

extension AppGroupDatabase {
    /// The tables holding rows of an account: every table with an `accountId` column, read from the
    /// schema so that a new one can't be forgotten.
    static func accountTables(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT m.name FROM sqlite_master AS m, pragma_table_info(m.name) AS c
            WHERE m.type = 'table' AND c.name = 'accountId'
        """)
    }

    /// Whether any table holds rows of an account other than `accountId`. Read-only, and two index
    /// seeks a table, so an ordinary launch can ask without taking the write lock or scanning mail.
    public func hasRows(otherThan accountId: String) throws -> Bool {
        try reader.read { db in
            try Self.accountTables(in: db).contains { table in
                try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM \"\(table)\" WHERE accountId < ? OR accountId > ? LIMIT 1",
                    arguments: [accountId, accountId]
                ) != nil
            }
        }
    }

    /// Deletes the rows and attached files of every account but `keptAccountId` (of all of them, if `nil`),
    /// and rewrites the database files so that nothing of them is left in free pages or the WAL. The
    /// database stays in place, as the notification extension may have it open.
    ///
    /// With no account to keep, this connection then ignores every insert until ``allowAccountRows()``:
    /// whatever of the old account is still running can't write it back.
    ///
    /// - Throws: also if the files could not be rewritten; calling again completes that.
    public func eraseAccounts(keeping keptAccountId: String?) async throws {
        // First, so that the files go even if the database fails.
        if keptAccountId == nil {
            draftAttachments.close()
        }
        try await writer.writeWithoutTransaction { db in
            let tables = try Self.accountTables(in: db)
            try db.inTransaction {
                if keptAccountId == nil {
                    // At once, rather than email by email through the trigger. Also drops what the index
                    // still holds of emails deleted earlier.
                    try db.execute(sql: "INSERT INTO emails_fts(emails_fts) VALUES('delete-all')")
                }
                for table in tables {
                    try db.execute(
                        sql: "DELETE FROM \"\(table)\" WHERE accountId IS NOT ?",
                        arguments: [keptAccountId]
                    )
                }
                // Deleting row by row only marks entries as deleted: their words stay in the index's
                // segments until those are merged.
                if keptAccountId != nil {
                    try db.execute(sql: "INSERT INTO emails_fts(emails_fts) VALUES('optimize')")
                }
                return .commit
            }
            if keptAccountId == nil {
                for table in tables {
                    try db.execute(sql: """
                        CREATE TEMP TRIGGER IF NOT EXISTS "signed_out_\(table)" BEFORE INSERT ON main."\(table)"
                        BEGIN SELECT RAISE(IGNORE); END
                    """)
                }
            }
            // Even with no rows deleted: an earlier attempt may have got no further, and pages freed
            // before that still hold mail.
            try db.execute(sql: "VACUUM")
            try db.checkpoint(.truncate)
        }
        try await removeUnusedDraftAttachments()
    }

    /// Lets rows be inserted again after ``eraseAccounts(keeping:)``, for signing in.
    public func allowAccountRows() async throws {
        try await writer.writeWithoutTransaction { db in
            for table in try Self.accountTables(in: db) {
                try db.execute(sql: "DROP TRIGGER IF EXISTS temp.\"signed_out_\(table)\"")
            }
        }
        draftAttachments.open()
    }
}
