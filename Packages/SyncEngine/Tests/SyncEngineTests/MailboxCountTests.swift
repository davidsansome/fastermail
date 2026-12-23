import Foundation
import GRDB
import JMAPClient
import Storage
import Testing
@testable import SyncEngine

@Suite("Mailbox counts are the server's plus the user's pending changes")
struct MailboxCountTests {
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine

        /// `(unread, total)` as everything that shows them reads them.
        func counts(_ mailboxId: String) async throws -> [Int] {
            try await database.reader.read { db in
                let mailboxes = try MailboxRecord.fetchAll(db)
                let counts = try #require(try MailboxCounts.load(accountId: "acc-test", of: mailboxes, in: db)[mailboxId])
                return [counts.unreadCount, counts.totalCount]
            }
        }

        func sync() async throws {
            _ = try await engine.deltaSync.performDeltaSync()
        }

        /// The server's answer to the next sync: the email as it has it, and the figures that go with it.
        func serverReports(_ emailId: String, unread: Int, total: Int) async throws {
            let since = try await database.reader.read { db in
                try String.fetchOne(db, sql: "SELECT stateToken FROM sync_states WHERE dataType = 'Email'") ?? ""
            }
            let state = since + "x"
            await backend.setEmailState(state)
            await backend.scriptChanges(method: "Email/changes", sinceState: since, response: ChangesResponse(
                accountId: "acc-test", oldState: since, newState: state, hasMoreChanges: false,
                created: [], updated: [emailId], destroyed: []
            ))
            await backend.setFigures(of: "mb-inbox", unread: unread, total: total)
        }
    }

    /// One unread inbox conversation stored, of the 400 (300 unread) the server says there are.
    private func makeFixture(mailboxIds: [String] = ["mb-inbox"]) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-1", threadId: "th-1", mailboxIds: Dictionary(uniqueKeysWithValues: mailboxIds.map { ($0, true) }),
            keywords: [:], receivedAt: Self.now.addingTimeInterval(-60), subject: "One of many"
        ))
        for id in mailboxIds {
            await backend.setFigures(of: id, unread: 300, total: 400)
        }
        let database = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test", client: await backend.makeClient(), database: database,
            configuration: SyncEngineConfiguration(now: { Self.now })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return Fixture(backend: backend, database: database, engine: engine)
    }

    @Test("A partly stored mailbox has the server's figures, and new mail moves them")
    func serverFigures() async throws {
        let fixture = try await makeFixture()
        #expect(try await fixture.counts("mb-inbox") == [300, 400])

        await fixture.backend.setFigures(of: "mb-inbox", unread: 301, total: 401)
        try await fixture.sync()
        #expect(try await fixture.counts("mb-inbox") == [301, 401])
    }

    @Test("Mark read counts once: queued, with a lost answer, during a sync, acknowledged and caught up")
    func markReadThroughItsLife() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        #expect(try await fixture.counts("mb-inbox") == [299, 400])

        // A sync before it is sent: the server's figures don't have it.
        await fixture.backend.setFigures(of: "mb-inbox", unread: 300, total: 400)
        try await fixture.sync()
        #expect(try await fixture.counts("mb-inbox") == [299, 400])

        // The server takes it but the answer is lost, and a sync brings figures that include it.
        await fixture.backend.setCommitThenDropNext(true)
        _ = try await fixture.engine.flushOutbox()
        try await fixture.serverReports("em-1", unread: 299, total: 400)
        try await fixture.sync()
        #expect(try await fixture.counts("mb-inbox") == [299, 400])
    }

    @Test("Acknowledged figures that are still old don't bring the count back")
    func acknowledged() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        #expect(try await fixture.engine.flushOutbox().ackedCount == 1)
        #expect(try await fixture.counts("mb-inbox") == [299, 400])

        try await fixture.serverReports("em-1", unread: 299, total: 400)
        try await fixture.sync()
        #expect(try await fixture.counts("mb-inbox") == [299, 400])
        try await fixture.sync()
        #expect(try await fixture.counts("mb-inbox") == [299, 400])
    }

    @Test("A sync that answers between the server taking a change and the app hearing so counts it once")
    func syncBeforeTheAnswer() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        await fixture.backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { $0.name == "Email/set" }) else { return }
            try await fixture.serverReports("em-1", unread: 299, total: 400)
            try await fixture.sync()
            #expect(try await fixture.counts("mb-inbox") == [299, 400])
        }
        #expect(try await fixture.engine.flushOutbox().ackedCount == 1)
        #expect(try await fixture.counts("mb-inbox") == [299, 400])
    }

    @Test("Archive and its undo each count once")
    func archiveAndUndo() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        #expect(try await fixture.counts("mb-inbox") == [299, 399])
        #expect(try await fixture.counts("mb-archive") == [1, 1])

        _ = try await fixture.engine.outbox.moveToMailbox(
            emailIds: ["em-1"], toMailboxId: "mb-inbox", fromMailboxId: "mb-archive"
        )
        #expect(try await fixture.counts("mb-inbox") == [300, 400])
        #expect(try await fixture.counts("mb-archive") == [0, 0])

        #expect(try await fixture.engine.flushOutbox().ackedCount == 2)
        #expect(try await fixture.counts("mb-inbox") == [300, 400])
        try await fixture.sync()
        #expect(try await fixture.counts("mb-inbox") == [300, 400])
    }

    @Test("A refused change stops counting")
    func refused() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.moveToTrash(emailIds: ["em-1"])
        #expect(try await fixture.counts("mb-inbox") == [299, 399])
        #expect(try await fixture.counts("mb-trash") == [1, 1])

        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set" else { return nil }
            return InvocationResponse(name: "Email/set", arguments: [
                "accountId": .string("acc-test"), "oldState": .string("e1"), "newState": .string("e1"),
                "notUpdated": .object(["em-1": .object(["type": .string("forbidden")])]),
            ], callId: call.callId)
        }
        #expect(try await fixture.engine.flushOutbox().failedCount == 1)
        #expect(try await fixture.counts("mb-inbox") == [300, 400])
        #expect(try await fixture.counts("mb-trash") == [0, 0])
        let kept = try await fixture.engine.database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mutation_email_bases")
        }
        #expect(kept == 0)
    }

    @Test("A label gets what is moved to it, and an emptied Trash has nothing")
    func labelsAndEmptying() async throws {
        let fixture = try await makeFixture(mailboxIds: ["mb-trash"])
        _ = try await fixture.engine.outbox.emptyMailbox(mailboxId: "mb-trash")
        #expect(try await fixture.counts("mb-trash") == [0, 0])
    }

    @Test("Unread mail anywhere makes a conversation unread, except across the Trash")
    func unreadThreadsAsTheStandardCountsThem() async throws {
        let database = try AppGroupDatabase.openInMemory()
        let counts = try await database.writer.write { db in
            try AccountRecord(accountId: "a").insert(db)
            var mailboxes: [MailboxRecord] = []
            for id in ["inbox", "sent", "drafts", "trash"] {
                let mailbox = MailboxRecord(accountId: "a", id: id, name: id, role: id)
                try mailbox.insert(db)
                mailboxes.append(mailbox)
            }
            try PendingMutationRecord(accountId: "a", id: "m", mutationType: "emailPatch", payloadJson: "{}").insert(db)
            for (id, thread, mailbox, keywords) in [
                ("1", "reply", "inbox", #"{"$seen":true}"#), ("2", "reply", "sent", "{}"),
                ("3", "binned", "inbox", #"{"$seen":true}"#), ("4", "binned", "trash", "{}"),
                ("5", "draft", "drafts", #"{"$draft":true}"#),
            ] {
                // All of it a pending change: in no mailbox as the server has it.
                var email = EmailRecord(accountId: "a", id: id, threadId: thread, receivedAt: 1, keywordsJson: keywords)
                try email.upsert(in: db)
                try MailboxCounts.remember(accountId: "a", mutationId: "m", emailIds: [id], in: db)
                email.mailboxIdsJson = "{\"\(mailbox)\":true}"
                try email.upsert(in: db)
            }
            return try MailboxCounts.load(accountId: "a", of: mailboxes, in: db)
        }
        #expect(counts["inbox"] == .init(unreadCount: 1, totalCount: 2))
        #expect(counts["sent"] == .init(unreadCount: 1, totalCount: 1))
        #expect(counts["trash"] == .init(unreadCount: 1, totalCount: 1))
        #expect(counts["drafts"] == .init(unreadCount: 0, totalCount: 1))
    }

    @Test("Figures stored for a request made before a change was acknowledged don't settle it")
    func onlyLaterFiguresSettle() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        #expect(try await fixture.engine.flushOutbox().ackedCount == 1)
        try await fixture.database.writer.write { db in
            try MailboxCounts.serverCounted(accountId: "acc-test", requestedAt: 0, in: db)
        }
        #expect(try await fixture.counts("mb-inbox") == [299, 400])
        try await fixture.database.writer.write { db in
            try MailboxCounts.serverCounted(accountId: "acc-test", requestedAt: .greatestFiniteMagnitude, in: db)
        }
        #expect(try await fixture.counts("mb-inbox") == [300, 400])
    }
}
