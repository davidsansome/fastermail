import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// Nothing here calls `flushOutbox` or `syncNow` after the failure being retried, unless said.
@Suite("Outbox retry timer")
struct OutboxRetryTimerTests {
    private static let baseDelay: TimeInterval = 0.1

    private func makeEngine(
        maxDelayedSend: Int? = nil, baseDelay: TimeInterval = Self.baseDelay
    ) async throws -> (MockJMAPBackend, AppGroupDatabase, SyncEngine) {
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
                subject: "Retry test"
            ))
        }
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: db,
            configuration: SyncEngineConfiguration(defaultUndoSendDelaySeconds: 3, outboxBaseRetryDelay: baseDelay)
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return (backend, db, engine)
    }

    private var draft: LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-1",
            identityId: "id-1",
            subject: "Held",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Hello"
        )
    }

    private func rows(_ db: AppGroupDatabase) async throws -> [String] {
        try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT state FROM pending_mutations ORDER BY rowid")
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func allAcked(_ db: AppGroupDatabase) async throws -> Bool {
        try await rows(db).allSatisfy { $0 == PendingMutationState.acked.rawValue }
    }

    /// Makes the server unreachable, counting the attempts to send a change (not the body downloads).
    private func cutOff(_ backend: MockJMAPBackend) -> Attempts {
        let attempts = Attempts()
        MockURLProtocol.register(host: backend.host) { request in
            let jmap = try? JMAPCoding.makeDecoder().decode(JMAPRequest.self, from: request.httpBody ?? Data())
            if jmap?.methodCalls.contains(where: { $0.name == "Email/set" }) == true {
                attempts.times.withLock { $0.append(Date()) }
            }
            throw URLError(.cannotConnectToHost)
        }
        return attempts
    }

    private final class Attempts: Sendable {
        let times = Mutex<[Date]>([])
        var count: Int { times.withLock { $0.count } }
    }

    @Test("A server error is retried with no other trigger, and an idle outbox has no timer")
    func serverErrorIsRetried() async throws {
        let (backend, db, engine) = try await makeEngine()
        defer { Task { await backend.teardown() } }
        #expect(try await waitUntil { await !engine.hasScheduledOutboxRetry })

        let failures = Mutex(2)
        await backend.setCustomMethodHandler { call, _ in
            let fails = call.name == "Email/set" && failures.withLock { left in
                defer { left -= 1 }
                return left > 0
            }
            if fails { throw URLError(.badServerResponse) }
            return nil
        }
        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        _ = try await engine.flushOutbox()
        #expect(try await rows(db) == [PendingMutationState.queued.rawValue])

        #expect(try await waitUntil { try await allAcked(db) })
        #expect(await backend.emails["em-1"]?.mailboxIds?["mb-inbox"] != true)
        #expect(try await waitUntil { await !engine.hasScheduledOutboxRetry })
    }

    @Test("A send held for undo goes out at its time")
    func heldSendGoesOut() async throws {
        let (backend, db, engine) = try await makeEngine(maxDelayedSend: 0)
        defer { Task { await backend.teardown() } }

        let result = try await engine.submissionManager.send(
            draft: draft,
            mode: .undoSend(holdForSeconds: 3)
        )
        let deadline = try #require(result.undoWindowExpiresAt)
        #expect(await backend.submissions.isEmpty)

        #expect(try await waitUntil { try await allAcked(db) })
        #expect(Date() >= deadline)
        #expect(await backend.submissions.count == 1)
    }

    @Test("An unreachable server is tried at growing intervals, and again once it answers")
    func unreachableBacksOff() async throws {
        let (backend, db, engine) = try await makeEngine()
        defer { Task { await backend.teardown() } }
        let attempts = cutOff(backend)

        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        _ = try await engine.outbox.markRead(emailIds: ["em-2"], isRead: true)
        #expect(try await waitUntil { attempts.count >= 5 })
        let times = attempts.times.withLock { Array($0.prefix(5)) }
        // 0.1, 0.2, 0.4, 0.8: a lower bound on each, as a busy machine only adds to them.
        for index in 1..<5 {
            #expect(times[index].timeIntervalSince(times[index - 1]) >= Self.baseDelay * pow(2, Double(index - 1)) * 0.9)
        }

        _ = await backend.makeClient() // reachable again
        #expect(try await waitUntil { try await allAcked(db) })
    }

    @Test("A blocked row waits for its blocker instead of being due")
    func blockedRowWaitsForBlocker() async throws {
        // Longer than the test can take, on a busy machine too.
        let baseDelay: TimeInterval = 600
        let (backend, _, engine) = try await makeEngine(baseDelay: baseDelay)
        defer { Task { await backend.teardown() } }
        await engine.stopBackgroundFetches()
        _ = cutOff(backend)

        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        _ = try await engine.flushOutbox()
        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        await engine.outbox.resetRetryPacing()

        let delay = try #require(try await engine.outbox.delayUntilNextAttempt())
        #expect(delay > 0)
        #expect(delay <= baseDelay)
    }

    @Test("A send held for undo is not delayed by other rows' troubles")
    func heldSendIsNotPaced() async throws {
        let (backend, db, engine) = try await makeEngine(maxDelayedSend: 0)
        defer { Task { await backend.teardown() } }
        await engine.stopBackgroundFetches()

        // A held up flush, several times over, so that the gap is far longer than the undo window.
        _ = cutOff(backend)
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        for _ in 0..<8 {
            try await db.writer.write { db in try db.execute(sql: "UPDATE pending_mutations SET nextAttemptAt = NULL") }
            _ = try await engine.flushOutbox()
        }
        #expect(try #require(try await engine.outbox.delayUntilNextAttempt()) > 5)

        _ = try await engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 1))
        #expect(try #require(try await engine.outbox.delayUntilNextAttempt()) <= 1)
    }

    @Test("A held send recovered from a crash is looked at once, and not sent before its undo time")
    func recoveredHeldSendWaits() async throws {
        let (backend, db, engine) = try await makeEngine(maxDelayedSend: 0)
        defer { Task { await backend.teardown() } }
        await engine.stopBackgroundFetches()
        let result = try await engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 60))
        let deadline = try #require(result.undoWindowExpiresAt)

        // As if the app had died with the row in flight.
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE pending_mutations SET state = 'inFlight', attemptId = 'earlier-launch:1'")
        }
        _ = try await engine.outbox.recoverFromCrash()
        #expect(try await engine.outbox.delayUntilNextAttempt() == 0)

        _ = try await engine.flushOutbox()
        #expect(await backend.submissions.isEmpty)
        #expect(try await rows(db) == [PendingMutationState.queued.rawValue])
        let nextAttemptAt = try await db.reader.read { db in
            try Double.fetchOne(db, sql: "SELECT nextAttemptAt FROM pending_mutations")
        }
        // Released the 2s buffer after the Undo offer ends.
        #expect(nextAttemptAt == deadline.timeIntervalSince1970 + 2)
    }

    @Test("No retries while stopped or without a network")
    func stoppedAndOfflineDoNotRetry() async throws {
        let (backend, db, engine) = try await makeEngine()
        defer { Task { await backend.teardown() } }

        for pause in ["stopped", "offline"] {
            if pause == "stopped" {
                await engine.stopListening()
            } else {
                await engine.setNetworkAvailable(false)
            }
            await backend.clearRecordedRequests()
            _ = try await engine.outbox.setPinned(emailIds: ["em-1"], isPinned: pause == "stopped")
            #expect(await !engine.hasScheduledOutboxRetry)
            try await Task.sleep(for: .seconds(Self.baseDelay * 4))
            #expect(await !backend.recordedRequests.flatMap(\.methodCalls).contains { $0.name == "Email/set" })

            if pause == "stopped" {
                // The app coming back.
                _ = try await engine.syncNow()
            } else {
                await engine.setNetworkAvailable(true)
            }
            #expect(try await waitUntil { try await allAcked(db) })
        }
    }
}
