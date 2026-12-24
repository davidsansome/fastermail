import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// Can hold up a read, or a write, that contains `sql`, in the middle of its transaction.
final class DatabaseGate: Sendable {
    private let sql: String
    private let isForWrites: Bool
    private let isHolding = Mutex(false)
    private let held = Mutex(0)
    private let released = DispatchSemaphore(value: 0)
    /// How many have been held up.
    var count: Int { held.withLock { $0 } }

    init(_ sql: String, isForWrites: Bool = false) {
        self.sql = sql
        self.isForWrites = isForWrites
    }

    /// Holds up the next one, until `release`.
    func hold() { isHolding.withLock { $0 = true } }
    func release() { released.signal() }

    func database() throws -> AppGroupDatabase {
        var configuration = Configuration()
        configuration.prepareDatabase { [self] db in
            guard db.configuration.readonly != isForWrites else { return }
            db.trace(options: .profile) { [self] event in
                guard isHolding.withLock({ $0 }), case .profile(let statement, _) = event,
                      statement.expandedSQL.contains(sql),
                      isHolding.withLock({ holding in defer { holding = false }; return holding })
                else { return }
                held.withLock { $0 += 1 }
                released.wait()
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return try AppGroupDatabase.openMainApp(
            at: folder.appendingPathComponent("mail.sqlite"), observesSuspensionNotifications: false,
            observesDarwinChanges: false, configuration: configuration
        )
    }
}

/// iOS kills an app suspended while it uses the database, so no stop may return before what was cancelled,
/// by it or earlier, is done with that.
@Suite("Stopping waits for the database")
struct StopWaitsForDatabaseTests {
    /// Storing a downloaded body.
    private static let bodyWrite = "SET bodyFetched = 1"

    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
        let gate: DatabaseGate
        /// Those for bodies.
        let requests = Counter()

        init(_ gate: DatabaseGate) async throws {
            self.gate = gate
            backend = MockJMAPBackend()
            database = try gate.database()
            await backend.seedDefaultMailboxes()
            for index in 0..<25 {
                await backend.putEmail(Email(
                    id: "em-\(index)", threadId: "th-\(index)", mailboxIds: ["mb-inbox": true], keywords: [:],
                    receivedAt: Date().addingTimeInterval(-60), subject: "\(index)"
                ))
            }
            engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: database)
            await engine.setPrefetchEnvironmentOverride(
                PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false)
            )
            _ = try await engine.bootstrap()
            await engine.waitForOlderMail()
            // Lets the backfill scheduled by it fire, and do nothing.
            try await Task.sleep(for: .milliseconds(400))
            try await database.writer.write { db in
                try db.execute(sql: "UPDATE emails SET bodyFetched = 0, bodyFetchedAt = NULL, textBody = NULL, htmlBody = NULL")
            }
            await engine.indexAllPendingSearchEntries()
            await engine.setPrefetchEnvironmentOverride(
                PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false)
            )
            await backend.setCustomMethodHandler { [requests] call, _ in
                if call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil { requests.add() }
                return nil
            }
        }

        func tearDown() {
            Task { [backend] in await backend.teardown() }
            try? FileManager.default.removeItem(at: database.databaseURL!.deletingLastPathComponent())
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func add() { value.withLock { $0 += 1 } }
    }

    /// Checks that `stop` returns only once the write held up is over.
    private func expectWaits(_ fixture: Fixture, _ stop: @escaping @Sendable () async -> Void) async throws {
        let isOver = Counter()
        let stopping = Task {
            await stop()
            isOver.add()
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(isOver.count == 0)
        fixture.gate.release()
        await stopping.value
    }

    @Test("A backfill whose callers have gone is waited for")
    func cancelledBackfill() async throws {
        let fixture = try await Fixture(DatabaseGate(Self.bodyWrite, isForWrites: true))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        fixture.gate.hold()

        let caller = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        caller.cancel()
        await caller.value
        try await expectWaits(fixture) { await engine.stopBackgroundFetches() }
        await engine.shutDown()
    }

    @Test("A backfill starts only once a cancelled one is done with the database")
    func backfillsDontOverlap() async throws {
        let fixture = try await Fixture(DatabaseGate(Self.bodyWrite, isForWrites: true))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        fixture.gate.hold()

        let first = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        first.cancel()
        await first.value
        let second = Task { await engine.backfillBodies() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.requests.count == 1)

        fixture.gate.release()
        await second.value
        #expect(fixture.requests.count > 1)
        await engine.shutDown()
    }

    @Test("A backfill cancelled while it looks at what is stored downloads nothing")
    func cancelledDuringRead() async throws {
        let fixture = try await Fixture(DatabaseGate("SELECT id, bodyFetched FROM emails"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        fixture.gate.hold()
        let caller = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        caller.cancel()
        await caller.value
        fixture.gate.release()
        await engine.stopBackgroundFetches()
        #expect(fixture.requests.count == 0)
        await engine.shutDown()
    }

    @Test("Bodies no longer on show, whose download was cancelled, are waited for", arguments: [false, true])
    func supersededVisibleRows(isForGood: Bool) async throws {
        let fixture = try await Fixture(DatabaseGate(Self.bodyWrite, isForWrites: true))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        fixture.gate.hold()

        let first = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-1"]) }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        // Never answered, so it has nothing to store.
        await fixture.backend.setResponseGate { _ in try await Task.sleep(for: .seconds(60)) }
        let second = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-2"]) }
        try await Task.sleep(for: .milliseconds(200))
        try await expectWaits(fixture) {
            if isForGood { await engine.shutDown() } else { await engine.stopBackgroundFetches() }
        }
        await engine.shutDown()
        _ = await first.value
        _ = await second.value
    }

    @Test("A download for rows on show is waited for on signing out, though opening one of them asked again")
    func openedWhileVisible() async throws {
        let fixture = try await Fixture(DatabaseGate(Self.bodyWrite, isForWrites: true))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        fixture.gate.hold()

        let visible = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-1"]) }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        // Never answered, so it has nothing to store.
        let asked = Counter()
        await fixture.backend.setResponseGate { _ in
            asked.add()
            try await Task.sleep(for: .seconds(60))
        }
        let opened = Task { try await engine.fetchEmailBody(emailId: "em-1") }
        #expect(try await waitUntil { asked.count == 1 })
        try await expectWaits(fixture) { await engine.shutDown() }
        _ = await visible.value
        _ = await opened.result
    }

    // MARK: Requests shared or replaced

    /// Has the first request for bodies wait until the returned value is set.
    private func holdFirstRequest(_ fixture: Fixture) async -> Flag {
        let isReleased = Flag()
        await fixture.backend.setCustomMethodHandler { [requests = fixture.requests] call, _ in
            guard call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil else { return nil }
            requests.add()
            if requests.count == 1 {
                while !isReleased.isSet { try await Task.sleep(for: .milliseconds(5)) }
            }
            return nil
        }
        return isReleased
    }

    private final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }

    private func missingBodies(_ fixture: Fixture) async throws -> Int? {
        try await fixture.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM emails WHERE bodyFetched = 0") }
    }

    @Test("Opening an email that the backfill is downloading leaves no request for a stop to wait for")
    func openedDuringBackfill() async throws {
        let fixture = try await Fixture(DatabaseGate("-"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        // The only one it has to download.
        try await fixture.database.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 1 WHERE id <> 'em-24'")
        }
        let isReleased = await holdFirstRequest(fixture)
        let backfill = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.requests.count == 1 })
        #expect(try await engine.fetchEmailBody(emailId: "em-24").bodyFetched)

        let isStopped = Flag()
        let stop = Task {
            await engine.stopBackgroundFetches()
            isStopped.set()
        }
        #expect(try await waitUntil { isStopped.isSet })
        isReleased.set()
        await stop.value
        await backfill.value
        await engine.shutDown()
    }

    @Test("The rest of a request cancelled for one of its emails is downloaded afterwards")
    func restOfCancelledRequest() async throws {
        let fixture = try await Fixture(DatabaseGate("-"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        // The first request is never answered.
        let isReleased = await holdFirstRequest(fixture)
        let backfill = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.requests.count == 1 })
        #expect(try await engine.fetchEmailBody(emailId: "em-24").bodyFetched)

        #expect(try await waitUntil { try await missingBodies(fixture) == 0 })
        isReleased.set()
        await backfill.value
        await engine.shutDown()
    }

    @Test("Rows on show keep the backfill's request they wait for, whatever ends the backfill", arguments: [false, true])
    func sharedRequest(isStopped: Bool) async throws {
        let fixture = try await Fixture(DatabaseGate("-"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        let isReleased = await holdFirstRequest(fixture)
        let backfill = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.requests.count == 1 })
        let visible = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-23"]) }
        // It has joined once it has ended the backfill.
        await backfill.value
        try await Task.sleep(for: .milliseconds(200))

        if isStopped {
            // Though the request goes on.
            await engine.stopBackgroundFetches()
        } else {
            // One that is in the request, and one that isn't.
            for id in ["em-24", "em-1"] {
                #expect(try await engine.fetchEmailBody(emailId: id).bodyFetched)
            }
        }
        #expect(!isReleased.isSet)
        isReleased.set()
        #expect(await visible.value == ["th-23"])
        await engine.shutDown()
    }

    @Test("Rows cancelled before they join the backfill's request don't keep it from a stop")
    func cancelledBeforeJoining() async throws {
        let fixture = try await Fixture(DatabaseGate("SELECT id, bodyFetched FROM emails"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        let isReleased = await holdFirstRequest(fixture)
        let backfill = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.requests.count == 1 })
        fixture.gate.hold()
        let visible = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-24"]) }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        visible.cancel()
        fixture.gate.release()
        _ = await visible.value

        await engine.stopBackgroundFetches()
        isReleased.set()
        await backfill.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await missingBodies(fixture) == 25)
        await engine.shutDown()
    }

    @Test("Rows cancelled before they ask for anything leave the download of others alone")
    func cancelledBeforeReplacing() async throws {
        let fixture = try await Fixture(DatabaseGate("SELECT id, bodyFetched FROM emails"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        let isReleased = await holdFirstRequest(fixture)
        let visible = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-1"]) }
        #expect(try await waitUntil { fixture.requests.count == 1 })
        fixture.gate.hold()
        let others = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-2"]) }
        #expect(try await waitUntil { fixture.gate.count == 1 })
        others.cancel()
        fixture.gate.release()
        _ = await others.value

        isReleased.set()
        #expect(await visible.value == ["th-1"])
        await engine.shutDown()
    }

    @Test("A request whose callers have gone is there for the next rows that want it, but not past a stop", arguments: [false, true])
    func abandonedRequest(isStopped: Bool) async throws {
        let fixture = try await Fixture(DatabaseGate("-"))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        let isReleased = await holdFirstRequest(fixture)
        let backfill = Task { await engine.backfillBodies() }
        #expect(try await waitUntil { fixture.requests.count == 1 })
        let visible = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-24"]) }
        // It has joined once it has ended the backfill.
        await backfill.value
        // Keeps the backfill from resuming.
        await engine.setPrefetchEnvironmentOverride(
            PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false)
        )
        visible.cancel()
        _ = await visible.value
        #expect(!isReleased.isSet)

        if isStopped {
            await engine.stopBackgroundFetches()
            isReleased.set()
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await missingBodies(fixture) == 25)
        } else {
            let next = Task { await engine.prefetchBodiesForThreads(threadIds: ["th-24", "th-23"]) }
            try await Task.sleep(for: .milliseconds(100))
            isReleased.set()
            #expect(await next.value == ["th-23", "th-24"])
            #expect(fixture.requests.count == 1)
        }
        await engine.shutDown()
    }

    @Test("Of two stops at once, both wait for older mail")
    func olderMailStoppedTwice() async throws {
        let fixture = try await Fixture(DatabaseGate("OlderEmail", isForWrites: true))
        defer { fixture.tearDown() }
        let engine = fixture.engine
        // Has the next sync fetch it again.
        try await fixture.database.writer.write { db in
            try db.execute(sql: "DELETE FROM sync_states WHERE dataType = ?", arguments: [SyncDataType.olderEmail.rawValue])
        }
        fixture.gate.hold()
        _ = try await engine.syncNow()
        #expect(try await waitUntil { fixture.gate.count == 1 })

        let first = Task { await engine.stopBackgroundFetches() }
        try await Task.sleep(for: .milliseconds(50))
        try await expectWaits(fixture) { await engine.stopBackgroundFetches() }
        await first.value
        await engine.shutDown()
    }
}
