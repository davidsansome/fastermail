import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Stopping for the background")
struct StopForBackgroundTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
    }

    /// Holds back requests calling `method` until opened.
    private final class Gate: Sendable {
        let isOpen = Mutex(false)
        let arrivals = Mutex(0)
        func open() { isOpen.withLock { $0 = true } }
    }

    private func makeFixture(
        maxDelayedSend: Int? = nil, retryDelay: TimeInterval = 0.1, autoSaveDelay: TimeInterval = 1.5, draftSyncDelay: TimeInterval = 10,
        emailIds: [String] = ["em-1", "em-2"], gate: DatabaseGate? = nil
    ) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        if let maxDelayedSend {
            await backend.setMaxDelayedSend(maxDelayedSend)
        }
        for id in emailIds {
            await backend.putEmail(Email(
                id: id,
                threadId: "th-\(id)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: Date(),
                subject: "Background test"
            ))
        }
        let database = try gate?.database() ?? AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: database,
            configuration: SyncEngineConfiguration(
                draftAutoSaveDebounce: autoSaveDelay, draftRemoteSyncIdleDelay: draftSyncDelay,
                outboxBaseRetryDelay: retryDelay
            )
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopBackgroundFetches()
        await backend.clearRecordedRequests()
        return Fixture(backend: backend, database: database, engine: engine)
    }

    private func hold(_ method: String, on backend: MockJMAPBackend) async -> Gate {
        let gate = Gate()
        await backend.setCustomMethodHandler { call, _ in
            if call.name == method, !gate.isOpen.withLock({ $0 }) {
                gate.arrivals.withLock { $0 += 1 }
                while !gate.isOpen.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            return nil
        }
        return gate
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func states(_ database: AppGroupDatabase) async throws -> [String] {
        try await database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT state FROM pending_mutations ORDER BY rowid")
        }
    }

    private func requests(_ method: String, _ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == method }.count
    }

    private var draft: LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-1",
            identityId: "id-1",
            subject: "Going out",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Hello"
        )
    }

    private let acked = PendingMutationState.acked.rawValue
    private let queued = PendingMutationState.queued.rawValue

    @Test("A send running inside a sync finishes and is stored, while the sync's reads stop")
    func runningSendFinishes() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        let gate = await hold("EmailSubmission/set", on: fixture.backend)
        let sync = Task { try await fixture.engine.syncNow() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        let stop = Task { await fixture.engine.stopForBackground(within: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        gate.open()
        #expect(await stop.value == false)

        #expect(try await states(fixture.database) == [acked])
        #expect(await fixture.backend.submissions.count == 1)
        await #expect(throws: CancellationError.self) { try await sync.value }
        #expect(await requests("Email/changes", fixture.backend) == 0)
    }

    @Test("Queued changes are sent, a send held for undo at its time")
    func queuedRowsAreDrained() async throws {
        // No server-side hold, so the send waits in the outbox.
        let fixture = try await makeFixture(maxDelayedSend: 0)
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        let sent = try await fixture.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 3))
        let deadline = try #require(sent.undoWindowExpiresAt)

        #expect(await fixture.engine.stopForBackground(within: .seconds(10)) == false)

        #expect(Date() >= deadline)
        #expect(try await states(fixture.database) == [acked, acked])
        #expect(await fixture.backend.submissions.count == 1)
    }

    @Test("A send that can't go out in time stays queued and is not sent early")
    func heldSendBeyondBudgetWaits() async throws {
        let fixture = try await makeFixture(maxDelayedSend: 0)
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 20))

        let took = await ContinuousClock().measure {
            #expect(await fixture.engine.stopForBackground(within: .seconds(5)) == true)
        }

        #expect(took < .seconds(2))
        #expect(try await states(fixture.database) == [queued])
        #expect(await fixture.backend.submissions.isEmpty)
    }

    @Test("A send and a draft sync under way outside the outbox are waited for")
    func directSendAndDraftFinish() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        var other = draft
        other.clientId = "draft-2"
        other.subject = "Unfinished"
        await fixture.engine.draftSync.scheduleAutoSave(other)
        let gate = await hold("EmailSubmission/set", on: fixture.backend)
        let send = Task { try await fixture.engine.submissionManager.send(draft: draft, mode: .immediate) }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        let isStopped = Mutex(false)
        let stop = Task {
            await fixture.engine.stopForBackground(within: .seconds(10))
            isStopped.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!isStopped.withLock { $0 })
        gate.open()
        await stop.value

        // The send, then the other draft's upload.
        #expect(try await states(fixture.database) == [acked, acked])
        #expect(await fixture.backend.emails.values.contains { $0.subject == "Unfinished" })
        _ = try await send.value
    }

    @Test("A sync's downloads stop at once")
    func readsStop() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let gate = await hold("Email/changes", on: fixture.backend)
        defer { gate.open() }
        await fixture.engine.startListening()
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } >= 1 })

        let took = await ContinuousClock().measure {
            #expect(await fixture.engine.stopForBackground(within: .seconds(10)) == false)
        }

        #expect(took < .seconds(2))
        #expect(await !fixture.engine.hasScheduledOutboxRetry)
    }

    @Test("Once time is up the running request finishes and no further change is taken")
    func deadlineStopsTakingRows() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-2"])
        let gate = await hold("Email/set", on: fixture.backend)
        // Under way before the clock starts, so that however slow the machine is, time runs out during it.
        let flush = Task { try await fixture.engine.flushOutbox() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        #expect(await fixture.engine.stopForBackground(within: .milliseconds(300)) == true)
        gate.open()
        _ = try await flush.value

        #expect(try await states(fixture.database) == [acked, queued])
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await states(fixture.database) == [acked, queued])
        #expect(await requests("Email/set", fixture.backend) == 1)

        // A flush started late doesn't lift that; returning does.
        _ = try await fixture.engine.flushOutbox()
        #expect(try await states(fixture.database) == [acked, queued])
        fixture.engine.resumeSending()
        _ = try await fixture.engine.flushOutbox()
        #expect(try await states(fixture.database) == [acked, acked])
    }

    @Test("Returning meanwhile resumes at once, and nothing is sent twice")
    func returningMeanwhile() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-2"])
        let gate = await hold("Email/set", on: fixture.backend)
        let stop = Task { await fixture.engine.stopForBackground(within: .seconds(20)) }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        let took = await ContinuousClock().measure {
            stop.cancel()
            _ = await stop.value
            await fixture.engine.startListening()
        }
        #expect(took < .seconds(2))
        gate.open()

        // The sync that follows clears the rows away.
        #expect(try await waitUntil { try await states(fixture.database).allSatisfy { $0 == acked } })
        #expect(try await waitUntil { await requests("Email/changes", fixture.backend) > 0 })
        #expect(await requests("Email/set", fixture.backend) == 2)
        for id in ["em-1", "em-2"] {
            #expect(await fixture.backend.emails[id]?.mailboxIds?["mb-inbox"] != true)
        }
        await fixture.engine.stopListening()
    }

    @Test("A send due shortly before the deadline is not slept past")
    func shortHoldNearDeadline() async throws {
        // The gap between retries is longer than the whole budget.
        let fixture = try await makeFixture(maxDelayedSend: 0, retryDelay: 5)
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 1))

        #expect(await fixture.engine.stopForBackground(within: .seconds(3)) == false)
        #expect(await fixture.backend.submissions.count == 1)
    }

    @Test("stopListening also ends what stopForBackground is doing")
    func stopListeningDuringStop() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-2"])
        let gate = await hold("Email/set", on: fixture.backend)
        defer { gate.open() }
        let stop = Task { await fixture.engine.stopForBackground(within: .seconds(20)) }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        var unsaved = draft
        unsaved.clientId = "draft-2"
        await fixture.engine.draftSync.scheduleAutoSave(unsaved)

        let took = await ContinuousClock().measure {
            await fixture.engine.stopListening()
            _ = await stop.value
        }
        #expect(took < .seconds(2))
        gate.open()
        try await Task.sleep(for: .milliseconds(300))

        #expect(await requests("Email/set", fixture.backend) == 1)
        #expect(try await states(fixture.database).count == 2)
    }

    @Test("A sync is cancelled with its only caller, but not while another waits for it")
    func syncCancellation() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let gate = await hold("Email/changes", on: fixture.backend)
        let engine = fixture.engine

        let alone = Task { try await engine.syncNow() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        alone.cancel()
        await #expect(throws: CancellationError.self) { try await alone.value }

        let first = Task { try await engine.syncNow() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 2 })
        let second = Task { try await engine.syncNow() }
        try await Task.sleep(for: .milliseconds(100))
        first.cancel()
        try await Task.sleep(for: .milliseconds(100))
        gate.open()
        _ = try await second.value
    }

    @Test("Running out of time halts sending until it is resumed")
    func haltAndStaleFlush() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let engine = fixture.engine
        _ = try await engine.outbox.archive(emailIds: ["em-1"])

        let abandoning = engine.abandonForExpiry()
        _ = try await engine.flushOutbox()
        #expect(try await states(fixture.database) == [queued])

        await abandoning.value
        await engine.startListening()
        #expect(try await waitUntil { try await states(fixture.database).allSatisfy { $0 == acked } })
        #expect(try await waitUntil { await requests("Email/changes", fixture.backend) > 0 })
        await engine.stopListening()
    }

    /// Both on the engine's own executor, so the resume surely comes before the abandoning runs.
    private func abandonThenResume(_ engine: isolated SyncEngine) -> Task<Void, Never> {
        let abandoning = engine.abandonForExpiry()
        engine.resumeSending()
        return abandoning
    }

    @Test("An abandon overtaken by a resume leaves listening alone")
    func lateAbandon() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await fixture.engine.startListening()

        await abandonThenResume(fixture.engine).value

        #expect(await fixture.engine.isListening)
        await fixture.engine.stopListening()
    }

    @Test("With no time left nothing is sent")
    func noBudget() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        await fixture.engine.draftSync.scheduleAutoSave(draft)

        #expect(await fixture.engine.stopForBackground(within: .zero) == true)
        try await Task.sleep(for: .milliseconds(100))

        #expect(await requests("Email/set", fixture.backend) == 0)
        #expect(try await states(fixture.database) == [queued])
    }

    @Test("With no time left, a flush under way takes nothing more, though the stop still waits for it")
    func noBudgetDuringFlush() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-2"])
        let gate = await hold("Email/set", on: fixture.backend)
        let flush = Task { try await fixture.engine.flushOutbox() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        let resumption = fixture.engine.outbox.resumption

        let stop = Task { await fixture.engine.stopForBackground(within: .zero) }
        #expect(try await waitUntil { fixture.engine.outbox.resumption > resumption })
        #expect(fixture.engine.outbox.isHaltRequested)
        gate.open()

        _ = try await flush.value
        #expect(await stop.value == true)
        #expect(try await states(fixture.database) == [acked, queued])
        #expect(await requests("Email/set", fixture.backend) == 1)
    }

    @Test("A stop that returns early leaves nothing to be sent or written until sending is resumed")
    func earlyReturnHalts() async throws {
        let fixture = try await makeFixture(maxDelayedSend: 0, autoSaveDelay: 0.05)
        defer { Task { await fixture.backend.teardown() } }
        let engine = fixture.engine
        _ = try await engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 100))
        #expect(await engine.stopForBackground(within: .seconds(50)) == true)

        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        _ = try await engine.flushOutbox()
        var edited = draft
        edited.clientId = "draft-2"
        await engine.draftSync.scheduleAutoSave(edited)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await states(fixture.database) == [queued, queued])
        #expect(try await engine.draftSync.fetchLocalDraft(clientId: "draft-2") == nil)

        await engine.startListening()
        #expect(try await waitUntil { try await engine.draftSync.fetchLocalDraft(clientId: "draft-2") != nil })
        #expect(try await waitUntil { await requests("Email/set", fixture.backend) == 1 })
        await engine.stopListening()
    }

    @Test("A direct send begun while sending is halted waits in the outbox")
    func directSendWhileHalted() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await fixture.engine.stopForBackground(within: .zero)

        _ = try await fixture.engine.submissionManager.send(draft: draft, mode: .immediate)
        #expect(await fixture.backend.submissions.isEmpty)
        #expect(try await states(fixture.database) == [queued])

        fixture.engine.resumeSending()
        _ = try await fixture.engine.flushOutbox()
        // It may have joined the send's own flush.
        await fixture.engine.outbox.waitForFlush()
        #expect(await fixture.backend.submissions.count == 1)
        #expect(try await states(fixture.database) == [acked])
    }

    @Test("A stop called off as it begins never halts what called it off")
    func returnAsStopBegins() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        for round in 0..<300 {
            let stop = Task { await fixture.engine.stopForBackground(within: .zero) }
            for _ in 0..<(round % 60) * 20 { _ = fixture.engine.outbox.resumption }
            stop.cancel()
            fixture.engine.resumeSending()
            _ = await stop.value
            #expect(!fixture.engine.outbox.isHaltRequested)
        }
    }

    private struct Randomness: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// What must stay as it is while sending is halted: the changes not yet taken, and the stored draft's text.
    private struct Untouched: Equatable {
        var queued: [String: Double?]
        var subject: String?

        /// Read in a write, so that one that was already past its check has been stored.
        init(_ database: AppGroupDatabase) async throws {
            self = try await database.writer.write { db in
                let rows = try Row.fetchAll(db, sql: "SELECT id, nextAttemptAt FROM pending_mutations WHERE state = 'queued'")
                return Untouched(
                    queued: Dictionary(uniqueKeysWithValues: rows.map { ($0["id"], $0["nextAttemptAt"]) }),
                    subject: try String.fetchOne(db, sql: "SELECT subject FROM local_drafts")
                )
            }
        }

        private init(queued: [String: Double?], subject: String?) {
            self.queued = queued
            self.subject = subject
        }
    }

    @Test("Whatever stops and resumes, a halt holds until resumed, and everything is sent once", arguments: 0..<20)
    func randomStops(seed: UInt64) async throws {
        var random = Randomness(state: seed)
        let ids = (0..<40).map { "em-\($0)" }
        let fixture = try await makeFixture(retryDelay: 0.01, autoSaveDelay: 0.005, draftSyncDelay: 0.02, emailIds: ids)
        defer { Task { await fixture.backend.teardown() } }
        let (engine, database) = (fixture.engine, fixture.database)
        await fixture.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set" { try await Task.sleep(for: .milliseconds(3)) }
            return nil
        }

        var unsent = ids[...]
        var edits = 0
        var stops: [Task<Bool, Never>] = []
        var flushes: [Task<Void, Never>] = []
        // As first seen in this halt.
        var untouched: Untouched?

        func check() async throws {
            guard engine.outbox.isHaltRequested else { return #expect(untouched == nil) }
            let now = try await Untouched(database)
            if let untouched {
                #expect(now.queued.filter { untouched.queued.keys.contains($0.key) } == untouched.queued)
                #expect(now.subject == untouched.subject)
            }
            untouched = now
        }
        func callOff() {
            stops.forEach { $0.cancel() }
            stops = []
        }
        func flush() {
            flushes.append(Task { _ = try? await engine.flushOutbox() })
        }

        for _ in 0..<80 {
            try await check()
            switch Int.random(in: 0..<10, using: &random) {
            case 0...2:
                if let id = unsent.popFirst() { _ = try await engine.outbox.archive(emailIds: [id]) }
            case 3:
                flush()
            case 4:
                edits += 1
                var edited = draft
                edited.subject = "Edit \(edits)"
                await engine.draftSync.scheduleAutoSave(edited)
            case 5, 6:
                let budget = Duration.milliseconds(Int.random(in: 0...20, using: &random))
                let resumption = engine.outbox.resumption
                untouched = nil
                stops.append(Task { await engine.stopForBackground(within: budget) })
                #expect(try await waitUntil { engine.outbox.resumption > resumption })
            case 7:
                // Returned by itself.
                guard let stop = stops.last else { break }
                _ = await stop.value
                #expect(engine.outbox.isHaltRequested)
            case 8:
                // Back in the app, or new work in the background.
                callOff()
                engine.resumeSending()
                untouched = nil
                if Bool.random(using: &random) { await engine.startListening() } else { flush() }
            default:
                callOff()
                _ = engine.abandonForExpiry()
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...8, using: &random)))
        }
        try await check()

        // Typed as the app goes away and comes back: stored without another edit.
        for _ in 0..<10 {
            callOff()
            edits += 1
            var edited = draft
            edited.subject = "Edit \(edits)"
            await engine.draftSync.scheduleAutoSave(edited)
            await engine.stopForBackground(within: .zero)
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...8, using: &random)))
            await engine.startListening()
            #expect(try await waitUntil {
                try await engine.draftSync.fetchLocalDraft(clientId: "draft-1")?.subject == "Edit \(edits)"
            })
        }
        while let id = unsent.popFirst() { _ = try await engine.outbox.archive(emailIds: [id]) }
        await engine.startListening()
        #expect(try await waitUntil {
            _ = try await engine.flushOutbox()
            return await !engine.outbox.hasUnsentChanges()
        })
        for flush in flushes { await flush.value }
        await engine.stopListening()

        let sent = await fixture.backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/set" }
            .flatMap { call -> [String] in
                guard case .object(let update)? = call.arguments["update"] else { return [] }
                return Array(update.keys)
            }
        #expect(sent.filter(ids.contains).sorted() == ids.sorted())
        let drafts = await fixture.backend.emails.values.compactMap(\.subject).filter { $0.hasPrefix("Edit") }
        #expect(drafts == ["Edit \(edits)"])
    }

    enum Meanwhile {
        case nothing, newerEdit, retired
        /// Its save has begun too, behind the first one.
        case newerEditRefusedAsWell
    }

    /// In one step on the actor, which the refused save needs to go on: lets the halt refuse it, then
    /// returns to the app as `startListening` does.
    private func returnAsSaveIsRefused(
        _ drafts: isolated DraftSyncManager, _ gate: DatabaseGate, _ meanwhile: Meanwhile, newer: LocalDraftRecord
    ) throws {
        gate.release()
        // Writes take turns, so the refused one is over after this.
        try drafts.database.writer.write { _ in }
        drafts.outbox.resumeFlushing()
        drafts.rearmTimers()
        switch meanwhile {
        case .nothing, .newerEditRefusedAsWell: break
        case .newerEdit: drafts.scheduleAutoSave(newer)
        case .retired: drafts.retireDraft(clientId: newer.clientId)
        }
    }

    @Test(
        "Text whose save a halt refused is stored and uploaded, though the return came before it was put back",
        arguments: [Meanwhile.nothing, .newerEdit, .retired, .newerEditRefusedAsWell], [false, true]
    )
    func refusedSaveIsPutBack(meanwhile: Meanwhile, isStopSaving: Bool) async throws {
        let gate = DatabaseGate("BEGIN", isForWrites: true)
        let delay = isStopSaving ? 0.5 : 0.05
        let fixture = try await makeFixture(autoSaveDelay: delay, draftSyncDelay: delay, gate: gate)
        defer {
            Task { await fixture.backend.teardown() }
            try? FileManager.default.removeItem(at: fixture.database.databaseURL!.deletingLastPathComponent())
        }
        let drafts = fixture.engine.draftSync
        var newer = draft
        newer.subject = "Newer"

        fixture.engine.outbox.haltFlush()
        gate.hold()
        await drafts.scheduleAutoSave(draft)
        // Otherwise the timer saves it.
        let stopping = isStopSaving ? Task { await drafts.finishPendingSyncs(until: .now + .seconds(60)) } : nil
        let isHeld = try await waitUntil { gate.count == 1 }
        if meanwhile == .newerEditRefusedAsWell { await drafts.scheduleAutoSave(newer) }
        // Every timer there is fires, so that none is left to save the text.
        try await Task.sleep(for: .seconds(delay + 0.2))
        try await returnAsSaveIsRefused(drafts, gate, meanwhile, newer: newer)
        await stopping?.value
        #expect(isHeld)

        if meanwhile == .retired {
            try await Task.sleep(for: .milliseconds(800))
            #expect(try await drafts.fetchLocalDraft(clientId: "draft-1") == nil)
            return
        }
        let subject = meanwhile == .nothing ? draft.subject : "Newer"
        #expect(try await waitUntil { try await drafts.fetchLocalDraft(clientId: "draft-1")?.subject == subject })
        // The upload is owed in the outbox, whose retries do this while the app is listening.
        #expect(try await waitUntil {
            _ = try await fixture.engine.flushOutbox()
            return await fixture.backend.emails.values.compactMap(\.subject).contains(subject)
        })
    }

    @Test("A save that keeps failing is tried again less and less often, and then stored and uploaded")
    func failingSave() async throws {
        let fixture = try await makeFixture(autoSaveDelay: 0, draftSyncDelay: 0)
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await fixture.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse BEFORE INSERT ON local_drafts BEGIN SELECT RAISE(ABORT, 'full'); END
                """)
        }

        await drafts.scheduleAutoSave(draft)
        #expect(try await waitUntil { await drafts.failedSaves["draft-1"] != nil })
        try await Task.sleep(for: .milliseconds(500))
        #expect(await drafts.failedSaves["draft-1", default: 0] < 5)

        try await fixture.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
        #expect(try await waitUntil { try await drafts.fetchLocalDraft(clientId: "draft-1") != nil })
        #expect(await drafts.failedSaves.isEmpty)
        #expect(try await waitUntil {
            _ = try await fixture.engine.flushOutbox()
            return await fixture.backend.emails.values.contains { $0.subject == draft.subject }
        })
    }

    @Test("A draft left alone is uploaded by its idle timer")
    func idleUpload() async throws {
        let fixture = try await makeFixture(autoSaveDelay: 0.05, draftSyncDelay: 1)
        defer { Task { await fixture.backend.teardown() } }
        await fixture.engine.draftSync.scheduleAutoSave(draft)
        #expect(try await waitUntil { await fixture.backend.emails.values.contains { $0.subject == draft.subject } })
    }

    @Test("A change being taken up when time runs out is left for later")
    func haltDuringDequeue() async throws {
        // Only taking up a row reads this in a write.
        let gate = DatabaseGate("SELECT * FROM sync_states WHERE accountId", isForWrites: true)
        let database = try gate.database()
        let backend = MockJMAPBackend()
        defer {
            Task { await backend.teardown() }
            try? FileManager.default.removeItem(at: database.databaseURL!.deletingLastPathComponent())
        }
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(id: "em-1", threadId: "th-1", mailboxIds: ["mb-inbox": true], receivedAt: Date()))
        let engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: database)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopBackgroundFetches()
        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        await backend.clearRecordedRequests()

        gate.hold()
        let flush = Task { try await engine.flushOutbox() }
        let isHeld = try await waitUntil { gate.count == 1 }
        engine.outbox.haltFlush()
        gate.release()
        _ = try await flush.value

        #expect(isHeld)
        #expect(try await states(database) == [queued])
        #expect(await requests("Email/set", backend) == 0)
        engine.resumeSending()
        _ = try await engine.flushOutbox()
        #expect(try await states(database) == [acked])
        #expect(await requests("Email/set", backend) == 1)
    }

    @Test("A deadline passing after sending has resumed halts nothing")
    func staleDeadline() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-2"])
        let gate = await hold("Email/set", on: fixture.backend)
        let flush = Task { try await fixture.engine.flushOutbox() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        let resumption = fixture.engine.outbox.resumption
        let stop = Task { await fixture.engine.stopForBackground(within: .milliseconds(300)) }
        #expect(try await waitUntil { fixture.engine.outbox.resumption > resumption })

        fixture.engine.resumeSending()
        _ = await stop.value
        gate.open()
        _ = try await flush.value

        #expect(try await waitUntil { try await states(fixture.database) == [acked, acked] })
    }

    /// A send held for a second, which the drain sleeps on.
    private func heldSend() async throws -> Fixture {
        let fixture = try await makeFixture(maxDelayedSend: 0)
        _ = try await fixture.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 3))
        return fixture
    }

    @Test("A cancelled stop leaves nothing draining")
    func cancelledStopStopsDraining() async throws {
        let fixture = try await heldSend()
        defer { Task { await fixture.backend.teardown() } }
        let stop = Task { await fixture.engine.stopForBackground(within: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))

        stop.cancel()
        _ = await stop.value
        try await Task.sleep(for: .milliseconds(1500))

        #expect(try await states(fixture.database) == [queued])
    }

    @Test("A later stop supersedes an earlier one's drain")
    func laterStopSupersedes() async throws {
        let fixture = try await heldSend()
        defer { Task { await fixture.backend.teardown() } }
        let first = Task { await fixture.engine.stopForBackground(within: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))

        #expect(await fixture.engine.stopForBackground(within: .milliseconds(300)) == true)
        _ = await first.value
        try await Task.sleep(for: .milliseconds(1500))

        #expect(try await states(fixture.database) == [queued])
    }

    @Test("A drain that loses the network while waiting sends nothing")
    func networkLostDuringPause() async throws {
        let fixture = try await heldSend()
        defer { Task { await fixture.backend.teardown() } }
        let stop = Task { await fixture.engine.stopForBackground(within: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))

        await fixture.engine.setNetworkAvailable(false)
        _ = await stop.value

        #expect(try await states(fixture.database) == [queued])
    }

    @Test("A draft sync cut off by the database closing is still owed")
    func draftSyncStaysOwed() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await fixture.engine.draftSync.scheduleAutoSave(draft)
        try await fixture.engine.draftSync.flushLocalAutoSave(clientId: draft.clientId)
        let gate = await hold("Email/set", on: fixture.backend)
        let sync = Task { try await fixture.engine.draftSync.syncDraftNow(clientId: draft.clientId) }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        // Stands in for the suspension: every write fails until it is dropped.
        try await fixture.database.writer.write { db in
            for table in ["local_drafts", "pending_mutations", "id_mappings"] {
                for verb in ["INSERT", "UPDATE"] {
                    try db.execute(sql: "CREATE TRIGGER closed_\(table)_\(verb) BEFORE \(verb) ON \(table) BEGIN SELECT RAISE(ABORT, 'closed'); END")
                }
            }
        }
        gate.open()
        await #expect(throws: (any Error).self) { try await sync.value }
        try await fixture.database.writer.write { db in
            for table in ["local_drafts", "pending_mutations", "id_mappings"] {
                for verb in ["INSERT", "UPDATE"] {
                    try db.execute(sql: "DROP TRIGGER closed_\(table)_\(verb)")
                }
            }
        }
        await fixture.backend.clearRecordedRequests()
        // The mock keeps no change log, so the lookup goes by Message-ID query.
        await fixture.backend.setCannotCalculateChanges(["Email/changes"])

        await fixture.engine.stopForBackground(within: .seconds(10))

        // The server took it the first time, so it is looked up rather than uploaded again.
        #expect(await requests("Email/set", fixture.backend) == 0)
        let serverId = try await fixture.engine.draftSync.fetchLocalDraft(clientId: draft.clientId)?.serverEmailId
        let copies = await fixture.backend.emails.values.filter { $0.subject == "Going out" }.map(\.id)
        #expect(copies == [serverId])
    }
}
