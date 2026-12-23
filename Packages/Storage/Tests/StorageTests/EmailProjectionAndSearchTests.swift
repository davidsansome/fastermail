import Foundation
import GRDB
import SQLite3
import Testing
@testable import Storage

@Suite("Email Upsert, ThreadSummaryProjector & FTS5Indexer")
struct EmailProjectionAndSearchTests {
    private let projector = ThreadSummaryProjector()
    private let indexer = FTS5Indexer()

    private func seedStandardMailboxes(accountId: String = "acc-1", in db: Database) throws {
        let mailboxes = [
            MailboxRecord(accountId: accountId, id: "mb-inbox", name: "Inbox", role: "inbox", sortOrder: 1),
            MailboxRecord(accountId: accountId, id: "mb-archive", name: "Archive", role: "archive", sortOrder: 2),
            MailboxRecord(accountId: accountId, id: "mb-trash", name: "Trash", role: "trash", sortOrder: 3),
            MailboxRecord(accountId: accountId, id: "mb-junk", name: "Spam", role: "junk", sortOrder: 4),
            MailboxRecord(accountId: accountId, id: "mb-work", name: "Work", role: nil, sortOrder: 5),
            MailboxRecord(accountId: accountId, id: "mb-finance", name: "Finance", role: nil, sortOrder: 6),
        ]
        for mb in mailboxes {
            try mb.save(db)
        }
    }

    // MARK: - ON CONFLICT DO UPDATE rowid stability

    @Test("EmailRecord.upsert uses ON CONFLICT DO UPDATE and preserves stable rowid, cached body, and ftsIndexedAt")
    func emailUpsertPreservesRowIDAndBody() throws {
        let storage = try AppGroupDatabase.openInMemory()
        defer { try? storage.close() }

        let initial = EmailRecord(
            accountId: "acc-1",
            id: "e-1",
            threadId: "t-1",
            receivedAt: 1000,
            subject: "Initial Subject",
            fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice", email: "alice@example.com")]),
            preview: "Hello world",
            keywordsJson: "{}",
            mailboxIdsJson: #"{"mb-inbox":true}"#,
            bodyFetched: true,
            needsFtsIndex: true,
            plainTextExtracted: "Full body text here",
            textBody: "Full body text here",
            htmlBody: "<p>Full body text here</p>"
        )

        let rowid1 = try storage.writer.write { db -> Int64 in
            let rowid = try initial.upsert(in: db)
            try indexer.indexPending(accountId: "acc-1", in: db)
            return rowid
        }

        let afterIndex = try storage.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-1", id: "e-1", in: db)
        }
        #expect(afterIndex?.rowid == rowid1)
        #expect(afterIndex?.needsFtsIndex == false)
        #expect(afterIndex?.ftsIndexedAt != nil)
        let indexedAt = afterIndex?.ftsIndexedAt

        // Upsert metadata-only update (e.g. JMAP keyword/mailbox refresh with default needsFtsIndex = true).
        let metadataRefresh = EmailRecord(
            accountId: "acc-1",
            id: "e-1",
            threadId: "t-1",
            receivedAt: 1000,
            subject: "Initial Subject",
            fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice", email: "alice@example.com")]),
            preview: "Hello world",
            keywordsJson: #"{"$seen":true,"$flagged":true}"#,
            mailboxIdsJson: #"{"mb-archive":true,"mb-work":true}"#,
            bodyFetched: false,
            ftsIndexedAt: nil,
            plainTextExtracted: nil,
            textBody: nil,
            htmlBody: nil
        )

        let rowid2 = try storage.writer.write { db in
            try metadataRefresh.upsert(in: db)
        }
        #expect(rowid2 == rowid1, "rowid MUST remain stable across upserts")

        let afterRefresh = try storage.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-1", id: "e-1", in: db)
        }
        #expect(afterRefresh?.rowid == rowid1)
        #expect(afterRefresh?.bodyFetched == true)
        #expect(afterRefresh?.textBody == "Full body text here")
        #expect(afterRefresh?.htmlBody == "<p>Full body text here</p>")
        #expect(afterRefresh?.needsFtsIndex == false, "Keyword/mailbox-only upsert must not force FTS reindex")
        #expect(afterRefresh?.ftsIndexedAt == indexedAt, "ftsIndexedAt must never be cleared on upsert")
        #expect(afterRefresh?.isUnread == false)
        #expect(afterRefresh?.isPinned == true)

        // Verify email_mailboxes was kept in sync.
        let mailboxIds = try storage.reader.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT mailboxId FROM email_mailboxes WHERE accountId = 'acc-1' AND emailId = 'e-1' ORDER BY mailboxId"
            )
        }
        #expect(mailboxIds == ["mb-archive", "mb-work"])
    }

    // MARK: - ThreadSummaryProjector: Per-Mailbox Labels, Trash/Junk Exclusion & Smart Views

    @Test("ThreadSummaryProjector enforces per-mailbox Labels semantics, Trash/Junk exclusion, and Smart Views")
    func threadSummaryProjectorLabelsAndTrashJunk() throws {
        let storage = try AppGroupDatabase.openInMemory()
        defer { try? storage.close() }

        try storage.writer.write { db in
            try seedStandardMailboxes(in: db)

            // Message 1: t=100, read, unpinned, no attachment, in Inbox + Work
            try EmailRecord(
                accountId: "acc-1",
                id: "e-1",
                threadId: "t-1",
                receivedAt: 100,
                subject: "Project Launch",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice", email: "alice@example.com")]),
                preview: "First message",
                hasAttachment: false,
                keywordsJson: #"{"$seen":true}"#,
                mailboxIdsJson: #"{"mb-inbox":true,"mb-work":true}"#
            ).upsert(in: db)

            // Message 2: t=200, unread, pinned, has attachment, in Inbox ONLY (not Work)
            try EmailRecord(
                accountId: "acc-1",
                id: "e-2",
                threadId: "t-1",
                receivedAt: 200,
                subject: "Re: Project Launch",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
                preview: "Second message with spec",
                hasAttachment: true,
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"mb-inbox":true}"#
            ).upsert(in: db)

            // Message 3: t=300, unread, pinned, in Trash (must NEVER affect Inbox/Work/Smart Views!)
            try EmailRecord(
                accountId: "acc-1",
                id: "e-3",
                threadId: "t-1",
                receivedAt: 300,
                subject: "Deleted reply",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Charlie", email: "charlie@example.com")]),
                preview: "Trashed message",
                hasAttachment: true,
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"mb-trash":true}"#
            ).upsert(in: db)

            // Separate thread t-junk: unread + pinned + attachment in Junk ONLY
            try EmailRecord(
                accountId: "acc-1",
                id: "e-junk",
                threadId: "t-junk",
                receivedAt: 400,
                subject: "You won a prize!",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Spammer", email: "spam@bad.test")]),
                preview: "Click here",
                hasAttachment: true,
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"mb-junk":true}"#
            ).upsert(in: db)

            try projector.recompute(accountId: "acc-1", threadIds: ["t-1", "t-junk"], in: db)
        }

        try storage.reader.read { db in
            // 1. Inbox view of t-1: sees e-1 and e-2 ONLY (Trash e-3 excluded).
            let inboxPage = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: "mb-inbox", in: db)
            #expect(inboxPage.items.count == 1)
            let inboxSummary = try #require(inboxPage.items.first)
            #expect(inboxSummary.threadId == "t-1")
            #expect(inboxSummary.latestReceivedAt == 200)
            #expect(inboxSummary.latestEmailId == "e-2")
            #expect(inboxSummary.messageCount == 2)
            #expect(inboxSummary.unreadCount == 1)
            #expect(inboxSummary.isUnread == true)
            #expect(inboxSummary.isPinned == true)
            #expect(inboxSummary.hasAttachment == true)
            #expect(inboxSummary.parsedParticipants.map(\.email) == ["alice@example.com", "bob@example.com"])

            // 2. Work label view of t-1: per-mailbox semantics -> sees ONLY e-1!
            let workPage = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: "mb-work", in: db)
            #expect(workPage.items.count == 1)
            let workSummary = try #require(workPage.items.first)
            #expect(workSummary.latestReceivedAt == 100)
            #expect(workSummary.latestEmailId == "e-1")
            #expect(workSummary.messageCount == 1)
            #expect(workSummary.unreadCount == 0)
            #expect(workSummary.isUnread == false)
            #expect(workSummary.isPinned == false)
            #expect(workSummary.hasAttachment == false)

            // 3. Trash view of t-1: sees e-3 ONLY!
            let trashPage = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: "mb-trash", in: db)
            #expect(trashPage.items.count == 1)
            let trashSummary = try #require(trashPage.items.first)
            #expect(trashSummary.threadId == "t-1")
            #expect(trashSummary.latestReceivedAt == 300)
            #expect(trashSummary.latestEmailId == "e-3")
            #expect(trashSummary.messageCount == 1)

            // 4. Junk view sees t-junk, and Smart Views exclude both Trash (e-3) and Junk (t-junk).
            let junkPage = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: "mb-junk", in: db)
            #expect(junkPage.items.map(\.threadId) == ["t-junk"])

            for smartView in StorageConstants.SmartView.all {
                let page = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: smartView, in: db)
                #expect(page.items.map(\.threadId) == ["t-1"], "Smart view \(smartView) must include t-1 and exclude t-junk")
                #expect(page.items.first?.latestReceivedAt == 200, "Smart view \(smartView) must exclude trashed e-3")
            }
        }

        // Now move e-2 into Trash and recompute: t-1 should disappear from all Smart Views
        // and revert in Inbox to e-1 (read, unpinned, no attachment, latestReceivedAt == 100).
        try storage.writer.write { db in
            try EmailRecord(
                accountId: "acc-1",
                id: "e-2",
                threadId: "t-1",
                receivedAt: 200,
                subject: "Re: Project Launch",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
                preview: "Second message with spec",
                hasAttachment: true,
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"mb-trash":true}"#
            ).upsert(in: db)

            try projector.recompute(accountId: "acc-1", threadIds: ["t-1"], in: db)
        }

        try storage.reader.read { db in
            let inbox = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: "mb-inbox", in: db)
            let summary = try #require(inbox.items.first)
            #expect(summary.latestReceivedAt == 100)
            #expect(summary.isUnread == false)
            #expect(summary.isPinned == false)
            #expect(summary.hasAttachment == false)

            for smartView in StorageConstants.SmartView.all {
                let page = try projector.fetchThreadPage(accountId: "acc-1", mailboxId: smartView, in: db)
                #expect(page.items.isEmpty, "Smart view \(smartView) should be empty after e-2 moved to Trash")
            }
        }
    }

    // MARK: - Keyset Pagination + Covering Index Plan

    @Test("Keyset pagination orders pinned-first, breaks timestamp ties cleanly, and uses covering index")
    func threadSummaryKeysetPagination() throws {
        let storage = try AppGroupDatabase.openInMemory()
        defer { try? storage.close() }

        // Seed 12 threads: 3 pinned (including 2 with identical timestamps) + 9 unpinned (including 3 with identical timestamps).
        struct Seed {
            let id: String
            let receivedAt: Double
            let pinned: Bool
        }
        let seeds: [Seed] = [
            Seed(id: "t-p1", receivedAt: 500, pinned: true),
            Seed(id: "t-p2", receivedAt: 500, pinned: true),
            Seed(id: "t-p3", receivedAt: 900, pinned: true),
            Seed(id: "t-u1", receivedAt: 1000, pinned: false),
            Seed(id: "t-u2", receivedAt: 800, pinned: false),
            Seed(id: "t-u3", receivedAt: 800, pinned: false),
            Seed(id: "t-u4", receivedAt: 800, pinned: false),
            Seed(id: "t-u5", receivedAt: 700, pinned: false),
            Seed(id: "t-u6", receivedAt: 600, pinned: false),
            Seed(id: "t-u7", receivedAt: 400, pinned: false),
            Seed(id: "t-u8", receivedAt: 300, pinned: false),
            Seed(id: "t-u9", receivedAt: 200, pinned: false),
        ]

        try storage.writer.write { db in
            try seedStandardMailboxes(in: db)
            for seed in seeds {
                try EmailRecord(
                    accountId: "acc-1",
                    id: "e-\(seed.id)",
                    threadId: seed.id,
                    receivedAt: seed.receivedAt,
                    subject: "Thread \(seed.id)",
                    keywordsJson: seed.pinned ? #"{"$flagged":true}"# : "{}",
                    mailboxIdsJson: #"{"mb-inbox":true}"#
                ).upsert(in: db)
            }
            try projector.recomputeAll(accountId: "acc-1", in: db)
        }

        // Paginate in chunks of 4 (exact divisor of 12) and chunks of 5 (non-divisor).
        for pageSize in [4, 5] {
            var collected: [String] = []
            var cursor: ThreadPageCursor? = nil
            var pageCount = 0

            while true {
                let page = try projector.fetchThreadPage(
                    accountId: "acc-1",
                    mailboxId: "mb-inbox",
                    after: cursor,
                    limit: pageSize,
                    from: storage.reader
                )
                pageCount += 1
                collected.append(contentsOf: page.items.map(\.threadId))
                if page.hasMore {
                    let next = try #require(page.nextCursor)
                    cursor = next
                } else {
                    #expect(page.nextCursor == nil)
                    break
                }
            }

            let expectedOrder = [
                "t-p3", "t-p2", "t-p1",
                "t-u1", "t-u4", "t-u3", "t-u2",
                "t-u5", "t-u6", "t-u7", "t-u8", "t-u9",
            ]
            #expect(collected == expectedOrder)
            #expect(pageCount == (pageSize == 4 ? 3 : 3))
        }

        // Verify EXPLAIN QUERY PLAN uses the covering index with no temp B-tree sort.
        let planDetails = try storage.reader.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN
                    SELECT *
                    FROM thread_mailbox_summaries
                    WHERE accountId = 'acc-1'
                      AND mailboxId = 'mb-inbox'
                      AND (isPinned, latestReceivedAt, threadId) < (1, 500, 't-p2')
                    ORDER BY isPinned DESC, latestReceivedAt DESC, threadId DESC
                    LIMIT 50
                """
            )
            return rows.map { $0["detail"] as String }
        }
        let joinedPlan = planDetails.joined(separator: " | ")
        #expect(joinedPlan.contains("idx_thread_mailbox_summaries_page"), "Plan was: \(joinedPlan)")
        #expect(!joinedPlan.contains("USE TEMP B-TREE"), "Plan was: \(joinedPlan)")
    }

    // MARK: - FTS5 Update-After-Index, Integrity Check & Operators

    @Test("FTS5Indexer handles batch indexing, diacritics, update-after-index, deletion, and passes integrity-check")
    func fts5UpdateAfterIndexAndIntegrityCheck() async throws {
        let storage = try AppGroupDatabase.openInMemory()
        defer { try? storage.close() }

        let rowid1 = try await storage.writer.write { db -> Int64 in
            try seedStandardMailboxes(in: db)

            let r1 = try EmailRecord(
                accountId: "acc-1",
                id: "e-1",
                threadId: "t-1",
                receivedAt: 1000,
                subject: "Alpha Café Résumé",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice Martin", email: "alice@example.com")]),
                toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
                preview: "Legacy widget draft",
                hasAttachment: true,
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"mb-inbox":true,"mb-work":true}"#,
                bodyFetched: true,
                plainTextExtracted: "Discussion about legacy widget prototype"
            ).upsert(in: db)

            try EmailRecord(
                accountId: "acc-1",
                id: "e-2",
                threadId: "t-2",
                receivedAt: 2000,
                subject: "Quarterly Budget Invoice",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Carol Finance", email: "carol@company.org")]),
                toJson: StorageJSON.encode([EmailAddressValue(name: "David", email: "david@fastermail.test")]),
                preview: "Q4 numbers attached",
                hasAttachment: true,
                keywordsJson: #"{"$seen":true}"#,
                mailboxIdsJson: #"{"mb-inbox":true,"mb-finance":true}"#,
                bodyFetched: true,
                plainTextExtracted: "Attached is the Q4 quarterly budget invoice"
            ).upsert(in: db)

            try EmailRecord(
                accountId: "acc-1",
                id: "e-trash",
                threadId: "t-trash",
                receivedAt: 3000,
                subject: "Deleted Secret Budget",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Eve", email: "eve@example.com")]),
                preview: "Should not appear outside in:trash",
                keywordsJson: "{}",
                mailboxIdsJson: #"{"mb-trash":true}"#,
                bodyFetched: true,
                plainTextExtracted: "Secret budget in trash"
            ).upsert(in: db)

            return r1
        }

        // Batch index with batchSize = 2 to verify multi-batch progression.
        var unindexable: Set<Int64> = []
        let totalIndexed = try await indexer.indexAllPending(
            accountId: "acc-1", batchSize: 2, unindexable: &unindexable, in: storage.writer
        )
        #expect(totalIndexed == 3)

        // Diacritics removal check (`unicode61 remove_diacritics 2`).
        try await storage.reader.read { db in
            let hits = try indexer.search(accountId: "acc-1", query: "cafe resume", in: db)
            #expect(hits.map(\.email.id) == ["e-1"])
        }

        // Update-after-index: upsert e-1 with completely new subject & body while preserving rowid.
        let updatedRowID = try await storage.writer.write { db -> Int64 in
            let rowid = try EmailRecord(
                accountId: "acc-1",
                id: "e-1",
                threadId: "t-1",
                receivedAt: 1000,
                subject: "Quantum Roadmap",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice Martin", email: "alice@example.com")]),
                toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
                preview: "Photon lattice update",
                hasAttachment: true,
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"mb-inbox":true,"mb-work":true}"#,
                bodyFetched: true,
                plainTextExtracted: "Updated notes on photon lattice design"
            ).upsert(in: db)

            let indexed = try indexer.indexPending(accountId: "acc-1", in: db)
            #expect(indexed == 1)

            // MUST pass SQLite FTS5 integrity-check after delete+reinsert on contentless_delete=1!
            try indexer.verifyIntegrity(in: db)
            return rowid
        }
        #expect(updatedRowID == rowid1)

        try await storage.reader.read { db in
            // Old tokens must be gone; new tokens must match.
            let staleSubjectHits = try indexer.search(accountId: "acc-1", query: "Alpha", in: db)
            #expect(staleSubjectHits.isEmpty)

            let staleBodyHits = try indexer.search(accountId: "acc-1", query: "legacy", in: db)
            #expect(staleBodyHits.isEmpty)

            let freshHits = try indexer.search(accountId: "acc-1", query: "quantum photon", in: db)
            #expect(freshHits.map(\.email.id) == ["e-1"])

            // Operator filtering: from:, to:, subject:, has:attachment, is:unread, is:pinned, in:
            let opHits1 = try indexer.search(
                accountId: "acc-1",
                query: #"from:"Alice Martin" to:bob subject:quantum has:attachment is:unread is:pinned in:Work"#,
                in: db
            )
            #expect(opHits1.map(\.email.id) == ["e-1"])

            let opHits2 = try indexer.search(
                accountId: "acc-1",
                query: "from:carol@company.org subject:budget is:read has:attachment in:Finance",
                in: db
            )
            #expect(opHits2.map(\.email.id) == ["e-2"])

            // Trash excluded by default for "budget", included when `in:trash` is explicitly specified.
            let defaultBudget = try indexer.search(accountId: "acc-1", query: "budget", in: db)
            #expect(defaultBudget.map(\.email.id) == ["e-2"])

            let trashBudget = try indexer.search(accountId: "acc-1", query: "budget in:trash", in: db)
            #expect(trashBudget.map(\.email.id) == ["e-trash"])

            // SQL-only filter query (no FTS terms).
            let sqlOnlyHits = try indexer.search(accountId: "acc-1", query: "is:pinned has:attachment", in: db)
            #expect(sqlOnlyHits.map(\.email.id) == ["e-1"])

            // Punctuation / empty inputs must never crash or throw FTS5 syntax errors.
            #expect(try indexer.search(accountId: "acc-1", query: "", in: db).isEmpty)
            #expect(try indexer.search(accountId: "acc-1", query: "??? --- \"\"", in: db).isEmpty)

            // Verify bm25 relevance sorting works cleanly on contentless FTS5.
            let relevanceHits = try indexer.search(
                accountId: "acc-1",
                query: "budget",
                sort: .relevance,
                in: db
            )
            #expect(relevanceHits.map(\.email.id) == ["e-2"])
        }

        // Delete indexed email and re-verify FTS5 integrity-check.
        try await storage.writer.write { db in
            let affectedThreads = try EmailRecord.deleteEmails(accountId: "acc-1", ids: ["e-1"], in: db)
            #expect(affectedThreads == ["t-1"])
            try indexer.verifyIntegrity(in: db)

            let remaining = try indexer.search(accountId: "acc-1", query: "quantum", in: db)
            #expect(remaining.isEmpty)

            // Also verify direct bulk SQL DELETE (both indexed e-2 and an unindexed row) triggers
            // `emails_fts_ad` cleanly and passes `integrity-check`.
            try EmailRecord(
                accountId: "acc-1",
                id: "e-unindexed",
                threadId: "t-u",
                receivedAt: 4000,
                subject: "Unindexed email",
                mailboxIdsJson: #"{"mb-inbox":true}"#,
                bodyFetched: true,
                htmlBody: "<style>.secretcss { color: red; }</style><script>var secretjs = 1;</script><p>Coffee &amp; Tea</p>"
            ).upsert(in: db)

            try db.execute(sql: "DELETE FROM emails WHERE accountId = 'acc-1' AND id IN ('e-2', 'e-unindexed')")
            try indexer.verifyIntegrity(in: db)
            #expect(try indexer.search(accountId: "acc-1", query: "budget", in: db).isEmpty)

            // Verify HTML fallback strips <style>/<script> and decodes HTML entities.
            try EmailRecord(
                accountId: "acc-1",
                id: "e-html",
                threadId: "t-html",
                receivedAt: 5000,
                subject: "HTML Only",
                mailboxIdsJson: #"{"mb-inbox":true}"#,
                bodyFetched: true,
                htmlBody: "<head><title>HiddenHead</title></head><style>.cssToken { display:none; }</style><script>const jsToken = 1;</script><body><p>Espresso &amp; Croissant</p></body>"
            ).upsert(in: db)
            try indexer.indexPending(accountId: "acc-1", in: db)
            try indexer.verifyIntegrity(in: db)

            #expect(try indexer.search(accountId: "acc-1", query: "Espresso Croissant", in: db).map(\.email.id) == ["e-html"])
            #expect(try indexer.search(accountId: "acc-1", query: "cssToken", in: db).isEmpty)
            #expect(try indexer.search(accountId: "acc-1", query: "jsToken", in: db).isEmpty)
        }
    }

    @Test("A search reads no bodies, returns what the stored emails show, and leaves them whole")
    func searchReadsOnlyWhatResultsShow() throws {
        let storage = try AppGroupDatabase.openInMemory()
        defer { try? storage.close() }

        let body = "\n\n  zebra " + String(repeating: "filler ", count: 50_000)
        try storage.writer.write { db in
            try seedStandardMailboxes(in: db)
            for (id, preview) in [("e-previewed", "zebra preview"), ("e-bare", "")] {
                try EmailRecord(
                    accountId: "acc-1",
                    id: id,
                    threadId: id,
                    receivedAt: id == "e-bare" ? 1000 : 2000,
                    subject: "Zebra",
                    fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice", email: "alice@example.com")]),
                    preview: preview,
                    hasAttachment: true,
                    keywordsJson: #"{"$flagged":true}"#,
                    mailboxIdsJson: #"{"mb-inbox":true}"#,
                    bodyFetched: true,
                    plainTextExtracted: body,
                    textBody: body,
                    htmlBody: "<p>\(body)</p>",
                    attachmentsJson: #"[{"blobId":"b-1","type":"application/pdf","size":1}]"#
                ).upsert(in: db)
            }
            try indexer.indexPending(accountId: "acc-1", in: db)
        }

        try storage.reader.read { db in
            // Refuses any statement that reads a body, or what is stored with it.
            sqlite3_set_authorizer(db.sqliteConnection, { _, action, table, column, _, _ in
                guard action == SQLITE_READ, let table, let column, String(cString: table) == "emails",
                      ["textBody", "htmlBody", "attachmentsJson", "inlinePartsJson"].contains(String(cString: column))
                else { return SQLITE_OK }
                return SQLITE_DENY
            }, nil)
            defer { sqlite3_set_authorizer(db.sqliteConnection, nil, nil) }

            for query in ["zebra", "has:attachment", "from:alice is:pinned in:inbox"] {
                let hits = try indexer.search(accountId: "acc-1", query: query, in: db)
                #expect(hits.map(\.email.id) == ["e-previewed", "e-bare"])
                #expect(hits.first?.email.textStart == nil)
                #expect(hits.last?.email.textStart == String(body.drop(while: \.isWhitespace).prefix(1000)))
            }
        }

        try storage.reader.read { db in
            for hit in try indexer.search(accountId: "acc-1", query: "zebra", in: db) {
                let stored = try #require(try EmailRecord.fetchOne(accountId: "acc-1", id: hit.email.id, in: db))
                #expect(hit.email == SearchResultEmail(stored))
                #expect(stored.htmlBody == "<p>\(body)</p>")
                #expect(stored.textBody == body)
            }
        }
    }

    @Test("Recomputing writes only the summaries that differ, in place")
    func recomputeWritesDifferences() throws {
        let database = try AppGroupDatabase.openInMemory()
        let projector = ThreadSummaryProjector()
        func store(_ id: String, keywords: String, mailboxes: String, in db: Database) throws {
            try EmailRecord(
                accountId: "acc-1", id: id, threadId: "t-1", receivedAt: id == "e-1" ? 1 : 2, subject: "Hello",
                keywordsJson: keywords, mailboxIdsJson: mailboxes
            ).upsert(in: db, syncMailboxIndex: true)
        }
        func recompute(in db: Database) throws -> Int {
            let before = db.totalChangesCount
            try projector.recompute(accountId: "acc-1", threadIds: ["t-1"], in: db)
            return db.totalChangesCount - before
        }
        func rowids(in db: Database) throws -> [String: Int64] {
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(
                db, sql: "SELECT rowid AS number, mailboxId FROM thread_mailbox_summaries"
            ).map { ($0["mailboxId"], $0["number"]) })
        }
        try database.writer.write { db in
            try store("e-1", keywords: "{}", mailboxes: #"{"inbox":true,"work":true}"#, in: db)
            try store("e-2", keywords: #"{"$seen":true}"#, mailboxes: #"{"inbox":true}"#, in: db)
            #expect(try recompute(in: db) == 3) // inbox, work and unread
            let first = try rowids(in: db)
            #expect(try recompute(in: db) == 0)
            // The same in another order.
            try store("e-1", keywords: "{}", mailboxes: #"{"work":true,"inbox":true}"#, in: db)
            #expect(try recompute(in: db) == 0)

            // Unread once more: only the counts of Inbox and Unread are different.
            try store("e-2", keywords: "{}", mailboxes: #"{"inbox":true}"#, in: db)
            #expect(try recompute(in: db) == 2)
            #expect(try rowids(in: db) == first)

            // All read: Unread goes, the others change.
            try db.execute(sql: #"UPDATE emails SET keywordsJson = '{"$seen":true}'"#)
            #expect(try recompute(in: db) == 3)
            #expect(try rowids(in: db) == first.filter { $0.key != "smart:unread" })

            try db.execute(sql: "DELETE FROM emails")
            #expect(try recompute(in: db) == 2)
            #expect(try rowids(in: db).isEmpty)
        }
    }
}
