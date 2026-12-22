import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Undoing a send that may already be out")
struct UndoQueuedSendTests {
    private final class Clock: Sendable {
        let value = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        func now() -> Date { value.withLock { $0 } }
        func advance() { value.withLock { $0 = $0.addingTimeInterval(10) } }
    }

    private final class Fixture: Sendable {
        let backend: MockJMAPBackend
        let db: AppGroupDatabase
        let engine: SyncEngine
        let clock: Clock
        let mutationId: String
        let undoResult = Mutex<CancelSubmissionResult?>(nil)

        init(backend: MockJMAPBackend, db: AppGroupDatabase, engine: SyncEngine, clock: Clock, mutationId: String) {
            (self.backend, self.db, self.engine, self.clock, self.mutationId) = (backend, db, engine, clock, mutationId)
        }

        func undo() async throws {
            let result = try await engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)
            undoResult.withLock { $0 = result }
        }
    }

    private static func restart(_ backend: MockJMAPBackend, _ db: AppGroupDatabase, _ clock: Clock) async -> SyncEngine {
        SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(now: { clock.now() })
        )
    }

    /// A send queued while offline, ready to be flushed.
    private func queuedSend(_ mode: ComposeSendMode) async throws -> Fixture {
        let clock = Clock()
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let db = try AppGroupDatabase.openInMemory()
        let engine = await Self.restart(backend, db, clock)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // The mock's `/changes` report nothing, so lookups go by Message-ID.
        await backend.setCannotCalculateChanges(["Email/changes", "EmailSubmission/changes"])
        let result = try await engine.submissionManager.send(
            draft: LocalDraftRecord(
                accountId: "acc-test",
                clientId: "draft-1",
                identityId: "id-1",
                subject: "Take it back",
                toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
                bccJson: StorageJSON.encode([EmailAddressValue(email: "hidden@example.com")]),
                bodyMarkdown: "Hello"
            ),
            mode: mode,
            isOffline: true
        )
        guard case .queuedOffline(let mutationId) = result.state else {
            throw SyncEngineError.invalidOperation("Expected a queued send")
        }
        return Fixture(backend: backend, db: db, engine: engine, clock: clock, mutationId: mutationId)
    }

    /// Taps Undo while the send request is on the wire, then lets the request go through or fail.
    private func undoInFlight(_ f: Fixture, failing: Bool = false) async {
        await f.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set", call.arguments["create"] != nil else { return nil }
            try await f.undo()
            if failing { throw URLError(.networkConnectionLost) }
            return nil
        }
    }

    private func draftServerIds(_ db: AppGroupDatabase) async throws -> [String?] {
        try await db.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT serverEmailId FROM local_drafts").map { $0["serverEmailId"] }
        }
    }

    private func submitCreates(_ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.flatMap(\.methodCalls)
            .filter { $0.name == "EmailSubmission/set" && $0.arguments["create"] != nil }
            .count
    }

    @Test("A submission still held by the server is canceled there and the draft restored, even after a restart")
    func pendingSubmissionIsCanceled() async throws {
        let f = try await queuedSend(.undoSend(holdForSeconds: 60))
        defer { Task { await f.backend.teardown() } }

        // The first attempt to cancel on the server gets no answer.
        let cancelFails = Mutex(true)
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set", call.arguments["create"] != nil {
                try await f.undo()
            }
            if call.name == "EmailSubmission/set", call.arguments["update"] != nil, cancelFails.withLock({ $0 }) {
                throw URLError(.networkConnectionLost)
            }
            return nil
        }
        _ = try await f.engine.flushOutbox()
        #expect(f.undoResult.withLock { $0 } == .cancelPending)
        #expect(try await f.engine.unreportedFailures().isEmpty)
        #expect(try await draftServerIds(f.db).count == 1)

        cancelFails.withLock { $0 = false }
        f.clock.advance()
        let relaunched = await Self.restart(f.backend, f.db, f.clock)
        _ = try await relaunched.flushOutbox()

        let email = try #require(await f.backend.emails.values.first)
        #expect(await f.backend.emails.count == 1)
        #expect(email.mailboxIds == ["mb-drafts": true])
        #expect(email.keywords?[EmailKeyword.draft] == true)
        #expect(await f.backend.submissions.isEmpty)
        #expect(await submitCreates(f.backend) == 1)
        #expect(try await draftServerIds(f.db) == [email.id])
        let outcomes = try await relaunched.unreportedFailures()
        #expect(outcomes.map(\.undo) == [.canceled])
        #expect(outcomes.first?.draftId == "draft-1")
        try await relaunched.acknowledgeFailures(ids: outcomes.flatMap(\.ids))
        #expect(try await relaunched.unreportedFailures().isEmpty)
    }

    @Test("A send that is already final is reported as sent, leaving no draft")
    func finalSubmissionIsAlreadySent() async throws {
        let f = try await queuedSend(.immediate)
        defer { Task { await f.backend.teardown() } }

        await undoInFlight(f)
        _ = try await f.engine.flushOutbox()

        #expect(f.undoResult.withLock { $0 } == .cancelPending)
        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.alreadySent])
        #expect(try await draftServerIds(f.db).isEmpty)
        #expect(await f.backend.submissions.count == 1)
    }

    @Test("A send that never arrived is dropped without resending, and its draft kept")
    func unsentIsDropped() async throws {
        let f = try await queuedSend(.immediate)
        defer { Task { await f.backend.teardown() } }

        await undoInFlight(f, failing: true)
        _ = try await f.engine.flushOutbox()
        #expect(try await f.engine.unreportedFailures().isEmpty)

        await f.backend.setCustomMethodHandler(nil)
        for _ in 0..<3 {
            f.clock.advance()
            _ = try await f.engine.flushOutbox()
        }

        #expect(await f.backend.submissions.isEmpty)
        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.canceled])
        // Only the copy uploaded to Drafts.
        let email = try #require(await f.backend.emails.values.first)
        #expect(await f.backend.emails.count == 1)
        #expect(email.mailboxIds == ["mb-drafts": true])
        #expect(try await draftServerIds(f.db) == [email.id])
    }

    @Test("A send the server took despite the lost response is not reported as canceled")
    func committedDespiteLostResponse() async throws {
        let f = try await queuedSend(.immediate)
        defer { Task { await f.backend.teardown() } }

        await undoInFlight(f)
        await f.backend.setCommitThenDropNext(true)
        _ = try await f.engine.flushOutbox()

        await f.backend.setCustomMethodHandler(nil)
        f.clock.advance()
        let relaunched = await Self.restart(f.backend, f.db, f.clock)
        _ = try await relaunched.flushOutbox()

        #expect(try await relaunched.unreportedFailures().map(\.undo) == [.alreadySent])
        #expect(try await draftServerIds(f.db).isEmpty)
        #expect(await submitCreates(f.backend) == 1)
    }

    /// Undoes a send in flight whose first cancel attempt on the server gets no answer.
    private func undoWithLostCancel(_ f: Fixture) async throws {
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set", call.arguments["create"] != nil { try await f.undo() }
            if call.name == "EmailSubmission/set", call.arguments["update"] != nil {
                throw URLError(.networkConnectionLost)
            }
            return nil
        }
        _ = try await f.engine.flushOutbox()
        await f.backend.setCustomMethodHandler(nil)
        f.clock.advance()
    }

    @Test("A submission that disappears without confirming a cancel was not canceled, draft keyword or not")
    func vanishedSubmissionIsNotCanceled() async throws {
        let f = try await queuedSend(.scheduled(sendAt: Date(timeIntervalSince1970: 1_750_003_600)))
        defer { Task { await f.backend.teardown() } }
        try await undoWithLostCancel(f)

        // Delivered: the server drops the submission, and delta sync the local record of it.
        for id in await f.backend.submissions.keys { await f.backend.removeSubmission(id) }
        try await f.db.writer.write { db in try db.execute(sql: "DELETE FROM email_submissions") }
        #expect(await f.backend.emails.values.first?.keywords?[EmailKeyword.draft] == true)
        _ = try await f.engine.flushOutbox()

        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.alreadySent])
        #expect(try await draftServerIds(f.db).isEmpty)
    }

    @Test("A confirmed cancel stays canceled when the move back to Drafts is interrupted")
    func confirmedCancelSurvivesLostRestore() async throws {
        let f = try await queuedSend(.undoSend(holdForSeconds: 60))
        defer { Task { await f.backend.teardown() } }

        let sawCombinedStep2 = Mutex(false)
        await f.backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/set", call.arguments["create"] != nil { try await f.undo() }
            if call.name == "EmailSubmission/set", call.arguments["destroy"] != nil {
                let batch = await backend.recordedRequests.last?.methodCalls.map(\.name) ?? []
                sawCombinedStep2.withLock { $0 = batch.contains("Email/set") }
                // The server destroys the submission, but the rest of the request is lost.
                for id in await backend.submissions.keys { await backend.removeSubmission(id) }
                throw URLError(.networkConnectionLost)
            }
            return nil
        }
        _ = try await f.engine.flushOutbox()
        await f.backend.setCustomMethodHandler(nil)
        f.clock.advance()
        let relaunched = await Self.restart(f.backend, f.db, f.clock)
        _ = try await relaunched.flushOutbox()

        #expect(sawCombinedStep2.withLock { $0 })
        #expect(try await relaunched.unreportedFailures().map(\.undo) == [.canceled])
        let email = try #require(await f.backend.emails.values.first)
        #expect(email.mailboxIds == ["mb-drafts": true])
        #expect(try await draftServerIds(f.db) == [email.id])
    }

    @Test("A submission found already canceled still moves the email back to Drafts")
    func alreadyCanceledSubmissionIsRestored() async throws {
        let f = try await queuedSend(.undoSend(holdForSeconds: 60))
        defer { Task { await f.backend.teardown() } }

        await undoInFlight(f)
        await f.backend.setCommitThenDropNext(true)
        _ = try await f.engine.flushOutbox()
        await f.backend.setCustomMethodHandler(nil)

        let held = try #require(await f.backend.submissions.values.first)
        await f.backend.putSubmission(EmailSubmission(
            id: held.id, identityId: held.identityId, emailId: held.emailId, undoStatus: .canceled
        ))
        f.clock.advance()
        _ = try await f.engine.flushOutbox()

        let email = try #require(await f.backend.emails.values.first)
        #expect(email.mailboxIds == ["mb-drafts": true])
        #expect(email.keywords?[EmailKeyword.draft] == true)
        #expect(await f.backend.submissions.isEmpty)
        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.canceled])
    }

    @Test("A refused cancel is reported once rather than retried forever")
    func refusedCancel() async throws {
        let f = try await queuedSend(.undoSend(holdForSeconds: 60))
        defer { Task { await f.backend.teardown() } }

        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set", call.arguments["create"] != nil { try await f.undo() }
            guard call.name == "EmailSubmission/set", let update = call.arguments["update"]?.objectValue else { return nil }
            return InvocationResponse(
                name: call.name,
                arguments: [
                    "accountId": .string("acc-test"),
                    "oldState": .string("s1"),
                    "newState": .string("s1"),
                    "notUpdated": .object(update.mapValues { _ in .object(["type": .string("forbidden")]) }),
                ],
                callId: call.callId
            )
        }
        _ = try await f.engine.flushOutbox()

        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.cancelFailed])
    }
}
