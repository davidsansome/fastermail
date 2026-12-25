import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Deleting a label keeps all its mail")
struct DeleteLabelTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let db: AppGroupDatabase
        let engine: SyncEngine
        let clock: TestClock

        /// As the sidebar does it, for a label with nothing stored here.
        func deleteLabel() async throws {
            _ = try await engine.outbox.deleteMailbox(mailboxId: "mb-work")
        }

        func server() async -> [String: Set<String>] {
            await backend.emails.mapValues { Set(($0.mailboxIds ?? [:]).filter(\.value).keys) }
        }

        func row() async throws -> PendingMutationRecord? {
            try await db.reader.read { db in
                try PendingMutationRecord.fetchOne(
                    db, sql: "SELECT * FROM pending_mutations WHERE mutationType = 'mailboxDestroy'"
                )
            }
        }

        func hasLabel() async throws -> Bool {
            try await db.reader.read { db in
                try Int.fetchOne(db, sql: "SELECT 1 FROM mailboxes WHERE id = 'mb-work'") != nil
            }
        }
    }

    /// The mail only reaches the server once the first sync is done, so none of it is stored here.
    private func makeFixture(_ emails: [String: [String]], maxObjectsInGet: Int = 50) async throws -> Fixture {
        let clock = TestClock()
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxObjectsInGet(maxObjectsInGet)
        let db = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(now: { clock.now() })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        for (id, mailboxIds) in emails {
            await backend.putEmail(Self.email(id, in: mailboxIds))
        }
        return Fixture(backend: backend, db: db, engine: engine, clock: clock)
    }

    private static func email(_ id: String, in mailboxIds: [String]) -> Email {
        Email(
            id: id, threadId: "th-\(id)", mailboxIds: Dictionary(uniqueKeysWithValues: mailboxIds.map { ($0, true) }),
            keywords: [:], receivedAt: Date(timeIntervalSince1970: 1_000_000), subject: id
        )
    }

    @Test("Older mail with no other label goes to Archive, over several pages")
    func olderMailIsKept() async throws {
        var emails = Dictionary(uniqueKeysWithValues: (0..<7).map { ("only-\($0)", ["mb-work"]) })
        emails["both"] = ["mb-work", "mb-inbox"]
        emails["other"] = ["mb-inbox"]
        let f = try await makeFixture(emails, maxObjectsInGet: 3)
        defer { Task { await f.backend.teardown() } }

        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()

        var expected = Dictionary(uniqueKeysWithValues: (0..<7).map { ("only-\($0)", Set(["mb-archive"])) })
        expected["both"] = ["mb-inbox"]
        expected["other"] = ["mb-inbox"]
        #expect(await f.server() == expected)
        #expect(await f.backend.mailboxes["mb-work"] == nil)
        #expect(try await f.row()?.state == "acked")
    }

    @Test("A deletion queued by an older version keeps the mail too")
    func rowFromOlderVersion() async throws {
        let f = try await makeFixture(["a": ["mb-work"]])
        defer { Task { await f.backend.teardown() } }
        try await f.deleteLabel()
        try await f.db.writer.write { db in
            try db.execute(sql: """
                UPDATE pending_mutations SET payloadJson = '{"mailboxId":"mb-work","onDestroyRemoveEmails":true}'
            """)
        }
        _ = try await f.engine.flushOutbox()
        #expect(await f.server() == ["a": ["mb-archive"]])
        #expect(await f.backend.mailboxes["mb-work"] == nil)
    }

    @Test("Mail that gets the label just before it is destroyed is kept")
    func mailArrivingMeanwhile() async throws {
        let f = try await makeFixture(["a": ["mb-work"]])
        defer { Task { await f.backend.teardown() } }
        let arrived = Mutex(false)
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Mailbox/set", arrived.withLock({ done in defer { done = true }; return !done }) {
                await backend.putEmail(Self.email("late", in: ["mb-work"]))
            }
            return nil
        }
        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()
        #expect(await f.server() == ["a": ["mb-archive"], "late": ["mb-archive"]])
        #expect(await f.backend.mailboxes["mb-work"] == nil)
    }

    @Test("Mail that loses its other label meanwhile still goes to Archive")
    func otherLabelRemovedMeanwhile() async throws {
        let f = try await makeFixture(["a": ["mb-work", "mb-inbox"]])
        defer { Task { await f.backend.teardown() } }
        let changed = Mutex(false)
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/set", changed.withLock({ done in defer { done = true }; return !done }) {
                await backend.refile("a", to: ["mb-work"])
            }
            return nil
        }
        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()
        #expect(await f.server() == ["a": ["mb-archive"]])
    }

    @Test("A label given a sub-label elsewhere keeps its mail and comes back")
    func labelWithChild() async throws {
        let f = try await makeFixture(["a": ["mb-work"]])
        defer { Task { await f.backend.teardown() } }
        await f.backend.putMailbox(Mailbox(id: "mb-child", name: "Child", parentId: "mb-work"))
        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()
        #expect(await f.server() == ["a": ["mb-work"]])
        #expect(await f.backend.mailboxes["mb-work"] != nil)
        #expect(try await f.row()?.state == "failed")
        #expect(try await f.hasLabel())
    }

    @Test("Without an Archive, the label and its mail stay")
    func noArchive() async throws {
        let f = try await makeFixture(["a": ["mb-work"]])
        defer { Task { await f.backend.teardown() } }
        await f.backend.moveRoleElsewhere(.archive, to: nil)
        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()
        #expect(await f.server() == ["a": ["mb-work"]])
        #expect(await f.backend.mailboxes["mb-work"] != nil)
        #expect(try await f.hasLabel())
    }

    @Test("A label already deleted elsewhere is done")
    func alreadyGone() async throws {
        let f = try await makeFixture([:])
        defer { Task { await f.backend.teardown() } }
        await f.backend.removeMailbox("mb-work")
        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()
        #expect(try await f.row()?.state == "acked")
    }

    @Test("If mail keeps changing, it is put off and finished later")
    func keepsChanging() async throws {
        let f = try await makeFixture(["a": ["mb-work"], "b": ["mb-inbox"]])
        defer { Task { await f.backend.teardown() } }
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/set" { await backend.refile("b", to: ["mb-inbox"]) }
            return nil
        }
        try await f.deleteLabel()
        _ = try await f.engine.flushOutbox()
        #expect(try await f.row()?.state == "queued")
        #expect(try await f.row()?.nextAttemptAt != nil)
        #expect(await f.backend.mailboxes["mb-work"] != nil)

        await f.backend.setCustomMethodHandler(nil)
        f.clock.advance()
        _ = try await f.engine.flushOutbox()
        #expect(await f.server() == ["a": ["mb-archive"], "b": ["mb-inbox"]])
        #expect(await f.backend.mailboxes["mb-work"] == nil)
    }

    @Test("If mail stays that can't be reached, the label comes back in the end")
    func neverEmpty() async throws {
        let f = try await makeFixture(["a": ["mb-work"]])
        defer { Task { await f.backend.teardown() } }
        // As for a mailbox whose mail this user may not read.
        await f.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/query" else { return nil }
            return InvocationResponse(name: call.name, arguments: [
                "accountId": .string("acc-test"), "ids": .array([]), "queryState": .string("q"),
                "canCalculateChanges": .bool(false), "position": .int(0),
            ], callId: call.callId)
        }
        try await f.deleteLabel()
        for _ in 0..<12 {
            _ = try await f.engine.flushOutbox()
            f.clock.advance()
        }
        #expect(try await f.row()?.state == "failed")
        #expect(try await f.hasLabel())
        #expect(await f.server() == ["a": ["mb-work"]])
    }

    @Test("Going to the background stops it between pages, to be finished later")
    func stoppedBetweenPages() async throws {
        let f = try await makeFixture(Dictionary(uniqueKeysWithValues: (0..<9).map { ("m\($0)", ["mb-work"]) }), maxObjectsInGet: 3)
        defer { Task { await f.backend.teardown() } }
        let outbox = f.engine.outbox
        let sets = Mutex(0)
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set", sets.withLock({ $0 += 1; return $0 }) == 1 { outbox.haltFlush() }
            return nil
        }
        try await f.deleteLabel()
        _ = try? await f.engine.flushOutbox()
        #expect(sets.withLock { $0 } == 1)
        #expect(await f.backend.mailboxes["mb-work"] != nil)

        outbox.resumeFlushing()
        f.clock.advance()
        await f.backend.setCustomMethodHandler(nil)
        _ = try await f.engine.flushOutbox()
        #expect(await f.server().values.allSatisfy { $0 == ["mb-archive"] })
        #expect(await f.backend.mailboxes["mb-work"] == nil)
    }
}
