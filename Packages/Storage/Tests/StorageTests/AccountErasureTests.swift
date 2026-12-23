import Foundation
import GRDB
import Testing
@testable import Storage

/// Part of the serialized database suite: its suspension tests suspend every open database.
extension AppGroupDatabaseTests {
    private var marker: String { "zzsecretmarker" }

    /// Puts a row holding the marker into every table of the schema that has an `accountId`.
    private func fill(_ db: Database, accountId: String, rows: Int = 3) throws {
        for table in try AppGroupDatabase.accountTables(in: db) {
            let columns = try db.columns(in: table).filter { $0.name != "rowid" && $0.name != "state" }
            for row in 0..<rows {
                let values: [(any DatabaseValueConvertible)?] = columns.map { column in
                    if column.name == "accountId" { return accountId }
                    if column.type == "TEXT" { return "\(marker) \(accountId) \(column.name) \(row)" }
                    return row
                }
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO "\(table)" (\(columns.map(\.name).joined(separator: ",")))
                        VALUES (\(databaseQuestionMarks(count: columns.count)))
                    """,
                    arguments: StatementArguments(values)
                )
            }
        }
        // Enough to spill onto pages of its own, and indexed for search.
        try db.execute(
            sql: "UPDATE emails SET htmlBody = ? WHERE accountId = ?",
            arguments: [String(repeating: "\(marker) body ", count: 2_000), accountId]
        )
        try db.execute(sql: """
            INSERT INTO emails_fts (rowid, subject, bodyText)
            SELECT rowid, subject, htmlBody FROM emails WHERE accountId = ?
        """, arguments: [accountId])
    }

    private func counts(_ database: AppGroupDatabase, accountId: String? = nil) async throws -> [String: Int] {
        try await database.reader.read { db in
            var counts: [String: Int] = [:]
            for table in try AppGroupDatabase.accountTables(in: db) {
                counts[table] = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM \"\(table)\" WHERE ? IS NULL OR accountId = ?",
                    arguments: [accountId, accountId]
                )
            }
            return counts
        }
    }

    private func occurrences(of text: String, at url: URL) -> Bool {
        ["", "-wal"].contains { suffix in
            (try? Data(contentsOf: URL(fileURLWithPath: url.path + suffix)))?.range(of: Data(text.utf8)) != nil
        }
    }

    private func withDatabase(_ body: (AppGroupDatabase, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("erase-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.sqlite")
        let database = try AppGroupDatabase.openMainApp(
            at: url, observesSuspensionNotifications: false, observesDarwinChanges: false
        )
        try await body(database, url)
        try database.close()
    }

    @Test("Every table of the schema is partitioned by account, so erasing covers it")
    func everyTableHasAnAccount() async throws {
        let database = try AppGroupDatabase.openInMemory()
        try await database.reader.read { db in
            let tables = try String.fetchSet(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table'
                    AND name NOT LIKE 'sqlite%' AND name NOT LIKE 'emails_fts%' AND name != 'grdb_migrations'
            """)
            #expect(try Set(AppGroupDatabase.accountTables(in: db)) == tables)
        }
    }

    @Test("Nothing is left in any table, the search index, the database file or the WAL")
    func erasesEverything() async throws {
        try await withDatabase { database, url in
            try await database.writer.write { db in try fill(db, accountId: "acc-1", rows: 40) }
            // Deleted before the erase: its pages are free, but still hold it.
            try await database.writer.write { db in try db.execute(sql: "DELETE FROM emails WHERE rowid % 2 = 0") }
            #expect(try await counts(database).values.allSatisfy { $0 > 0 })
            #expect(occurrences(of: marker, at: url))

            try await database.eraseAccounts(keeping: nil)

            #expect(try await counts(database).values.allSatisfy { $0 == 0 })
            let hits = try await database.reader.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails_fts WHERE emails_fts MATCH ?", arguments: [marker])
            }
            #expect(hits == 0)
            #expect(!occurrences(of: marker, at: url))
        }
    }

    @Test("Nothing can be inserted afterwards until signing in allows it")
    func ignoresLateWrites() async throws {
        try await withDatabase { database, url in
            try await database.eraseAccounts(keeping: nil)

            try await database.writer.write { db in try fill(db, accountId: "acc-1") }
            #expect(try await counts(database).values.allSatisfy { $0 == 0 })
            #expect(!occurrences(of: marker, at: url))

            try await database.allowAccountRows()
            try await database.writer.write { db in try fill(db, accountId: "acc-2") }
            #expect(try await counts(database).values.allSatisfy { $0 > 0 })
        }
    }

    @Test("Another account's rows are removed and the kept one's stay")
    func keepsOneAccount() async throws {
        try await withDatabase { database, url in
            try await database.writer.write { db in
                try fill(db, accountId: "acc-old")
                try fill(db, accountId: "acc-new")
            }

            #expect(try database.hasRows(otherThan: "acc-new"))
            try await database.eraseAccounts(keeping: "acc-new")

            #expect(try await counts(database, accountId: "acc-old").values.allSatisfy { $0 == 0 })
            #expect(try await counts(database, accountId: "acc-new").values.allSatisfy { $0 > 0 })
            #expect(!occurrences(of: "acc-old", at: url))
            #expect(try !database.hasRows(otherThan: "acc-new"))
        }
    }

    @Test("Removing another account leaves no word of its mail in a search index of several segments")
    func keepingOneAccountPurgesItsWords() async throws {
        try await withDatabase { database, url in
            // A few among many in one segment: too few for FTS5 to merge it by itself once they are deleted.
            try await database.writer.write { db in
                for index in 0..<300 {
                    let accountId = index % 100 == 50 ? "acc-old" : "acc-new"
                    let word = accountId == "acc-old" ? "qqoldword\(index)" : "newword\(index)"
                    try EmailRecord(accountId: accountId, id: "em-\(index)", threadId: "th-\(index)", receivedAt: 1)
                        .insert(db)
                    try db.execute(
                        sql: "INSERT INTO emails_fts (rowid, subject, bodyText) VALUES (?, ?, ?)",
                        arguments: [db.lastInsertedRowID, word, word]
                    )
                }
            }
            #expect(occurrences(of: "qqoldword", at: url))

            try await database.eraseAccounts(keeping: "acc-new")

            #expect(!occurrences(of: "qqoldword", at: url))
            #expect(occurrences(of: "newword", at: url))
        }
    }

    @Test("Looking for another account's rows only reads, and seeks rather than scans")
    func checkingForOtherAccountsOnlyReads() async throws {
        try await withDatabase { database, url in
            try await database.writer.write { db in try fill(db, accountId: "acc-1") }
            // Another connection holding the write lock, as the notification extension might.
            var configuration = Configuration()
            configuration.allowsUnsafeTransactions = true
            let other = try DatabaseQueue(path: url.path, configuration: configuration)
            try await other.writeWithoutTransaction { db in try db.execute(sql: "BEGIN IMMEDIATE") }

            #expect(try !database.hasRows(otherThan: "acc-1"))
            #expect(try database.hasRows(otherThan: "acc-2"))
            try await database.reader.read { db in
                for table in try AppGroupDatabase.accountTables(in: db) {
                    let plan = try Row.fetchAll(db, sql: """
                        EXPLAIN QUERY PLAN SELECT 1 FROM "\(table)" WHERE accountId < 'a' OR accountId > 'a' LIMIT 1
                    """).map { $0["detail"] as String }.joined(separator: " ")
                    #expect(!plan.contains("SCAN"), "\(table): \(plan)")
                }
            }
            try await other.writeWithoutTransaction { db in try db.execute(sql: "ROLLBACK") }
        }
    }
}

@Suite("Attachment cache removal")
struct AttachmentCacheRemovalTests {
    @Test("A metadata write under way when the cache is removed doesn't bring the filenames back")
    func noStaleMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remove-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try AttachmentDiskCache(rootDirectory: directory)
        try cache.store(blobId: "blob-1", filename: "qqsecret.pdf", data: Data("x".utf8))
        let removed = DispatchSemaphore(value: 0)
        cache.beforeMetadataWrite.withLock { hook in
            hook = {
                Thread.detachNewThread {
                    cache.removeAll()
                    removed.signal()
                }
                // Times out if the removal rightly waits for this write.
                _ = removed.wait(timeout: .now() + 0.5)
            }
        }

        cache.evictIfNeeded()
        cache.beforeMetadataWrite.withLock { $0 = nil }
        // Signalled once by the removal, whether or not the wait above took it.
        _ = removed.wait(timeout: .now() + 1)

        let written = (try? String(contentsOf: directory.appendingPathComponent("cache_metadata.json"), encoding: .utf8))
        #expect(written?.contains("qqsecret") != true)
    }
}
