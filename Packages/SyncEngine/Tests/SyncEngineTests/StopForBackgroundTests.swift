import Foundation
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

    private func makeFixture(maxDelayedSend: Int? = nil, retryDelay: TimeInterval = 0.1) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        if let maxDelayedSend {
            await backend.setMaxDelayedSend(maxDelayedSend)
        }
        for id in ["em-1", "em-2"] {
            await backend.putEmail(Email(
                id: id,
                threadId: "th-\(id)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: Date(),
                subject: "Background test"
            ))
        }
        let database = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: database,
            configuration: SyncEngineConfiguration(outboxBaseRetryDelay: retryDelay)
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

        #expect(await fixture.engine.stopForBackground(within: .milliseconds(300)) == true)
        gate.open()

        #expect(try await waitUntil { try await states(fixture.database) == [acked, queued] })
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

    @Test("A deadline passing after sending has resumed halts nothing")
    func staleDeadline() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-2"])
        let gate = await hold("Email/set", on: fixture.backend)
        let stop = Task { await fixture.engine.stopForBackground(within: .milliseconds(300)) }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        fixture.engine.resumeSending()
        _ = await stop.value
        gate.open()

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
