import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Undo Send timing")
struct UndoSendTimingTests {
    private final class Clock: Sendable {
        let now = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        func advance(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }
        func read() -> Date { now.withLock { $0 } }
    }

    private final class Flag: Sendable {
        let value = Mutex(false)
        func set() { value.withLock { $0 = true } }
        var isSet: Bool { value.withLock { $0 } }
        func wait() async throws {
            while !isSet { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
        let clock: Clock
    }

    private func makeFixture(maxDelayedSend: Int = 3600) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxDelayedSend(maxDelayedSend)
        await backend.setCannotCalculateChanges(["Email/changes"])
        let database = try AppGroupDatabase.openInMemory()
        let clock = Clock()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: database,
            configuration: SyncEngineConfiguration(undoWindowBufferSeconds: 2, now: { clock.read() })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopBackgroundFetches()
        return Fixture(backend: backend, database: database, engine: engine, clock: clock)
    }

    private let draft = LocalDraftRecord(
        accountId: "acc-test",
        clientId: "draft-1",
        identityId: "id-1",
        subject: "Going out",
        toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
        bodyMarkdown: "Hello"
    )

    enum Route: CaseIterable {
        case direct, offline, retried, localHold, behindAnotherRow
    }

    /// Seconds from the send to when the mail leaves, going by what the app asked for.
    @Test("Every route releases the mail 2s after the Undo offer ends", arguments: Route.allCases)
    func releaseTime(route: Route) async throws {
        let f = try await makeFixture(maxDelayedSend: route == .localHold ? 0 : 3600)
        defer { Task { await f.backend.teardown() } }
        let start = f.clock.read()

        if route == .retried {
            await f.backend.setDropNextBeforeCommit(true)
        }
        if route == .behindAnotherRow {
            // An upload of this draft in doubt, which the send has to wait for.
            try await f.engine.draftSync.saveLocalDraft(draft)
            await f.backend.setCommitThenDropNext(true)
            _ = try await f.engine.draftSync.syncDraftNow(clientId: "draft-1")
        }
        let sent = try await f.engine.submissionManager.send(
            draft: draft, mode: .undoSend(holdForSeconds: 10), isOffline: route == .offline
        )
        #expect(sent.undoWindowExpiresAt == start + 8)

        if route == .localHold {
            let due = try await f.database.reader.read { db in
                try Double.fetchOne(db, sql: "SELECT nextAttemptAt FROM pending_mutations WHERE mutationType = 'submitEmail'")
            }
            #expect(due == (start + 10).timeIntervalSince1970)
            return
        }
        // Three seconds pass before the outbox gets to send it.
        if route == .offline || route == .retried {
            f.clock.advance(3)
            try await f.database.writer.write { db in
                try db.execute(sql: "UPDATE pending_mutations SET nextAttemptAt = NULL")
            }
            _ = try await f.engine.flushOutbox()
            _ = try await f.engine.flushOutbox()
        }
        for _ in 0..<300 where await f.backend.submissions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hold = await f.backend.submissions.values.first?.envelope?.mailFrom.parameters?["HOLDFOR"]
        #expect(hold == (route == .offline || route == .retried ? "7" : "10"))
    }

    @Test("A server with a short delay limit ends the Undo offer with it")
    func shortLimit() async throws {
        let f = try await makeFixture(maxDelayedSend: 5)
        defer { Task { await f.backend.teardown() } }
        let window = Mutex<Date?>(nil)
        let undo = UndoableSend { end in window.withLock { $0 = end } }

        let sent = try await f.engine.submissionManager.send(
            draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo
        )

        #expect(sent.undoWindowExpiresAt == f.clock.read() + 3)
        #expect(window.withLock { $0 } == f.clock.read() + 3)
    }

    @Test("Undo before the send has made its request stops it making one")
    func undoBeforeRequest() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        // An upload under way, which the send waits for.
        try await f.engine.draftSync.saveLocalDraft(draft)
        let uploading = Flag()
        let release = Flag()
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set" {
                uploading.set()
                try await release.wait()
            }
            return nil
        }
        let upload = Task { try? await f.engine.draftSync.syncDraftNow(clientId: "draft-1") }
        try await uploading.wait()
        let undo = UndoableSend()
        let send = Task {
            try await f.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        }
        try await Task.sleep(for: .milliseconds(50))

        // Answered while `send` is still waiting.
        #expect(try await f.engine.submissionManager.undoSend(undo, draft: draft) == .canceledOffline)
        release.set()
        _ = await upload.value
        await #expect(throws: SendUndoneError.self) { _ = try await send.value }
        _ = try await f.engine.flushOutbox()

        #expect(await f.backend.submissions.isEmpty)
    }

    @Test("Undo cancels a send whose answer is stalled, without waiting for it")
    func undoWhileStalled() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let accepted = Flag()
        let release = Flag()
        await f.backend.setResponseGate { request in
            if request.methodCalls.contains(where: { $0.name == "EmailSubmission/set" && $0.arguments["create"] != nil }) {
                accepted.set()
                try await release.wait()
            }
        }
        let undo = UndoableSend()
        let send = Task {
            try await f.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        }
        try await accepted.wait()

        #expect(try await f.engine.submissionManager.undoSend(undo, draft: draft) == .cancelPending)
        for _ in 0..<500 where await !f.backend.submissions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Canceled while the request is still unanswered.
        #expect(!release.isSet)
        #expect(await f.backend.submissions.values.allSatisfy { $0.undoStatus == .canceled })
        release.set()
        _ = try await send.value
        _ = try await f.engine.flushOutbox()

        #expect(await f.backend.emails.values.map(\.mailboxIds) == [["mb-drafts": true]])
        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.canceled])
        let drafts = try await f.database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_drafts")
        }
        #expect(drafts == 1)
    }

    @Test("A cancel the server can't be reached for is tried again")
    func cancelRetried() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        _ = try await f.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        await f.backend.setDropNextBeforeCommit(true)

        #expect(try await f.engine.submissionManager.undoSend(undo, draft: draft) == .cancelPending)
        _ = try await f.engine.flushOutbox()

        #expect(await f.backend.submissions.values.allSatisfy { $0.undoStatus == .canceled })
    }
}

/// The `submitEmail` row decides what an undo does.
@Suite("Undo Send and the outbox row")
struct UndoSendRowTests {
    private final class Flag: Sendable {
        let value = Mutex(false)
        func set() { value.withLock { $0 = true } }
        var isSet: Bool { value.withLock { $0 } }
        func wait() async throws {
            while !isSet { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
    }

    private func makeFixture() async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setCannotCalculateChanges(["Email/changes"])
        let database = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: database)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopBackgroundFetches()
        return Fixture(backend: backend, database: database, engine: engine)
    }

    private let draft = LocalDraftRecord(
        accountId: "acc-test",
        clientId: "draft-1",
        identityId: "id-1",
        subject: "Going out",
        toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
        bccJson: StorageJSON.encode([EmailAddressValue(email: "hidden@example.com")]),
        bodyMarkdown: "Hello"
    )

    private func storedDraft(_ f: Fixture) async throws -> LocalDraftRecord? {
        try await f.database.reader.read { db in try LocalDraftRecord.fetchOne(db, sql: "SELECT * FROM local_drafts") }
    }

    private func expectCompleteDraft(_ f: Fixture, _ comment: Comment) async throws {
        let stored = try #require(try await storedDraft(f), comment)
        #expect(stored.clientId == draft.clientId, comment)
        #expect(stored.bccJson == draft.bccJson, comment)
        #expect(stored.bodyMarkdown.contains("Hello"), comment)
    }

    private func sends(_ backend: MockJMAPBackend) async -> Int {
        await backend.submissions.values.filter { $0.undoStatus != .canceled }.count
    }

    /// Flushes until nothing is left for the outbox to find out.
    private func settle(_ f: Fixture) async throws {
        for _ in 0..<300 {
            try await f.database.writer.write { db in try db.execute(sql: "UPDATE pending_mutations SET nextAttemptAt = NULL") }
            _ = try await f.engine.flushOutbox()
            let unresolved = try await f.database.reader.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE mutationType != 'draftSync' AND state IN ('queued', 'inFlight', 'needsReconcile')") ?? 0
            }
            if unresolved == 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The outbox did not settle")
    }

    enum Step: CaseIterable {
        case beforeSend, queued, requestInFlight, answerStalled, accepted, released
    }

    @Test("Undo at each step ends with the mail either sent or undone", arguments: Step.allCases, [false, true])
    func undoAtEachStep(step: Step, byOutbox: Bool) async throws {
        // Only the outbox's route has a queued row to tap at.
        guard byOutbox || step != .queued else { return }
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        let outcome = Mutex<CancelSubmissionResult?>(nil)
        let tap: @Sendable () async throws -> Void = {
            // As Compose does, which leaves what is pending to the banner.
            let hold = OutcomeHold(on: f.engine.outbox)
            let result = try await f.engine.submissionManager.undoSend(undo, draft: draft, hold: hold)
            if result != .cancelPending { try await hold.callerHasTold() }
            outcome.withLock { $0 = result }
        }
        let isSubmit: @Sendable ([MethodInvocation]) -> Bool = { calls in
            calls.contains { $0.name == "EmailSubmission/set" && $0.arguments["create"] != nil }
        }
        if step == .requestInFlight {
            await f.backend.setCustomMethodHandler { call, _ in
                if isSubmit([call]), outcome.withLock({ $0 }) == nil { try await tap() }
                return nil
            }
        }
        let release = Flag()
        let arrived = Flag()
        if step == .answerStalled {
            await f.backend.setResponseGate { request in
                if isSubmit(request.methodCalls) {
                    arrived.set()
                    try await release.wait()
                }
            }
        }
        if step == .beforeSend { try await tap() }

        let send = Task {
            _ = try? await f.engine.submissionManager.send(
                draft: draft, mode: .undoSend(holdForSeconds: 10), isOffline: byOutbox, undo: undo
            )
            if byOutbox {
                if step == .queued { try await tap() }
                _ = try await f.engine.flushOutbox()
            }
        }
        if step == .answerStalled {
            try await arrived.wait()
            try await tap()
            release.set()
        }
        try await send.value
        if step == .released {
            await f.backend.setCannotUnsend(Set(await f.backend.submissions.keys))
        }
        if step == .accepted || step == .released { try await tap() }
        try await settle(f)

        let result = try #require(outcome.withLock { $0 })
        let told = try await f.engine.unreportedFailures().compactMap(\.undo)
        let comment: Comment = "\(step), outbox: \(byOutbox), returned \(result), told \(told)"
        if step == .released {
            #expect(await sends(f.backend) == 1, comment)
            #expect(result == .alreadySent, comment)
        } else {
            #expect(await sends(f.backend) == 0, comment)
            switch result {
            case .canceled, .canceledOffline: #expect(told.isEmpty, comment)
            case .cancelPending: #expect(told == [.canceled], comment)
            default: Issue.record(comment)
            }
            try await expectCompleteDraft(f, comment)
        }
    }

    @Test("A send the outbox made can still be undone after a delta sync")
    func undoAfterPruning() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        _ = try await f.engine.submissionManager.send(
            draft: draft, mode: .undoSend(holdForSeconds: 10), isOffline: true, undo: undo
        )
        _ = try await f.engine.flushOutbox()
        _ = try await f.engine.syncNow()
        _ = try await f.engine.syncNow()

        _ = try await f.engine.submissionManager.undoSend(undo, draft: draft)
        try await settle(f)

        #expect(await sends(f.backend) == 0)
    }

    @Test("Undo after the send's local write failed stops it for good")
    func undoAfterFailedWrite() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        try await f.database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER full BEFORE INSERT ON email_submissions BEGIN SELECT RAISE(ABORT, 'full'); END")
        }
        let undo = UndoableSend()
        _ = try await f.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        try await f.database.writer.write { db in try db.execute(sql: "DROP TRIGGER full") }

        _ = try await f.engine.submissionManager.undoSend(undo, draft: draft)
        try await settle(f)
        try await settle(f)

        #expect(await sends(f.backend) == 0)
        #expect(await f.backend.emails.values.map(\.mailboxIds) == [["mb-drafts": true]])
        try await expectCompleteDraft(f, "after a failed write")
    }

    @Test("A cancel confirmed later gives the whole draft back")
    func lateCancelRestoresDraft() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        _ = try await f.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        #expect(try await storedDraft(f) == nil)
        await f.backend.setDropNextBeforeCommit(true)

        #expect(try await f.engine.submissionManager.undoSend(undo, draft: draft) == .cancelPending)
        try await settle(f)

        try await expectCompleteDraft(f, "canceled later")
        #expect(try await storedDraft(f)?.fromEmail?.isEmpty == false)
        #expect(try await f.engine.unreportedFailures().map(\.draftId) == [draft.clientId])
    }

    @Test("A send refused after Undo is reported as canceled, with its draft to be uploaded")
    func refusedAfterUndo() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        let refused = Flag()
        await f.backend.setCustomMethodHandler { call, _ in
            // The server can't submit what it didn't create.
            if call.name == "EmailSubmission/set", call.arguments["create"] != nil {
                return InvocationResponse(name: "error", arguments: ["type": .string("invalidResultReference")], callId: call.callId)
            }
            guard call.name == "Email/set", let key = call.arguments["create"]?.objectValue?.keys.first,
                  !refused.isSet
            else { return nil }
            refused.set()
            _ = try await f.engine.submissionManager.undoSend(undo, draft: draft)
            return InvocationResponse(
                name: "Email/set",
                arguments: [
                    "accountId": .string("acc-test"), "newState": .string("e1"),
                    "notCreated": .object([key: .object(["type": .string("overQuota")])]),
                ],
                callId: call.callId
            )
        }
        await #expect(throws: (any Error).self) {
            _ = try await f.engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        }

        try await expectCompleteDraft(f, "refused")
        let owed = try await f.database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE mutationType = 'draftSync' AND state = 'queued'")
        }
        #expect(owed == 1)
        try await settle(f)
        #expect(await sends(f.backend) == 0)
    }

    @Test("A send canceled while its request timed out stays canceled")
    func timeoutAfterCancel() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        let arrived = Flag()
        let release = Flag()
        await f.backend.setResponseGate { request in
            if request.methodCalls.contains(where: { $0.name == "EmailSubmission/set" && $0.arguments["create"] != nil }) {
                arrived.set()
                try await release.wait()
                throw URLError(.timedOut)
            }
        }
        _ = try await f.engine.submissionManager.send(
            draft: draft, mode: .undoSend(holdForSeconds: 10), isOffline: true, undo: undo
        )
        let flush = Task { try await f.engine.flushOutbox() }
        try await arrived.wait()
        _ = try await f.engine.submissionManager.undoSend(undo, draft: draft)
        // The lookup for the unanswered send cancels it on the server.
        for _ in 0..<500 {
            let state = try await f.database.reader.read { db in
                try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE mutationType = 'submitEmail'")
            }
            if state == "failed" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        release.set()
        _ = try await flush.value
        try await settle(f)

        #expect(await sends(f.backend) == 0)
        #expect(try await f.engine.unreportedFailures().compactMap(\.undo) == [.canceled])
        try await expectCompleteDraft(f, "canceled during a timeout")
    }

    @Test("Undo after a send created its email but got no verdict still cancels a sent request")
    func undoAfterCreatedButUncertain() async throws {
        let f = try await makeFixture()
        defer { Task { await f.backend.teardown() } }
        let undo = UndoableSend()
        await f.backend.setCustomMethodHandler { call, _ in
            guard call.name == "EmailSubmission/set", call.arguments["create"] != nil else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("serverFail")], callId: call.callId)
        }
        // Holds the row where Undo can still find it in flight, after the created email is recorded.
        try await f.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER stay BEFORE UPDATE ON pending_mutations WHEN NEW.state = 'needsReconcile'
                BEGIN SELECT RAISE(ABORT, 'stay'); END
                """)
        }
        _ = try await f.engine.submissionManager.send(
            draft: draft, mode: .undoSend(holdForSeconds: 10), isOffline: true, undo: undo
        )
        _ = try await f.engine.flushOutbox()

        let result = try await f.engine.submissionManager.undoSend(undo, draft: draft)
        #expect(result == .cancelPending)
        try await f.database.writer.write { db in try db.execute(sql: "DROP TRIGGER stay") }
        await f.backend.setCustomMethodHandler(nil)
        try await settle(f)

        #expect(await sends(f.backend) == 0)
        #expect(try await f.engine.unreportedFailures().compactMap(\.undo) == [.canceled])
        try await expectCompleteDraft(f, "uncertain after create")
    }
}
