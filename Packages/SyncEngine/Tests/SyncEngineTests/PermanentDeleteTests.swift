import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Permanent deletion only destroys what is still there")
struct PermanentDeleteTests {
    private final class Clock: Sendable {
        let value = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        func now() -> Date { value.withLock { $0 } }
        func advance(_ seconds: TimeInterval = 600) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let db: AppGroupDatabase
        let engine: SyncEngine
        let clock: Clock

        func goOffline() {
            MockURLProtocol.register(host: backend.host) { _ in throw URLError(.notConnectedToInternet) }
        }

        func goOnline() async {
            _ = await backend.makeClient()
        }

        func flush() async throws {
            for _ in 0..<2 {
                clock.advance()
                _ = try await engine.flushOutbox()
            }
        }

        /// The mailboxes of each stored email, as the lists see them.
        func stored() async throws -> [String: Set<String>] {
            try await db.reader.read { db in
                var result: [String: Set<String>] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT emailId, mailboxId FROM email_mailboxes") {
                    result[row["emailId"], default: []].insert(row["mailboxId"])
                }
                return result
            }
        }

        func threads(in mailboxId: String) async throws -> Set<String> {
            try await db.reader.read { db in
                try String.fetchSet(
                    db, sql: "SELECT threadId FROM thread_mailbox_summaries WHERE mailboxId = ?", arguments: [mailboxId]
                )
            }
        }

        func server() async -> [String: Set<String>] {
            await backend.emails.mapValues { Set(($0.mailboxIds ?? [:]).keys) }
        }

        func rowStates() async throws -> [String] {
            try await db.reader.read { db in
                try String.fetchAll(db, sql: "SELECT state FROM pending_mutations WHERE mutationType = 'emailDestroy'")
            }
        }
    }

    private func makeFixture(
        _ emails: [String: [String]],
        maxObjectsInGet: Int = 50,
        pageSize: Int = 200
    ) async throws -> Fixture {
        let clock = Clock()
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxObjectsInGet(maxObjectsInGet)
        for (id, mailboxIds) in emails {
            await backend.putEmail(Email(
                id: id,
                threadId: "th-\(id)",
                mailboxIds: Dictionary(uniqueKeysWithValues: mailboxIds.map { ($0, true) }),
                keywords: [:],
                receivedAt: clock.now().addingTimeInterval(-3600),
                subject: id
            ))
        }
        let db = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(bootstrapQueryPageSize: pageSize, now: { clock.now() })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return Fixture(backend: backend, db: db, engine: engine, clock: clock)
    }

    private let trash = ["a": ["mb-trash"], "b": ["mb-trash"], "c": ["mb-trash"]]

    private func expectRescuedOnly(_ f: Fixture) async throws {
        #expect(await f.server() == ["a": ["mb-inbox"]])
        #expect(try await f.stored() == ["a": ["mb-inbox"]])
        #expect(try await f.threads(in: "mb-inbox") == ["th-a"])
        #expect(try await f.threads(in: "mb-trash") == [])
        #expect(try await f.rowStates().allSatisfy { $0 == "acked" })
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("Mail rescued on another device before the tap is spared and comes back")
    func rescuedBeforeTap() async throws {
        let f = try await makeFixture(trash)
        defer { Task { await f.backend.teardown() } }
        await f.backend.refile("a", to: ["mb-inbox"])

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        #expect(try await f.stored().isEmpty, "The list empties at once")
        try await f.flush()

        try await expectRescuedOnly(f)
    }

    @Test("Mail rescued while the deletion waits offline is spared")
    func rescuedWhileQueued() async throws {
        let f = try await makeFixture(trash)
        defer { Task { await f.backend.teardown() } }

        f.goOffline()
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        try await f.flush()
        await f.backend.refile("a", to: ["mb-inbox"])
        await f.goOnline()
        try await f.flush()

        try await expectRescuedOnly(f)
    }

    @Test("Mail rescued between the check and the destroy is spared")
    func rescuedBetweenCheckAndDestroy() async throws {
        let f = try await makeFixture(trash)
        defer { Task { await f.backend.teardown() } }
        let rescued = Mutex(false)
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/set", rescued.withLock({ done in defer { done = true }; return !done }) {
                await backend.refile("a", to: ["mb-inbox"])
            }
            return nil
        }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        try await f.flush()

        try await expectRescuedOnly(f)
    }

    @Test("While mail keeps changing, nothing is destroyed unchecked and the deletion is tried later")
    func mismatchNeverGivesUp() async throws {
        let f = try await makeFixture(["a": ["mb-trash"]])
        defer { Task { await f.backend.teardown() } }
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/set" {
                await backend.refile("a", to: ["mb-trash"])
            }
            return nil
        }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        for _ in 0..<15 {
            try await f.flush()
        }
        #expect(await f.server() == ["a": ["mb-trash"]])
        #expect(try await f.rowStates() == ["queued"])

        await f.backend.setCustomMethodHandler(nil)
        try await f.flush()
        #expect(await f.server().isEmpty)
        #expect(try await f.rowStates() == ["acked"])
    }

    @Test("Mail also filed elsewhere is only removed from Trash")
    func labelledMailSurvives() async throws {
        let f = try await makeFixture(["a": ["mb-trash", "mb-work"], "b": ["mb-trash"]])
        defer { Task { await f.backend.teardown() } }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        #expect(try await f.stored() == ["a": ["mb-work"]], "It never leaves the other mailbox")
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-work"]])
        #expect(try await f.stored() == ["a": ["mb-work"]])
        #expect(try await f.threads(in: "mb-work") == ["th-a"])
        #expect(try await f.threads(in: "mb-trash") == [])
    }

    @Test("Moves not yet sent win: moved in is destroyed, moved out is not")
    func pendingMoves() async throws {
        let f = try await makeFixture(["a": ["mb-trash"], "in": ["mb-inbox"]])
        defer { Task { await f.backend.teardown() } }

        f.goOffline()
        _ = try await f.engine.outbox.moveToTrash(emailIds: ["in"])
        _ = try await f.engine.outbox.moveToMailbox(emailIds: ["a"], toMailboxId: "mb-inbox")
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        #expect(try await f.stored() == ["a": ["mb-inbox"]])
        await f.goOnline()
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-inbox"]])
        #expect(try await f.stored() == ["a": ["mb-inbox"]])
    }

    @Test("Mail moved out and not yet sent is left off the list the server gives")
    func pendingMoveOutExcluded() async throws {
        let f = try await makeFixture(["a": ["mb-trash"], "b": ["mb-trash"]])
        defer { Task { await f.backend.teardown() } }

        _ = try await f.engine.outbox.moveToMailbox(emailIds: ["a"], toMailboxId: "mb-inbox")
        let rows = try await f.engine.outbox.emptyMailbox(role: "trash")

        let ids = rows.flatMap { StorageJSON.decode(EmailDestroyPayload.self, from: $0.payloadJson)?.emailIds ?? [] }
        #expect(ids == ["b"])
    }

    @Test("Mail that reaches Trash after the tap stays")
    func laterArrivalStays() async throws {
        let f = try await makeFixture(["a": ["mb-trash"]])
        defer { Task { await f.backend.teardown() } }

        f.goOffline()
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        await f.goOnline()
        await f.backend.putEmail(Email(id: "late", threadId: "th-late", mailboxIds: ["mb-trash": true], receivedAt: f.clock.now()))
        try await f.flush()

        #expect(await f.server() == ["late": ["mb-trash"]])
    }

    @Test("A row queued by an older version is checked too")
    func oldRows() async throws {
        let f = try await makeFixture([
            "a": ["mb-inbox"], "b": ["mb-trash"], "c": ["mb-archive"], "d": ["mb-junk"],
        ])
        defer { Task { await f.backend.teardown() } }
        try await f.db.writer.write { db in
            // Older versions deleted locally when they queued.
            _ = try EmailRecord.deleteEmails(accountId: "acc-test", ids: ["a", "b", "c", "d"], in: db)
            // "Empty Trash" rows name the mailbox; others name an email or nothing.
            for (targetId, ids) in [("mb-trash", ["a", "b", "d"]), (nil, ["c"])] {
                try PendingMutationRecord(
                    accountId: "acc-test",
                    mutationType: MutationType.emailDestroy.rawValue,
                    targetId: targetId,
                    payloadJson: #"{"emailIds":\#(StorageJSON.encode(ids))}"#
                ).insert(db)
            }
        }

        try await f.flush()

        #expect(await f.server() == ["a": ["mb-inbox"], "c": ["mb-archive"], "d": ["mb-junk"]])
        #expect(try await f.stored() == ["a": ["mb-inbox"], "c": ["mb-archive"], "d": ["mb-junk"]])
    }

    @Test("An older row naming an email is not mistaken for emptying the mailbox with the same ID")
    func oldRowIdCollision() async throws {
        let f = try await makeFixture(["mb-work": ["mb-trash"]])
        defer { Task { await f.backend.teardown() } }
        try await f.db.writer.write { db in
            try PendingMutationRecord(
                accountId: "acc-test",
                mutationType: MutationType.emailDestroy.rawValue,
                targetId: "mb-work",
                payloadJson: #"{"emailIds":["mb-work"]}"#
            ).insert(db)
        }

        try await f.flush()

        #expect(await f.server().isEmpty)
    }

    @Test("Mail synced as moved away before the deletion is queued is not destroyed", arguments: [
        ("mb-trash", DeletionSource.mailbox("mb-trash")),
        ("mb-trash", DeletionSource.trashAndSpam),
        ("mb-drafts", DeletionSource.drafts),
    ])
    func movedBeforeEnqueue(from: String, source: DeletionSource) async throws {
        let f = try await makeFixture(["a": [from]])
        defer { Task { await f.backend.teardown() } }
        // The sync wins the race against the confirmed deletion.
        try await f.db.writer.write { db in
            var email = try #require(try EmailFlags.fetch(accountId: "acc-test", ids: ["a"], in: db).first)
            _ = try email.update(keywords: [:], mailboxIds: ["mb-inbox"], accountId: "acc-test", in: db)
        }
        await f.backend.refile("a", to: ["mb-inbox"])

        _ = try await f.engine.outbox.deletePermanently(emailIds: ["a"], from: source)
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-inbox"]])
        #expect(try await f.stored() == ["a": ["mb-inbox"]])
    }

    @Test("A deletion that keeps being overtaken backs off alone and holds up nothing")
    func overtakenBacksOff() async throws {
        let f = try await makeFixture(["a": ["mb-trash"], "other": ["mb-inbox"]])
        defer { Task { await f.backend.teardown() } }
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/set", call.arguments["destroy"] != nil {
                await backend.refile("a", to: ["mb-trash"])
            }
            return nil
        }
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        _ = try await f.engine.outbox.markRead(emailIds: ["other"], isRead: true)

        var delays: [Double] = []
        for _ in 0..<3 {
            f.clock.advance()
            _ = try await f.engine.flushOutbox()
            let row = try #require(try await f.db.reader.read { db in
                try PendingMutationRecord.fetchOne(db, sql: "SELECT * FROM pending_mutations WHERE mutationType = 'emailDestroy'")
            })
            #expect(row.retryCount == 0)
            delays.append((row.nextAttemptAt ?? 0) - f.clock.now().timeIntervalSince1970)
        }

        #expect(delays == [2, 4, 8])
        #expect(await f.backend.emails["other"]?.keywords?["$seen"] == true, "Sent in the same flush")
    }

    @Test("A sync overtaking the restore does not repeat the destroy")
    func restoreRaceKeepsTheCommit() async throws {
        let f = try await makeFixture(trash)
        defer { Task { await f.backend.teardown() } }
        await f.backend.refile("a", to: ["mb-inbox"])
        let db = f.db
        let raced = Mutex(false)
        await f.backend.setCustomMethodHandler { call, _ in
            let properties = call.arguments["properties"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if call.name == "Email/get", properties.contains("subject"),
               raced.withLock({ done in defer { done = true }; return !done }) {
                try await db.writer.write { db in
                    try db.execute(sql: "UPDATE sync_states SET stateToken = 'elsewhere' WHERE dataType = 'Email'")
                }
            }
            return nil
        }
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        await f.backend.clearRecordedRequests()
        try await f.flush()

        let calls = await f.backend.recordedRequests.flatMap(\.methodCalls)
        #expect(calls.filter { $0.name == "Email/set" }.count == 1)
        #expect(calls.filter { $0.name == "Email/get" }.count == 3, "One check, and the restore asked twice")
        try await expectRescuedOnly(f)
    }

    @Test("A removal from Trash that is rate limited is tried again")
    func refusedRemovalIsRetried() async throws {
        let f = try await makeFixture(["a": ["mb-trash", "mb-work"]])
        defer { Task { await f.backend.teardown() } }
        let limited = Mutex(false)
        await f.backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/set", limited.withLock({ done in defer { done = true }; return !done })
            else { return nil }
            return InvocationResponse(
                name: "Email/set",
                arguments: [
                    "accountId": .string("acc-test"),
                    "newState": .string(await backend.emailState),
                    "notUpdated": .object(["a": .object(["type": .string("rateLimit")])]),
                ],
                callId: call.callId
            )
        }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-work"]])
        #expect(try await f.stored() == ["a": ["mb-work"]])
    }

    @Test("Kept mail that is already stored is not fetched again, and old mail is not stored")
    func sparedMailCostsLittle() async throws {
        let f = try await makeFixture(["a": ["mb-trash", "mb-work"]])
        defer { Task { await f.backend.teardown() } }
        // Too old to have been stored, so only the server's list names it.
        await f.backend.putEmail(Email(
            id: "old", threadId: "th-old", mailboxIds: ["mb-trash": true, "mb-work": true],
            receivedAt: f.clock.now().addingTimeInterval(-400 * 86_400)
        ))
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        await f.backend.clearRecordedRequests()
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-work"], "old": ["mb-work"]])
        #expect(try await f.stored() == ["a": ["mb-work"]])
        let calls = await f.backend.recordedRequests.flatMap(\.methodCalls)
        #expect(!calls.contains { $0.arguments["properties"]?.arrayValue?.contains(.string("subject")) == true })
    }

    @Test("Listing a large mailbox slowly does not let the deletion start under it")
    func holdLastsAsLongAsTheListing() async throws {
        let many = Dictionary(uniqueKeysWithValues: (0..<120).map { ("e\($0)", ["mb-trash"]) })
        let f = try await makeFixture(many, pageSize: 50)
        defer { Task { await f.backend.teardown() } }
        let destroyedEarly = Mutex(0)
        let engine = f.engine
        let clock = f.clock
        let backend = f.backend
        await backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { $0.name == "Email/query" }) else { return }
            clock.advance(90)
            _ = try await engine.flushOutbox()
            let left = await backend.emails.count
            destroyedEarly.withLock { $0 = max($0, 120 - left) }
        }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        #expect(destroyedEarly.withLock { $0 } == 0)

        await backend.setResponseGate(nil)
        try await f.flush()
        #expect(await f.server().isEmpty)
    }

    @Test("A refusal reports failure for that email only; the rest is destroyed")
    func partialRefusal() async throws {
        let f = try await makeFixture(trash, maxObjectsInGet: 1)
        defer { Task { await f.backend.teardown() } }
        await f.backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/set",
                  call.arguments["destroy"]?.arrayValue?.compactMap(\.stringValue) == ["a"]
            else { return nil }
            return InvocationResponse(
                name: "Email/set",
                arguments: [
                    "accountId": .string("acc-test"),
                    "newState": .string(await backend.emailState),
                    "notDestroyed": .object(["a": .object(["type": .string("forbidden")])]),
                ],
                callId: call.callId
            )
        }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-trash"]])
        #expect(try await f.stored() == ["a": ["mb-trash"]])
        #expect(try await f.engine.unreportedFailures().count == 1)
    }

    @Test("A lost reply is not a failure, and the retry finishes the job")
    func lostReply() async throws {
        let f = try await makeFixture(trash, maxObjectsInGet: 2)
        defer { Task { await f.backend.teardown() } }
        let dropped = Mutex(false)
        await f.backend.setResponseGate { request in
            if request.methodCalls.contains(where: { $0.name == "Email/set" }),
               dropped.withLock({ done in defer { done = true }; return !done }) {
                throw URLError(.networkConnectionLost)
            }
        }

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        try await f.flush()

        #expect(await f.server().isEmpty)
        #expect(try await f.stored().isEmpty)
        #expect(try await f.rowStates() == ["acked"])
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("Chosen messages deleted forever are spared if rescued, and keep their other mailboxes")
    func chosenMessages() async throws {
        let f = try await makeFixture([
            "a": ["mb-trash"], "b": ["mb-trash"], "c": ["mb-trash", "mb-work"],
        ])
        defer { Task { await f.backend.teardown() } }

        f.goOffline()
        _ = try await f.engine.outbox.deletePermanently(emailIds: ["a", "b", "c"], from: .mailbox("mb-trash"))
        #expect(try await f.stored() == ["c": ["mb-work"]])
        await f.backend.refile("a", to: ["mb-inbox"])
        await f.goOnline()
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-inbox"], "c": ["mb-work"]])
        #expect(try await f.stored() == ["a": ["mb-inbox"], "c": ["mb-work"]])
    }

    @Test("A discarded draft that another device has sent is not destroyed")
    func sentDraftSurvives() async throws {
        let f = try await makeFixture(["a": ["mb-drafts"]])
        defer { Task { await f.backend.teardown() } }

        f.goOffline()
        _ = try await f.engine.outbox.deletePermanently(emailIds: ["a"], from: .drafts)
        await f.backend.refile("a", to: ["mb-sent"])
        await f.goOnline()
        try await f.flush()

        #expect(await f.server() == ["a": ["mb-sent"]])
        #expect(try await f.stored() == ["a": ["mb-sent"]])
    }
}
