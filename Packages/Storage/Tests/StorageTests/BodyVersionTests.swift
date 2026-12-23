import Foundation
import GRDB
import Testing
@testable import Storage

/// An open thread reads a message's body again only when its version says so, so every writer of the
/// columns behind it has to move it.
@Suite("Body version")
struct BodyVersionTests {
    private let database: AppGroupDatabase

    init() throws {
        database = try AppGroupDatabase.openInMemory()
    }

    private func version() throws -> Int {
        try database.reader.read { db in
            try Int.fetchOne(db, sql: """
                SELECT version FROM email_body_versions
                WHERE emailRowid = (SELECT rowid FROM emails WHERE id = 'e1')
            """) ?? 0
        }
    }

    private func record(
        html: String? = "<p>Hello</p>", text: String? = nil, attachments: String = "[]",
        inline: String = "[]", fetched: Bool = true
    ) -> EmailRecord {
        EmailRecord(
            accountId: "acc", id: "e1", threadId: "t1", receivedAt: 1_000, subject: "Hi",
            bodyFetched: fetched, textBody: text, htmlBody: html,
            attachmentsJson: attachments, inlinePartsJson: inline
        )
    }

    private func expectBump(_ name: String, _ bumps: Bool = true, _ write: (Database) throws -> Void) throws {
        let before = try version()
        try database.writer.write(write)
        #expect(try (version() > before) == bumps, "\(name)")
    }

    @Test("Upserts, body downloads and eviction move it when what is stored changes, and only then")
    func writers() throws {
        try database.writer.write { db in _ = try record().upsert(in: db) }
        // Same sizes as before, which is what nothing else can tell.
        try expectBump("html") { _ = try record(html: "<p>Jello</p>").upsert(in: $0) }
        try expectBump("text") { _ = try record(html: "<p>Jello</p>", text: "a").upsert(in: $0) }
        try expectBump("attachments") {
            _ = try record(html: "<p>Jello</p>", text: "a", attachments: "{}").upsert(in: $0)
        }
        try expectBump("inline parts") {
            _ = try record(html: "<p>Jello</p>", text: "a", attachments: "{}", inline: "{}").upsert(in: $0)
        }
        try expectBump("replaced wholesale") { _ = try record().upsert(in: $0, preserveFetchedBody: false) }
        try expectBump("the same again", false) { _ = try record().upsert(in: $0) }
        try expectBump("metadata only", false) { _ = try record(html: nil, fetched: false).upsert(in: $0) }

        try expectBump("body download") { try BodyCacheQueries.storeBody(of: record(html: "<p>Cello</p>"), in: $0) }
        try expectBump("same download", false) {
            try BodyCacheQueries.storeBody(of: record(html: "<p>Cello</p>"), in: $0)
        }
        try expectBump("indexing", false) { db in
            var unindexable: Set<Int64> = []
            let indexed = try FTS5Indexer().indexPending(unindexable: &unindexable, in: db)
            #expect(indexed == 1)
        }
        try expectBump("flags", false) { db in
            var flags = try #require(try EmailFlags.fetch(accountId: "acc", ids: ["e1"], in: db).first)
            let changed = try flags.update(keywords: ["$seen": true], mailboxIds: ["m"], accountId: "acc", in: db)
            #expect(changed)
        }
        try expectBump("eviction") {
            let evicted = try BodyCacheQueries.evictBodies(
                accountId: "acc", receivedBefore: 2_000, fetchedBefore: .greatestFiniteMagnitude, in: $0
            )
            #expect(evicted == 1)
        }
        try expectBump("threading headers") {
            var update = record(html: nil, fetched: false)
            update.referencesJson = #"["<a@example.com>"]"#
            _ = try update.upsert(in: $0)
        }
        // A statement nobody has written yet.
        try expectBump("any statement") { try $0.execute(sql: "UPDATE emails SET textBody = 'new'") }

        try database.writer.write { db in
            _ = try EmailRecord.deleteEmails(accountId: "acc", ids: ["e1"], in: db)
        }
        let left = try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email_body_versions") }
        #expect(left == 0)
    }

    @Test("An update without a body doesn't name the body's columns, so they are never compared")
    func metadataUpsertLeavesBodiesAlone() throws {
        try database.writer.write { db in
            _ = try record().upsert(in: db)
            try db.execute(sql: "CREATE TEMP TABLE named (x)")
            // Fires for a column in `SET`, changed or not.
            try db.execute(sql: """
                CREATE TEMP TRIGGER naming AFTER UPDATE OF
                    plainTextExtracted, textBody, htmlBody, attachmentsJson, inlinePartsJson ON main.emails
                BEGIN INSERT INTO named VALUES (1); END
            """)
            var update = record(html: nil, fetched: false)
            update.subject = "Changed"
            _ = try update.upsert(in: db)
            let named = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM named")
            #expect(named == 0)
            let stored = try #require(try EmailRecord.fetchOne(accountId: "acc", id: "e1", in: db))
            #expect(stored.subject == "Changed")
            #expect(stored.htmlBody == "<p>Hello</p>")
            #expect(stored.bodyFetched)
        }
    }

    @Test("A write by the notification extension moves it too")
    func extensionWriter() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("version-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")
        let app = try AppGroupDatabase.openMainApp(
            at: url, observesSuspensionNotifications: false, observesDarwinChanges: false
        )
        try app.writer.write { db in _ = try record().upsert(in: db) }
        let nse = try AppGroupDatabase.openForExtension(at: url, owner: ExtensionOwner(notificationCenter: NotificationCenter()))
        try nse.writer.write { db in _ = try record(html: "<p>Jello</p>").upsert(in: db) }
        let version = try app.reader.read { try Int.fetchOne($0, sql: "SELECT version FROM email_body_versions") }
        #expect(version == 1)
    }
}
