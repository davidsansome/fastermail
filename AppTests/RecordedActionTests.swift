import Foundation
import GRDB
import JMAPClient
import Storage
import SyncEngine
import Testing
@testable import Fastermail

@Suite("Recorded actions")
@MainActor
struct RecordedActionTests {
    private let router = AppRouter()
    private let database: AppGroupDatabase
    private let engine: SyncEngine

    init() throws {
        database = try AppGroupDatabase.openInMemory()
        // Nothing listens here, so the background send fails and leaves the change queued.
        engine = SyncEngine(
            accountId: "acc",
            client: JMAPClient(sessionURL: URL(string: "http://127.0.0.1:1/session")!, bearerToken: "test-token"),
            database: database
        )
        try database.writer.write { db in
            for role in ["inbox", "archive"] {
                try MailboxRecord(accountId: "acc", id: role, name: role, role: role).insert(db)
            }
            try EmailRecord(
                accountId: "acc", id: "e", threadId: "t",
                receivedAt: 1, keywordsJson: #"{"$seen":true}"#, mailboxIdsJson: #"{"inbox":true}"#
            ).upsert(in: db, syncMailboxIndex: true)
        }
    }

    /// The banner the thread view shows, with an Undo, and whether success was reported.
    private func archive(threadId: String = "t") async -> (recorded: Bool, succeeded: Bool) {
        var succeeded = false
        let recorded = await router.perform("archive", engine: engine, write: {
            try await $0.archiveThread(threadId: threadId)
        }) {
            succeeded = true
            router.showUndoBanner(message: "Conversation archived", onUndo: {})
        }
        return (recorded, succeeded)
    }

    private func mailboxIds() throws -> Set<String>? {
        try database.reader.read { try EmailRecord.fetchOne(accountId: "acc", id: "e", in: $0)?.parsedMailboxIds }
    }

    private func mutationCount() throws -> Int {
        try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_mutations") ?? 0 }
    }

    @Test("A failed write shows an error, with no success or Undo, and changes nothing")
    func failedWrite() async throws {
        try await database.writer.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse BEFORE INSERT ON pending_mutations BEGIN SELECT RAISE(ABORT, 'busy'); END
                """)
        }

        let result = await archive()

        #expect(!result.recorded && !result.succeeded)
        #expect(router.activeUndoBanner?.message == "Couldn't archive. Please try again.")
        #expect(router.activeUndoBanner?.onUndo == nil)
        #expect(try mailboxIds() == ["inbox"])
    }

    @Test("A missing Archive mailbox is named")
    func noArchiveMailbox() async throws {
        try await database.writer.write { try $0.execute(sql: "DELETE FROM mailboxes WHERE id = 'archive'") }

        let result = await archive()

        #expect(!result.succeeded)
        #expect(router.activeUndoBanner?.message == "Couldn't archive: no Archive mailbox found.")
        #expect(try mailboxIds() == ["inbox"])
    }

    @Test("A recorded change shows success with Undo")
    func recordedWrite() async throws {
        let result = await archive()

        #expect(result.recorded && result.succeeded)
        #expect(router.activeUndoBanner?.message == "Conversation archived")
        #expect(router.activeUndoBanner?.onUndo != nil)
        #expect(try mailboxIds() == ["archive"])
        #expect(try mutationCount() == 1)
    }

    @Test("Nothing to do is said plainly and is not success")
    func nothingToDo() async throws {
        // No messages left in the thread, and a message that is already read.
        let gone = await archive(threadId: "gone")
        #expect(!gone.recorded && !gone.succeeded)
        #expect(router.activeUndoBanner?.message == "Nothing to change")
        #expect(router.activeUndoBanner?.onUndo == nil)

        var succeeded = false
        await router.perform("mark as read", engine: engine, write: {
            [try await $0.markThreadRead(threadId: "t", isRead: true)]
        }) { succeeded = true }
        #expect(!succeeded)
        #expect(try mutationCount() == 0)
    }

    @Test("A sheet gets the message itself, and keeps its refusal wording")
    func reportsToSheet() async {
        var messages: [String] = []
        await router.perform("move", engine: engine, report: { messages.append($0) }, write: { _ in
            throw ActionRefusal(message: "Not that one.")
        })

        #expect(messages == ["Not that one."])
        #expect(router.activeUndoBanner == nil)
    }
}
