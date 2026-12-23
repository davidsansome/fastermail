import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// A mock server that counts its mail as Fastmail does, and a client that stores only part of it.
struct CountingFixture: Sendable {
    static let start = Date(timeIntervalSince1970: 1_750_000_000)
    static let mailboxIds = ["mb-inbox", "mb-archive", "mb-work", "mb-trash", "mb-junk", "mb-sent"]

    let backend: MockJMAPBackend
    let database: AppGroupDatabase
    let engine: SyncEngine
    let clock: Clock

    final class Clock: Sendable {
        private let now = Mutex(CountingFixture.start)
        func read() -> Date { now.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }
    }

    static func email(
        _ id: String, thread: String, in mailboxes: [String], isRead: Bool = false, age: TimeInterval = 60
    ) -> Email {
        Email(
            id: id, threadId: thread, mailboxIds: Dictionary(uniqueKeysWithValues: mailboxes.map { ($0, true) }),
            keywords: isRead ? ["$seen": true] : [:], receivedAt: start.addingTimeInterval(-age), subject: id
        )
    }

    init(_ emails: [Email], maxObjectsInGet: Int = 50) async throws {
        backend = MockJMAPBackend()
        await backend.setMaxObjectsInGet(maxObjectsInGet)
        await backend.seedDefaultMailboxes()
        await backend.countsMail()
        for email in emails {
            await backend.putEmail(email)
        }
        database = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
        let clock = Clock()
        self.clock = clock
        engine = SyncEngine(
            accountId: "acc-test", client: await backend.makeClient(), database: database,
            configuration: SyncEngineConfiguration(now: { clock.read() })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
    }

    func sync() async throws {
        clock.advance(1)
        _ = try await engine.deltaSync.performDeltaSync()
    }

    func flush() async throws {
        clock.advance(1)
        _ = try await engine.flushOutbox()
        // A retry the engine started itself may still be running.
        await engine.outbox.waitForFlush()
    }

    /// `(unread, total)` shown, by mailbox.
    func shown() async throws -> [String: [Int]] {
        try await database.reader.read { db in
            let counts = try MailboxCounts.load(accountId: "acc-test", of: try MailboxRecord.fetchAll(db), in: db)
            return counts.filter { Self.mailboxIds.contains($0.key) }.mapValues { [$0.unreadCount, $0.totalCount] }
        }
    }

    func server() async -> [String: [Int]] {
        var result: [String: [Int]] = [:]
        for id in Self.mailboxIds {
            let figures = await backend.figures(of: id)
            result[id] = [figures.unread, figures.total]
        }
        return result
    }

    func stored() async throws -> [String] {
        try await database.reader.read { db in try String.fetchAll(db, sql: "SELECT id FROM emails ORDER BY id") }
    }
}

@Suite("Mailbox counts through conversations and random histories")
struct MailboxCountRandomTests {
    private typealias Fixture = CountingFixture

    @Test("Two emails of one conversation count it once, whichever actions the server has")
    func twoEmailsOfAThread() async throws {
        let fixture = try await Fixture([
            Fixture.email("a", thread: "t", in: ["mb-inbox"]), Fixture.email("b", thread: "t", in: ["mb-inbox"]),
        ])
        _ = try await fixture.engine.outbox.markRead(emailIds: ["a"], isRead: true)
        #expect(try await fixture.shown()["mb-inbox"] == [1, 1])
        _ = try await fixture.engine.outbox.markRead(emailIds: ["b"], isRead: true)
        #expect(try await fixture.shown()["mb-inbox"] == [0, 1])

        // Another client gets the second one there first.
        await fixture.backend.patchElsewhere("b", ["keywords/$seen": .bool(true)])
        try await fixture.sync()
        #expect(try await fixture.shown()["mb-inbox"] == [0, 1])
    }

    @Test("A reply arriving while mark read is queued keeps the conversation unread, and counts once")
    func replyWhileQueued() async throws {
        let fixture = try await Fixture([Fixture.email("a", thread: "t", in: ["mb-inbox"])])
        _ = try await fixture.engine.outbox.markRead(emailIds: ["a"], isRead: true)
        await fixture.backend.deliver(Fixture.email("r", thread: "t", in: ["mb-inbox"], age: 1))
        try await fixture.sync()
        #expect(try await fixture.shown()["mb-inbox"] == [1, 1])

        _ = try await fixture.engine.outbox.markRead(emailIds: ["r"], isRead: true)
        #expect(try await fixture.shown()["mb-inbox"] == [0, 1])
    }

    @Test("A pending change to mail the server has destroyed counts for nothing")
    func destroyedElsewhere() async throws {
        let fixture = try await Fixture([
            Fixture.email("a", thread: "t", in: ["mb-inbox"]), Fixture.email("b", thread: "u", in: ["mb-inbox"]),
        ])
        _ = try await fixture.engine.outbox.archive(emailIds: ["a"])
        await fixture.backend.destroyElsewhere("a")
        try await fixture.sync()
        #expect(try await fixture.shown()["mb-inbox"] == [1, 1])
        #expect(try await fixture.shown()["mb-archive"] == [0, 0])
    }

    @Test("A mailbox being emptied has only what arrives, whichever part is done first")
    func emptying() async throws {
        // More than one request's worth, much of it too old to be stored.
        let fixture = try await Fixture((0..<600).map {
            Fixture.email("e\($0)", thread: "t\($0)", in: ["mb-trash"], age: $0 < 300 ? 60 : 200 * 86_400)
        })
        _ = try await fixture.engine.outbox.emptyMailbox(mailboxId: "mb-trash")
        #expect(try await fixture.shown()["mb-trash"] == [0, 0])
        await fixture.backend.deliver(Fixture.email("new", thread: "new", in: ["mb-trash"], age: 1))
        try await fixture.sync()
        #expect(try await fixture.shown()["mb-trash"] == [1, 1])

        // The first chunk fails and waits; the others go through and are synced.
        let failed = Mutex(false)
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set", failed.withLock({ done in
                defer { done = true }
                return !done
            }) else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("serverUnavailable")], callId: call.callId)
        }
        try await fixture.flush()
        try await fixture.sync()
        #expect(try await fixture.shown()["mb-trash"] == [1, 1])

        for _ in 0..<4 {
            fixture.clock.advance(3600)
            try await fixture.flush()
            try await fixture.sync()
        }
        #expect(await fixture.server()["mb-trash"] == [1, 1])
        #expect(try await fixture.shown()["mb-trash"] == [1, 1])
    }

    @Test("Pinned mail is all here only if asking for the older part of it wasn't cut short", arguments: [1, 5])
    func pinnedHistory(cap: Int) async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for i in 0..<2 {
            await backend.putEmail(Email(
                id: "p\(i)", threadId: "t\(i)", mailboxIds: ["mb-archive": true], keywords: ["$flagged": true],
                receivedAt: CountingFixture.start.addingTimeInterval(-200 * 86_400), subject: "Old pin"
            ))
        }
        let database = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test", client: await backend.makeClient(), database: database,
            configuration: SyncEngineConfiguration(maxOlderEagerEmails: cap, now: { CountingFixture.start })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        let reach = try await database.reader.read { db in
            try MailboxHistory.reach(accountId: "acc-test", mailboxId: StorageConstants.SmartView.pinned, in: db)
        }
        #expect((reach == .everything) == (cap == 5))
    }

    // Raise the upper bound to try more histories (1500 take about 40 s); 40 take about a second.
    @Test("After any history, every figure is the server's once all has settled", arguments: 0..<40)
    func randomHistory(seed: Int) async throws {
        var random = SeededGenerator(seed: UInt64(seed))
        let boxes = Fixture.mailboxIds
        let fixture = try await Fixture((0..<30).map { i in
            // Some are too old to be stored, so conversations and mailboxes are only partly here.
            Fixture.email(
                "e\(i)", thread: "t\(Int.random(in: 0..<14, using: &random))",
                in: [boxes.randomElement(using: &random)!], isRead: Bool.random(using: &random),
                age: Int.random(in: 0..<3, using: &random) == 0 ? 200 * 86_400 : Double(60 + i)
            )
        })
        let backend = fixture.backend
        let outbox = fixture.engine.outbox
        var history: [String] = []
        var delivered = 0

        for _ in 0..<30 {
            let stored = try await fixture.stored()
            let ids = Array(stored.shuffled(using: &random).prefix(Int.random(in: 1...3, using: &random)))
            let box = boxes.randomElement(using: &random)!
            let onServer = await backend.emails.keys.sorted().randomElement(using: &random)
            let step = Int.random(in: 0..<16, using: &random)
            history.append("\(step) \(ids) \(box)")
            // Actions the app refuses (a mailbox that doesn't take them) are part of a history too.
            switch step {
            case 0: _ = try? await outbox.markRead(emailIds: ids, isRead: Bool.random(using: &random))
            case 1: _ = try? await outbox.archive(emailIds: ids)
            case 2: _ = try? await outbox.moveToTrash(emailIds: ids)
            case 3: _ = try? await outbox.moveToMailbox(emailIds: ids, toMailboxId: box, fromMailboxId: nil)
            case 4: _ = try? await outbox.deletePermanently(emailIds: ids, from: .trashAndSpam)
            case 5: _ = try? await outbox.emptyMailbox(mailboxId: "mb-trash")
            case 6, 7: try await fixture.flush()
            case 8, 9: _ = try? await fixture.sync()
            case 10:
                // Refused, or unanswered before or after the server takes it.
                switch Int.random(in: 0..<3, using: &random) {
                case 0: await backend.setCommitThenDropNext(true)
                case 1: await backend.setDropNextBeforeCommit(true)
                default:
                    await backend.setCustomMethodHandler { call, mock in
                        guard call.name == "Email/set" else { return nil }
                        await mock.setCustomMethodHandler(nil)
                        let named = Array(call.arguments["update"]?.objectValue?.keys ?? [:].keys)
                        let refusal = JSONValue.object(["type": .string("forbidden")])
                        return InvocationResponse(name: "Email/set", arguments: [
                            "accountId": .string("acc-test"),
                            "notUpdated": .object(Dictionary(uniqueKeysWithValues: named.map { ($0, refusal) })),
                        ], callId: call.callId)
                    }
                }
                _ = try? await fixture.flush()
            case 11:
                delivered += 1
                await backend.deliver(Fixture.email(
                    "n\(delivered)", thread: "t\(Int.random(in: 0..<18, using: &random))", in: [box], age: 1
                ))
            case 12:
                if let onServer {
                    await backend.patchElsewhere(onServer, ["keywords/$seen": Bool.random(using: &random) ? .bool(true) : .null])
                }
            case 13:
                if let onServer, let old = await backend.emails[onServer]?.mailboxIds {
                    var patches = Dictionary(uniqueKeysWithValues: old.keys.map { ("mailboxIds/\($0)", JSONValue.null) })
                    patches["mailboxIds/\(box)"] = .bool(true)
                    await backend.patchElsewhere(onServer, patches)
                }
            case 14:
                if let onServer { await backend.destroyElsewhere(onServer) }
            default:
                // Sent with a sync landing before the answer is heard.
                await backend.setResponseGate { request in
                    guard request.methodCalls.contains(where: { $0.name == "Email/set" }) else { return }
                    await backend.setResponseGate(nil)
                    try await fixture.sync()
                }
                _ = try? await fixture.flush()
                await backend.setResponseGate(nil)
            }
            for (mailboxId, figures) in try await fixture.shown() {
                #expect(figures.allSatisfy { $0 >= 0 }, "\(mailboxId) after \(history)")
            }
        }

        await backend.setCustomMethodHandler(nil)
        await backend.setCommitThenDropNext(false)
        await backend.setDropNextBeforeCommit(false)
        // A queue with failures in it can take several rounds to drain.
        var unsent: [String] = []
        for _ in 0..<40 {
            fixture.clock.advance(3600)
            try await fixture.flush()
            try await fixture.sync()
            unsent = try await fixture.database.reader.read { db in
                try String.fetchAll(db, sql: "SELECT mutationType || ' ' || state FROM pending_mutations WHERE state != 'failed'")
            }
            if unsent.isEmpty { break }
        }
        #expect(unsent == [], "\(history)")
        let server = await fixture.server()
        let shown = try await fixture.shown()
        #expect(shown == server, "\(history)")
    }
}

/// SplitMix64.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
