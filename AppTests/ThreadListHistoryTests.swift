import Foundation
import GRDB
import Storage
import Testing
@testable import Fastermail

@Suite("Thread list and mailbox history")
struct ThreadListHistoryTests {
    /// A recent thread, an old pinned one and an old one, in a mailbox fetched back to 1000.
    private static func database() throws -> AppGroupDatabase {
        let db = try AppGroupDatabase.openInMemory()
        try db.writer.write { db in
            for (id, receivedAt, keywords) in [("recent", 2000.0, "{}"), ("pinned", 20.0, #"{"$flagged":true}"#), ("old", 10.0, "{}")] {
                try EmailRecord(
                    accountId: "acc", id: id, threadId: id,
                    receivedAt: receivedAt, keywordsJson: keywords, mailboxIdsJson: #"{"mb":true}"#
                ).upsert(in: db, syncMailboxIndex: true)
            }
            try ThreadSummaryProjector().recompute(accountId: "acc", threadIds: ["recent", "pinned", "old"], in: db)
            try MailboxHistory.extend(accountId: "acc", mailboxId: "mb", to: .since(1000), lastEmailId: nil, in: db)
        }
        return db
    }

    @Test("The list stops where history does, keeping pinned threads, until the end has been reached")
    @MainActor
    func listStopsAtHistory() async throws {
        let db = try Self.database()
        func page(stopping: Bool) async throws -> (ids: [String], hasOlderRemote: Bool) {
            let page = try await ThreadListDataLoader.fetchPage(
                accountId: "acc", mailboxId: "mb", after: nil, stoppingAtHistory: stopping, from: db.reader
            )
            return (page.rows.map(\.threadId), page.reach != .everything && stopping)
        }

        #expect(try await page(stopping: true) == (["pinned", "recent"], true))
        // Offline, say.
        #expect(try await page(stopping: false) == (["pinned", "recent", "old"], false))

        try await db.writer.write {
            try MailboxHistory.extend(accountId: "acc", mailboxId: "mb", to: .everything, lastEmailId: nil, in: $0)
        }
        #expect(try await page(stopping: true) == (["pinned", "recent", "old"], false))
    }

    @Test("Only real mailboxes other than Drafts and Scheduled stop at history")
    func listsThatKeepEveryRow() {
        func stops(role: String?, isReal: Bool = true) -> Bool {
            ResolvedDestinationInfo(
                title: "", mailboxId: "mb", mailboxRole: role, savedSearch: nil, isScheduled: false, isRealMailbox: isReal
            ).stopsAtFetchedHistory
        }

        #expect(stops(role: nil))
        #expect(stops(role: StorageConstants.MailboxRole.inbox))
        #expect(!stops(role: StorageConstants.MailboxRole.drafts))
        #expect(!stops(role: StorageConstants.MailboxRole.scheduled))
        #expect(!stops(role: nil, isReal: false))
    }
}
