import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Patching flags leaves the rest of the email alone")
struct EmailPatchTests {
    private static let ids = ["em-1", "em-2", "em-3"]

    /// Cached, search-indexed emails in the inbox, one thread each.
    private func makeDatabase() throws -> AppGroupDatabase {
        let db = try AppGroupDatabase.openInMemory()
        try db.writer.write { db in
            try AccountRecord(accountId: "a").insert(db)
            for (i, id) in Self.ids.enumerated() {
                try EmailRecord(
                    accountId: "a", id: id, threadId: "t-\(id)", receivedAt: Double(100 + i), subject: "Quarterly report",
                    preview: "preview", keywordsJson: #"{"$flagged":true}"#, mailboxIdsJson: #"{"inbox":true}"#,
                    bodyFetched: true, plainTextExtracted: "xylophone", textBody: "xylophone",
                    htmlBody: "<p>xylophone</p>", attachmentsJson: #"[{"blobId":"b"}]"#,
                    inlinePartsJson: #"[{"blobId":"c"}]"#
                ).upsert(in: db)
            }
            _ = try FTS5Indexer().indexPending(accountId: "a", in: db)
            try db.execute(sql: "UPDATE emails SET bodyFetchedAt = 1, ftsIndexedAt = 2")
        }
        return db
    }

    private func patch(keywords: [String: Bool] = [:], mailboxes: [String: Bool] = [:]) -> PatchObject {
        var patch = PatchObject()
        for (keyword, present) in keywords { patch.setKeyword(keyword, present: present) }
        for (mailbox, included) in mailboxes { patch.setMailbox(mailbox, included: included) }
        return patch
    }

    private func apply(_ patch: PatchObject, to ids: [String], in db: Database) throws -> Set<String> {
        try MutationOutbox.applyPatchLocally(accountId: "a", emailIds: ids, patch: patch, in: db)
    }

    /// Every column but the two a patch may change.
    private func otherColumns(_ db: Database) throws -> [[String: DatabaseValue]] {
        try Row.fetchAll(db, sql: "SELECT * FROM emails ORDER BY id").map { row in
            var columns = Dictionary(row.map { ($0, $1) }) { first, _ in first }
            columns["keywordsJson"] = nil
            columns["mailboxIdsJson"] = nil
            return columns
        }
    }

    private func mailboxIndex(_ db: Database, of id: String) throws -> Set<String> {
        try Set(String.fetchAll(db, sql: "SELECT mailboxId FROM email_mailboxes WHERE emailId = ?", arguments: [id]))
    }

    @Test(arguments: [
        (["$seen": true], [:], ["$flagged", "$seen"], ["inbox"]),
        (["$flagged": false], [:], [], ["inbox"]),
        ([:], ["label": true], ["$flagged"], ["inbox", "label"]),
        ([:], ["inbox": false, "archive": true], ["$flagged"], ["archive"]),
    ] as [([String: Bool], [String: Bool], Set<String>, Set<String>)])
    func onlyFlagsChange(
        keywords: [String: Bool], mailboxes: [String: Bool], expectedKeywords: Set<String>, expectedMailboxes: Set<String>
    ) throws {
        let database = try makeDatabase()
        try database.writer.write { db in
            let before = try otherColumns(db)
            let threads = try apply(patch(keywords: keywords, mailboxes: mailboxes), to: ["em-1"], in: db)
            #expect(threads == ["t-em-1"])
            #expect(try otherColumns(db) == before)
            let email = try #require(try EmailRecord.fetchOne(accountId: "a", id: "em-1", in: db))
            #expect(Set(email.parsedKeywords.keys) == expectedKeywords)
            #expect(email.parsedMailboxIds == expectedMailboxes)
            #expect(try mailboxIndex(db, of: "em-1") == expectedMailboxes)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails_fts WHERE emails_fts MATCH 'xylophone'") == 3)
        }
    }

    @Test func missingEmailAndUnchangedPatchWriteNothing() throws {
        let database = try makeDatabase()
        try database.writer.write { db in
            let changes = db.totalChangesCount
            let missing = try apply(patch(keywords: ["$seen": true]), to: ["gone"], in: db)
            #expect(missing.isEmpty)
            // Already so: the thread is still reported, for the projector.
            let same = patch(keywords: ["$flagged": true, "$seen": false], mailboxes: ["inbox": true])
            let reported = try apply(same, to: ["em-1", "gone"], in: db)
            #expect(reported == ["t-em-1"])
            #expect(db.totalChangesCount == changes)
        }
    }

    @Test func manyAtOnceMatchesOneByOne() throws {
        let together = try makeDatabase()
        let apart = try makeDatabase()
        let change = patch(keywords: ["$seen": true], mailboxes: ["inbox": false, "archive": true])
        let ids = Self.ids + ["gone", "em-1"]

        let threads = try together.writer.write { try apply(change, to: ids, in: $0) }
        let separate = try apart.writer.write { db in
            try ids.reduce(into: Set<String>()) { $0.formUnion(try apply(change, to: [$1], in: db)) }
        }

        #expect(threads == separate)
        let stored: (Database) throws -> [Row] = { db in
            try Row.fetchAll(db, sql: """
                SELECT e.id, e.keywordsJson, e.mailboxIdsJson, m.mailboxId, m.receivedAt
                FROM emails e JOIN email_mailboxes m ON m.emailId = e.id ORDER BY e.id, m.mailboxId
            """)
        }
        let bulk = try together.reader.read(stored)
        let single = try apart.reader.read(stored)
        #expect(bulk == single)
    }

    @Test @MainActor func observersSeeAChange() async throws {
        let database = try makeDatabase()
        let seen = Mutex<[String]>([])
        let observation = ValueObservation.tracking { db in
            try String.fetchOne(db, sql: "SELECT keywordsJson FROM emails WHERE id = 'em-1'") ?? ""
        }.removeDuplicates()
        let cancellable = observation.start(
            in: database.reader, scheduling: .async(onQueue: .global()), onError: { _ in },
            onChange: { value in seen.withLock { $0.append(value) } }
        )
        defer { cancellable.cancel() }

        try await database.writer.write { db in
            _ = try apply(patch(keywords: ["$seen": true]), to: ["em-1"], in: db)
        }
        for _ in 0..<200 where seen.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(seen.withLock { $0.last }?.contains("$seen") == true)
    }

    /// With many ids, SQLite must still look each one up rather than walk every email of the account.
    @Test func threadIdsOfManyEmailsAreLookedUpById() throws {
        let database = try makeDatabase()
        try database.writer.write { db in
            let statements = Mutex<[String]>([])
            db.trace { event in
                if case .statement(let statement) = event {
                    statements.withLock { $0.append(statement.expandedSQL) }
                }
            }
            let ids = (0..<500).map { "em-\($0)" }
            _ = try MutationOutbox.fetchThreadIds(accountId: "a", emailIds: ids, in: db)
            db.trace(options: [])

            let query = try #require(statements.withLock { $0 }.first { $0.contains("threadId") })
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(query)").map { $0["detail"] as String }
            #expect(plan.contains { $0.contains("accountId=? AND id=?") }, "\(plan)")
        }
    }
}
