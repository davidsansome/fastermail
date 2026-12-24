import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// Whoever asks for a sync gets a complete pass that began after it asked, or an error.
@Suite("Asking for a sync at any moment")
struct SyncRequestRaceTests {
    /// The passes the server has seen: with nothing changed or queued, each is one request.
    private final class PassLog: Sendable {
        /// Whether each has been answered.
        let passes = Mutex<[Bool]>([])
        var count: Int { passes.withLock { $0.count } }

        func isCovered(since start: Int) -> Bool {
            passes.withLock { $0.dropFirst(start).contains(true) }
        }
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
        let log = PassLog()
    }

    private func makeFixture(
        bootstrapped: Bool = true,
        suspendable: Bool = false,
        emails: Int = 0,
        database: AppGroupDatabase? = nil,
        answering answer: @escaping @Sendable (Int) async throws -> Void = { _ in }
    ) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for index in 0..<emails {
            await backend.putEmail(Email(
                id: "em-\(index)", threadId: "th-\(index)", mailboxIds: ["mb-inbox": true], keywords: [:],
                receivedAt: Date().addingTimeInterval(-60), subject: "\(index)"
            ))
        }
        let database = try database ?? AppGroupDatabase.openInMemory(observesSuspensionNotifications: suspendable)
        let engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: database)
        let fixture = Fixture(backend: backend, database: database, engine: engine)
        await engine.setPrefetchEnvironmentOverride(
            PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false)
        )
        if bootstrapped {
            _ = try await engine.bootstrap()
            await engine.waitForOlderMail()
        }
        let log = fixture.log
        await backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { ["Email/changes", "Email/query"].contains($0.name) }) else { return }
            let pass = log.passes.withLock { passes in
                passes.append(false)
                return passes.count - 1
            }
            try await answer(pass)
            log.passes.withLock { $0[pass] = true }
        }
        return fixture
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Asks in the step on the engine's actor that follows the one ending a sync. The new status wakes this
    /// on that actor during the last step of the sync, so before anyone who was waiting for its result.
    private static func askAsSyncEnds(
        _ engine: isolated SyncEngine, _ log: PassLog, statuses: AsyncStream<SyncStatus>, onStart: () -> Void
    ) async throws -> Int {
        var hasStarted = false
        for await status in statuses {
            if case .syncing = status {
                hasStarted = true
                onStart()
            } else if hasStarted {
                break
            }
        }
        let start = log.count
        _ = try await engine.syncNow()
        return start
    }

    @Test("A sync asked for just as another ends gets a pass of its own")
    func askedAsSyncEnds() async throws {
        let isOpen = Mutex(false)
        let fixture = try await makeFixture { _ in
            while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let statuses = await engine.statusUpdates()
        // The sync can't end before this is waiting for it to.
        let late = Task(priority: .high) {
            try await Self.askAsSyncEnds(engine, log, statuses: statuses) { isOpen.withLock { $0 = true } }
        }

        _ = try await engine.syncNow()

        #expect(try await late.value == 1)
        #expect(log.count == 2)
        await engine.stopListening()
    }

    @Test("Many requests during one pass get one more between them")
    func manyRequestsOnePass() async throws {
        let isOpen = Mutex(false)
        let fixture = try await makeFixture { _ in
            while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)

        let first = Task { try await engine.syncNow() }
        #expect(try await waitUntil { log.count == 1 })
        let others = (0..<10).map { _ in Task { try await engine.syncNow() } }
        #expect(try await waitUntil { await engine.callerCounts.sync == 11 })
        isOpen.withLock { $0 = true }

        _ = try await first.value
        for other in others { _ = try await other.value }
        #expect(log.count == 2)
        await engine.stopListening()
    }

    @Test("Stopping during a pass tells whoever asked since it began")
    func stoppedWithRequestPending() async throws {
        let isOpen = Mutex(false)
        let fixture = try await makeFixture { _ in
            while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let first = Task { try await engine.syncNow() }
        #expect(try await waitUntil { log.count == 1 })
        let second = Task { try await engine.syncNow() }
        #expect(try await waitUntil { await engine.callerCounts.sync == 2 })

        await engine.stopListening()
        await #expect(throws: CancellationError.self) { try await second.value }
        _ = await first.result

        // Nothing of it is left over for the next one.
        isOpen.withLock { $0 = true }
        _ = try await engine.syncNow()
        #expect(log.count == 2)
        await engine.stopListening()
    }

    @Test("Asking for the first sync while it runs is followed by a look at what changed since")
    func joinedBootstrap() async throws {
        let isOpen = Mutex(false)
        let fixture = try await makeFixture(bootstrapped: false) { _ in
            while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let first = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { log.count == 1 })
        let second = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { await engine.callerCounts.firstSync == 2 })
        let start = log.count
        isOpen.withLock { $0 = true }

        _ = try await first.value
        #expect(try await second.value != nil)
        #expect(log.isCovered(since: start))
        await engine.stopListening()
    }

    // MARK: Cancelled callers, and stopping

    /// Holds back answers until opened.
    private final class Gate: Sendable {
        private let isOpen = Mutex(false)
        func open() { isOpen.withLock { $0 = true } }
        func wait() async throws {
            while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// Requests that only a first sync makes.
    private func firstSyncs(_ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.count { request in
            Set(request.methodCalls.map(\.name)).isSuperset(of: ["Mailbox/get", "Identity/get", "Email/query"])
        }
    }

    @Test("A first sync goes on until the last who asked for it is cancelled, and none of them waits for it then")
    func bootstrapCallersCancelled() async throws {
        let gate = Gate()
        let fixture = try await makeFixture(bootstrapped: false) { _ in try await gate.wait() }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let first = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { log.count == 1 })
        let second = Task { try await engine.bootstrap() }
        let third = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { await engine.callerCounts.firstSync == 3 })

        // With the gate shut, these return only if they don't wait for the sync.
        for caller in [first, third] {
            caller.cancel()
            await #expect(throws: CancellationError.self) { try await caller.value }
        }
        gate.open()
        #expect(try await second.value != nil)
        #expect(await firstSyncs(fixture.backend) == 1)
        await engine.stopListening()
    }

    @Test("A cancelled caller doesn't wait for a sync that others want")
    func syncCallerCancelled() async throws {
        let gate = Gate()
        let fixture = try await makeFixture { _ in try await gate.wait() }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let first = Task { try await engine.syncNow() }
        #expect(try await waitUntil { log.count == 1 })
        let second = Task { try await engine.syncNow() }
        #expect(try await waitUntil { await engine.callerCounts.sync == 2 })
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }

        gate.open()
        _ = try await first.value
        // Nobody is left who asked for another pass.
        #expect(log.count == 1)
        await engine.stopListening()
    }

    @Test("A caller already cancelled starts nothing on a stopped engine")
    func cancelledBeforeAsking() async throws {
        let fixture = try await makeFixture(emails: 1)
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        await engine.stopListening()
        // Something the outbox loop would send, if it ran.
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.seen, present: true)
        _ = try await engine.outbox.enqueueEmailPatch(emailIds: ["em-0"], patch: patch)

        for bootstrap in [false, true] {
            let caller = Task {
                while !Task.isCancelled { await Task.yield() }
                if bootstrap { _ = try await engine.bootstrap() } else { _ = try await engine.syncNow() }
            }
            caller.cancel()
            await #expect(throws: CancellationError.self) { try await caller.value }
        }
        try await Task.sleep(for: .milliseconds(200))
        let sent = await fixture.backend.recordedRequests.flatMap(\.methodCalls).count { $0.name == "Email/set" }
        #expect(sent == 0)
        #expect(log.count == 0)
        await engine.shutDown()
    }

    @Test("Whoever joined a first sync starts nothing after it if the engine was stopped meanwhile", arguments: [false, true])
    func stoppedWhileJoined(isCancelled: Bool) async throws {
        let gate = Gate()
        let fixture = try await makeFixture(bootstrapped: false) { _ in try await gate.wait() }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let first = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { log.count == 1 })
        let second = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { await engine.callerCounts.firstSync == 2 })
        // Leaves the first sync itself to finish.
        await engine.stopBackgroundFetches()
        if isCancelled { second.cancel() }
        gate.open()

        _ = try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        try await Task.sleep(for: .milliseconds(100))
        let deltas = await fixture.backend.recordedRequests.flatMap(\.methodCalls).count { $0.name == "Email/changes" }
        #expect(deltas == 0)
        await engine.stopListening()
    }

    @Test("A first sync that ends while another caller looks whether there was one isn't repeated")
    func bootstrapEndsDuringRead() async throws {
        let reads = DatabaseGate("SELECT stateToken FROM sync_states")
        let database = try reads.database()
        let fixture = try await makeFixture(bootstrapped: false, database: database)
        defer {
            Task { await fixture.backend.teardown() }
            try? FileManager.default.removeItem(at: database.databaseURL!.deletingLastPathComponent())
        }
        let engine = fixture.engine
        reads.hold()
        let late = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { reads.count == 1 })
        _ = try await engine.bootstrap()
        #expect(await firstSyncs(fixture.backend) == 1)

        reads.release()
        _ = try await late.value
        #expect(await firstSyncs(fixture.backend) == 1)
        await engine.shutDown()
    }

    @Test("A first sync asked for just before the engine is shut down doesn't start after it")
    func shutDownDuringRead() async throws {
        let reads = DatabaseGate("SELECT stateToken FROM sync_states")
        let database = try reads.database()
        let fixture = try await makeFixture(bootstrapped: false, database: database)
        defer {
            Task { await fixture.backend.teardown() }
            try? FileManager.default.removeItem(at: database.databaseURL!.deletingLastPathComponent())
        }
        let engine = fixture.engine
        let seen = Mutex<[SyncStatus]>([])
        let statuses = await engine.statusUpdates()
        let recorder = Task { for await status in statuses { seen.withLock { $0.append(status) } } }
        reads.hold()
        let late = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { reads.count == 1 })
        await engine.shutDown()

        reads.release()
        await #expect(throws: CancellationError.self) { try await late.value }
        try await Task.sleep(for: .milliseconds(50))
        #expect(seen.withLock { $0 } == [.idle])
        recorder.cancel()
    }

    /// Keeps `engine`'s actor busy, so that what is asked of it meanwhile is done in that order.
    private static func occupy(_ engine: isolated SyncEngine, started: borrowing Mutex<Bool>, until isOver: borrowing Mutex<Bool>) {
        started.withLock { $0 = true }
        while !isOver.withLock({ $0 }) { usleep(1_000) }
    }

    @Test("A first sync stopped before its task gets to run does nothing")
    func stoppedBeforeFirstSyncRuns() async throws {
        let reads = DatabaseGate("SELECT stateToken FROM sync_states")
        let database = try reads.database()
        let fixture = try await makeFixture(bootstrapped: false, database: database)
        defer {
            Task { await fixture.backend.teardown() }
            try? FileManager.default.removeItem(at: database.databaseURL!.deletingLastPathComponent())
        }
        let engine = fixture.engine
        let seen = Mutex<[SyncStatus]>([])
        let statuses = await engine.statusUpdates()
        let recorder = Task { for await status in statuses { seen.withLock { $0.append(status) } } }
        reads.hold()
        let first = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { reads.count == 1 })

        // The end of the read, which makes the task, and then the stop: both before the task's first turn.
        let isOccupied = Mutex(false)
        let isOver = Mutex(false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await Self.occupy(engine, started: isOccupied, until: isOver) }
            #expect(try await waitUntil { isOccupied.withLock { $0 } })
            reads.release()
            try await Task.sleep(for: .milliseconds(200))
            group.addTask { await engine.stopListening() }
            try await Task.sleep(for: .milliseconds(200))
            isOver.withLock { $0 = true }
            try await group.waitForAll()
        }

        await #expect(throws: CancellationError.self) { try await first.value }
        try await Task.sleep(for: .milliseconds(50))
        #expect(seen.withLock { $0 } == [.idle])
        #expect(await firstSyncs(fixture.backend) == 0)
        recorder.cancel()
        await engine.shutDown()
    }

    @Test("A first sync that waited for another sync isn't made if that left nothing for it")
    func bootstrapAfterSync() async throws {
        let gate = Gate()
        let fixture = try await makeFixture(bootstrapped: false, emails: 3) { _ in try await gate.wait() }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log) = (fixture.engine, fixture.log)
        let sync = Task { try await engine.syncNow() }
        #expect(try await waitUntil { log.count == 1 })
        let bootstrap = Task { try await engine.bootstrap() }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()

        _ = try await sync.value
        _ = try await bootstrap.value
        #expect(await firstSyncs(fixture.backend) == 0)
        await engine.stopListening()
    }

    // MARK: Random interleavings

    private struct Outcome: Sendable {
        var wasAnswered = false
        var isCovered = false
    }

    /// Notes what the server had seen in the same step on the actor as the request.
    private static func ask(_ engine: isolated SyncEngine, _ log: PassLog, _ calls: Calls, bootstrap: Bool) async -> Outcome {
        let start = log.count
        calls.count.withLock { $0 += 1 }
        do {
            if bootstrap {
                _ = try await engine.bootstrap()
            } else {
                _ = try await engine.syncNow()
            }
            return Outcome(wasAnswered: true, isCovered: log.isCovered(since: start))
        } catch {
            return Outcome()
        }
    }

    private final class Calls: Sendable {
        let count = Mutex(0)
    }

    /// Asks as each of the first few syncs ends, until cancelled.
    private static func askAsSyncsEnd(
        _ engine: isolated SyncEngine, _ log: PassLog, _ calls: Calls, statuses: AsyncStream<SyncStatus>
    ) async -> [Outcome] {
        var outcomes: [Outcome] = []
        var wasSyncing = false
        for await status in statuses where outcomes.count < 8 {
            if !status.isSyncing, wasSyncing {
                outcomes.append(await ask(engine, log, calls, bootstrap: false))
            }
            wasSyncing = status.isSyncing
        }
        return outcomes
    }

    private func missingBodies(_ database: AppGroupDatabase) async throws -> Int {
        try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM emails WHERE bodyFetched = 0") ?? 0 }
    }

    /// Calm: only requests and cancellations, so that everyone else must be answered.
    @Test("Any interleaving of requests and cancellations, calm or with errors, suspensions and stops", arguments: 0..<60)
    func randomInterleavings(seed: Int) async throws {
        var random = SeededGenerator(seed: UInt64(seed))
        let isCalm = seed.isMultiple(of: 2)
        let isBootstrapped = !seed.isMultiple(of: 5)
        let isFailing = Mutex(false)
        let fixture = try await makeFixture(bootstrapped: isBootstrapped, suspendable: !isCalm, emails: 45) { pass in
            try await Task.sleep(for: .microseconds((pass * 7919 + seed * 104_729) % 3_000))
            if isFailing.withLock({ $0 }) { throw URLError(.networkConnectionLost) }
        }
        defer { Task { await fixture.backend.teardown() } }
        let (engine, log, database) = (fixture.engine, fixture.log, fixture.database)
        let calls = Calls()

        var kept: [Task<Outcome, Never>] = []
        var cancelled: [Task<Outcome, Never>] = []
        /// How many bodies were missing when an unlimited backfill was over.
        var backfills: [Task<Int?, Never>] = []
        func cancelSoon(_ cancel: @escaping @Sendable () -> Void) {
            let delay = Int.random(in: 0..<3_000, using: &random)
            Task {
                try? await Task.sleep(for: .microseconds(delay))
                cancel()
            }
        }
        if !isBootstrapped {
            // The first to ask may be the first to go.
            let first = Task { await Self.ask(engine, log, calls, bootstrap: true) }
            _ = try await waitUntil { log.count > 0 }
            cancelled.append(first)
            kept.append(Task { await Self.ask(engine, log, calls, bootstrap: true) })
            cancelSoon { first.cancel() }
        }
        let statuses = await engine.statusUpdates()
        let watcher = Task(priority: .high) { await Self.askAsSyncsEnd(engine, log, calls, statuses: statuses) }

        for _ in 0..<60 {
            switch Int.random(in: 0..<(isCalm ? 17 : 24), using: &random) {
            case 0..<6:
                let bootstrap = Int.random(in: 0..<4, using: &random) == 0
                kept.append(Task { await Self.ask(engine, log, calls, bootstrap: bootstrap) })
            case 6..<10:
                let bootstrap = Int.random(in: 0..<4, using: &random) == 0
                let task = Task { await Self.ask(engine, log, calls, bootstrap: bootstrap) }
                cancelled.append(task)
                cancelSoon { task.cancel() }
            case 10..<14:
                try await Task.sleep(for: .microseconds(Int.random(in: 0..<6_000, using: &random)))
            case 14:
                backfills.append(Task {
                    await engine.backfillBodies()
                    return try? await missingBodies(database)
                })
            case 15:
                let limit = Duration.microseconds(Int.random(in: 0..<5_000, using: &random))
                Task { await engine.backfillBodies(maxDuration: limit) }
            case 16:
                let task = Task { await engine.backfillBodies() }
                cancelSoon { task.cancel() }
            case 17, 18:
                isFailing.withLock { $0.toggle() }
            case 19:
                // GRDB takes this for every such database in the process, so for those of other seeds too.
                database.suspend()
                try await Task.sleep(for: .microseconds(Int.random(in: 0..<2_000, using: &random)))
                database.resume()
            case 20:
                await engine.stopListening()
            case 21:
                _ = await engine.stopForBackground(within: .milliseconds(20))
            case 22:
                await engine.stopBackgroundFetches()
            default:
                await engine.startListening()
            }
        }
        isFailing.withLock { $0 = false }
        if !isCalm, Bool.random(using: &random) {
            await engine.shutDown()
        }

        for task in kept {
            let outcome = await task.value
            #expect(outcome.isCovered || !outcome.wasAnswered)
            // With nothing going wrong, only who cancelled goes without.
            #expect(outcome.wasAnswered || !isCalm)
        }
        for task in cancelled {
            let outcome = await task.value
            #expect(outcome.isCovered || !outcome.wasAnswered)
        }
        watcher.cancel()
        for outcome in await watcher.value {
            #expect(outcome.isCovered || !outcome.wasAnswered)
        }
        for backfill in backfills {
            let missing = await backfill.value
            // Before the first sync has stored anything there may be nothing to wait for.
            #expect(missing == 0 || !isCalm || !isBootstrapped)
        }

        if isCalm, isBootstrapped {
            // Each pass is for someone who asked since the one before.
            #expect(log.count <= calls.count.withLock { $0 })
        }
        if isCalm {
            #expect(await firstSyncs(fixture.backend) == 1)
        }

        // Once stopped, nothing goes on and nothing starts, whatever was on its way.
        await engine.stopListening()
        #expect(await !engine.isSyncing)
        // Judged by what is stored: the mock server hears of a request some time after it was made.
        let changes = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
        try await Task.sleep(for: .milliseconds(350))
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT total_changes()") } == changes)
        #expect(await !engine.hasScheduledOutboxRetry)
        await engine.shutDown()
        await #expect(throws: CancellationError.self) { try await engine.syncNow() }
    }
}
