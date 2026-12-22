import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Outbox offline retries and permanent failures")
struct OutboxOfflineAndFailureTests {
    private final class Clock: Sendable {
        let value = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        func now() -> Date { value.withLock { $0 } }
        func advance(_ seconds: TimeInterval = 600) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private func makeEngine(clock: Clock) async throws -> (MockJMAPBackend, AppGroupDatabase, SyncEngine) {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-1",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: clock.now(),
            subject: "Offline test"
        ))
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: db,
            configuration: SyncEngineConfiguration(now: { clock.now() })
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
            subject: "Sent from a tunnel",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bccJson: StorageJSON.encode([EmailAddressValue(email: "hidden@example.com")]),
            bodyMarkdown: "Hello"
        )
    }

    private func states(_ db: AppGroupDatabase, type: MutationType) async throws -> [String] {
        try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT state FROM pending_mutations WHERE mutationType = ?", arguments: [type.rawValue])
        }
    }

    @Test("Archive and send survive being offline far beyond the retry limit, then happen exactly once")
    func offlineNeverFailsMutations() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }

        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)

        MockURLProtocol.register(host: backend.host) { _ in throw URLError(.notConnectedToInternet) }
        for _ in 0..<30 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }
        #expect(try await states(db, type: .emailPatch) != [PendingMutationState.failed.rawValue])
        #expect(try await states(db, type: .submitEmail) != [PendingMutationState.failed.rawValue])

        _ = await backend.makeClient() // back online
        await backend.clearRecordedRequests()
        for _ in 0..<3 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }

        #expect(try await states(db, type: .emailPatch) == [PendingMutationState.acked.rawValue])
        #expect(try await states(db, type: .submitEmail) == [PendingMutationState.acked.rawValue])
        #expect(await backend.submissions.count == 1)
        #expect(await backend.emails["em-1"]?.mailboxIds?["mb-inbox"] != true)
        let submits = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "EmailSubmission/set" }
        #expect(submits.count == 1)
    }

    @Test("A permanent failure whose refetch fails is reverted by a later flush, and reported once")
    func failedMutationIsRevertedLater() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }

        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)

        let refetchFails = Mutex(true)
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set" {
                return InvocationResponse(
                    name: "Email/set",
                    arguments: [
                        "accountId": .string("acc-test"),
                        "oldState": .string("e1"),
                        "newState": .string("e1"),
                        "notUpdated": .object(["em-1": .object(["type": .string("forbidden")])]),
                    ],
                    callId: call.callId
                )
            }
            if call.name == "Email/get", refetchFails.withLock({ $0 }) {
                throw URLError(.networkConnectionLost)
            }
            return nil
        }

        func isUnread() async throws -> Bool? {
            try await db.reader.read { db in try EmailRecord.fetchOne(accountId: "acc-test", id: "em-1", in: db)?.isUnread }
        }

        _ = try await engine.flushOutbox()
        #expect(try await isUnread() == false)
        let failures = try await engine.unreportedFailures()
        #expect(failures.count == 1)
        try await engine.acknowledgeFailures(ids: failures.flatMap(\.ids))
        #expect(try await engine.unreportedFailures().isEmpty)

        refetchFails.withLock { $0 = false }
        _ = try await engine.flushOutbox()
        #expect(try await isUnread() == true)
    }

    @Test("A send that runs offline waits in needsReconcile without using retries, then goes out once")
    func offlineSendReconcilesLater() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }

        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)

        MockURLProtocol.register(host: backend.host) { _ in throw URLError(.notConnectedToInternet) }
        for _ in 0..<30 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }
        let row = try #require(try await submitRow(db))
        #expect(row.parsedState == .needsReconcile)
        #expect(row.retryCount == 0)
        #expect(try await localDraft(db) != nil)

        _ = await backend.makeClient() // back online
        await backend.clearRecordedRequests()
        for _ in 0..<3 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }

        #expect(try await submitRow(db)?.parsedState == .acked)
        #expect(await backend.submissions.count == 1)
        let submits = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "EmailSubmission/set" }
        #expect(submits.count == 1)
        #expect(try await localDraft(db) == nil)
    }

    enum NoVerdict: CaseIterable {
        case signedOut, captivePortal, requestLimit, setRateLimit
    }

    @Test("Errors that say nothing about the change don't fail it", arguments: NoVerdict.allCases)
    func noVerdictErrorsDoNotFail(_ kind: NoVerdict) async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)

        if kind == .setRateLimit {
            await backend.setCustomMethodHandler { call, _ in
                call.name == "Email/set" ? Self.notUpdated(call, type: "rateLimit") : nil
            }
        } else {
            let (status, body) = switch kind {
            case .signedOut: (401, "")
            case .captivePortal: (200, "<html>Sign in to Wi-Fi</html>")
            default: (400, #"{"type":"urn:ietf:params:jmap:error:limit","limit":"maxConcurrentRequests"}"#)
            }
            MockURLProtocol.register(host: backend.host) { request in
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
        }
        _ = try await engine.flushOutbox()

        #expect(try await states(db, type: .emailPatch) == [PendingMutationState.queued.rawValue])
    }

    @Test("A refetch that is refused is not retried forever")
    func refusedRestoreGivesUp() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        await backend.setCustomMethodHandler { call, _ in
            switch call.name {
            case "Email/set": Self.notUpdated(call, type: "forbidden")
            case "Email/get": Self.refusal(call)
            default: nil
            }
        }

        _ = try await engine.flushOutbox()

        let pending = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE nextAttemptAt IS NOT NULL")
        }
        #expect(pending == 0)
    }

    @Test("A refused send is uploaded to Drafts with Bcc, even with no local draft left", arguments: [false, true])
    func refusedSendIsUploaded(localDraftMissing: Bool) async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        if localDraftMissing {
            try await db.writer.write { db in try db.execute(sql: "DELETE FROM local_drafts") }
        }
        // Refuse the send itself (not by SetError), but accept the later draft upload.
        await backend.setCustomMethodHandler { call, _ in
            let createsSend = call.arguments["create"]?.objectValue?.keys.contains { !$0.contains("draft") } == true
            return createsSend ? Self.refusal(call) : nil
        }

        _ = try await engine.flushOutbox()

        #expect(try await states(db, type: .draftSync) == [PendingMutationState.acked.rawValue])
        let uploaded = await backend.recordedRequests.flatMap(\.methodCalls)
            .compactMap { $0.arguments["create"]?.objectValue?.first { $0.key.contains("draft") }?.value }
        #expect(uploaded.first?["bcc"]?.arrayValue?.count == 1)
        let local = try #require(try await localDraft(db))
        #expect(StorageJSON.parseAddresses(from: local.bccJson).map(\.email) == ["hidden@example.com"])
        let failures = try await engine.unreportedFailures()
        #expect(failures.map(\.isLocalOnly) == [false])
    }

    @Test("Refused content is not uploaded again; the local draft is offered instead")
    func refusedContentKeepsLocalDraft() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set", let key = call.arguments["create"]?.objectValue?.keys.first else {
                return call.name == "EmailSubmission/set" ? Self.refusal(call) : nil
            }
            return InvocationResponse(
                name: "Email/set",
                arguments: ["accountId": .string("acc-test"), "newState": .string("e1"),
                            "notCreated": .object([key: .object(["type": .string("tooLarge")])])],
                callId: call.callId
            )
        }

        _ = try await engine.flushOutbox()

        #expect(try await states(db, type: .draftSync).isEmpty)
        #expect(try await localDraft(db) != nil)
        let failures = try await engine.unreportedFailures()
        #expect(failures.map(\.isLocalOnly) == [true])
    }

    @Test("A refused submission keeps the draft the server already created, without a duplicate")
    func refusedSubmissionDoesNotDuplicate() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        await backend.setCustomMethodHandler { call, _ in
            call.name == "EmailSubmission/set" ? Self.refusal(call) : nil
        }

        _ = try await engine.flushOutbox()

        #expect(try await states(db, type: .submitEmail) == [PendingMutationState.failed.rawValue])
        #expect(try await states(db, type: .draftSync).isEmpty)
        let serverEmailId = try #require(try await localDraft(db)?.serverEmailId)
        #expect(await backend.emails[serverEmailId] != nil)
        #expect(await backend.emails.count == 2) // the seeded mail and one draft
    }

    @Test("A send whose draft upload is refused too is offered as a local draft until resolved")
    func doublyRefusedSendStaysReachable() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        await backend.setCustomMethodHandler { call, _ in
            call.arguments["create"] != nil ? Self.refusal(call, type: "requestTooLarge") : nil
        }

        _ = try await engine.flushOutbox()

        let failures = try await engine.unreportedFailures()
        #expect(failures.map(\.isLocalOnly) == [true])
        #expect(failures.first?.draftId == "draft-1")
        #expect(failures.first?.isUnsentEmail == true)
        #expect(failures.first?.ids.count == 2)
        #expect(try await engine.unreportedFailures() == failures)

        try await db.writer.write { db in try db.execute(sql: "DELETE FROM local_drafts") } // discarded
        #expect(try await engine.unreportedFailures().isEmpty)
    }

    @Test("A send with an uncertain outcome is not given up while lookups fail, and doesn't block the queue")
    func uncertainSendKeepsReconciling() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        await backend.setCustomMethodHandler { call, _ in
            call.name.hasPrefix("EmailSubmission/") ? Self.refusal(call, type: "serverFail") : nil
        }

        for _ in 0..<30 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        _ = try await engine.flushOutbox()

        let row = try #require(try await submitRow(db))
        #expect(row.parsedState == .needsReconcile)
        #expect(row.retryCount > 8)
        #expect(try await states(db, type: .emailPatch) == [PendingMutationState.acked.rawValue])
        #expect(try await engine.unreportedFailures().isEmpty)
    }

    @Test("A send is given up only after a lookup shows it was not submitted")
    func uncertainSendGivenUpAfterReconcile() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        await backend.setCustomMethodHandler { call, _ in
            call.name == "EmailSubmission/set" ? Self.refusal(call, type: "serverFail") : nil
        }

        clock.advance(24 * 60 * 60)
        for _ in 0..<30 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }

        #expect(try await submitRow(db)?.parsedState == .failed)
        let submits = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "EmailSubmission/set" }
        #expect(submits.count == 19) // until the retries had backed off for an hour in all
        #expect(await backend.emails.count == 2) // one server draft, no duplicates
        #expect(try await engine.unreportedFailures().map(\.isLocalOnly) == [false])
    }

    @Test("A server outage does not revert a change until it has gone on for a day, and holds back no other email")
    func serverOutageKeepsChange() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        await backend.putEmail(Email(id: "em-2", threadId: "th-2", mailboxIds: ["mb-inbox": true], keywords: [:], receivedAt: clock.now()))
        _ = try await engine.syncNow()
        await engine.stopBackgroundFetches()
        await backend.setCustomMethodHandler { call, _ in
            call.name == "Email/set" && call.arguments["update"]?.objectValue?["em-1"] != nil
                ? Self.refusal(call, type: "serverFail") : nil
        }

        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        for _ in 0..<60 { // ten hours
            _ = try await engine.flushOutbox()
            clock.advance()
        }
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        _ = try await engine.outbox.markRead(emailIds: ["em-2"], isRead: true)
        _ = try await engine.flushOutbox()
        // Only the later change to the same email waits.
        #expect(try await states(db, type: .emailPatch) == ["queued", "queued", "acked"])
        #expect(try await engine.unreportedFailures().isEmpty)

        clock.advance(15 * 60 * 60)
        _ = try await engine.flushOutbox()
        #expect(try await states(db, type: .emailPatch).first == PendingMutationState.failed.rawValue)
        #expect(try await engine.unreportedFailures().count == 1)
    }

    @Test("A change already old when the server fails gets as long a chance")
    func oldChangeSurvivesShortOutage() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        clock.advance(48 * 60 * 60) // offline
        await backend.setCustomMethodHandler { call, _ in
            call.name == "Email/set" ? Self.refusal(call, type: "serverFail") : nil
        }

        for _ in 0..<12 {
            _ = try await engine.flushOutbox()
            clock.advance()
        }
        #expect(try await states(db, type: .emailPatch) == [PendingMutationState.queued.rawValue])
    }

    @Test("Only the concurrency limits are worth retrying")
    func limitVerdicts() {
        func verdict(_ limit: String, status: Int = 400) -> MutationOutbox.Verdict {
            MutationOutbox.verdict(on: JMAPError.requestProblem(
                JMAPProblemDetails(type: "urn:ietf:params:jmap:error:limit", status: status, limit: limit)
            ))
        }
        #expect(verdict("maxConcurrentRequests") == .unjudged)
        #expect(verdict("maxConcurrentUpload") == .unjudged)
        #expect(verdict("maxCallsInRequest") == .refused)
        #expect(verdict("maxSizeRequest", status: 413) == .refused)
    }

    private func submitRow(_ db: AppGroupDatabase) async throws -> PendingMutationRecord? {
        try await db.reader.read { db in
            try PendingMutationRecord.fetchOne(db, sql: "SELECT * FROM pending_mutations WHERE mutationType = 'submitEmail'")
        }
    }

    private func localDraft(_ db: AppGroupDatabase) async throws -> LocalDraftRecord? {
        try await db.reader.read { db in try LocalDraftRecord.fetchOne(db, sql: "SELECT * FROM local_drafts") }
    }

    private static func refusal(_ call: MethodInvocation, type: String = "forbidden") -> InvocationResponse {
        InvocationResponse(name: "error", arguments: ["type": .string(type)], callId: call.callId)
    }

    private static func notUpdated(_ call: MethodInvocation, type: String) -> InvocationResponse {
        InvocationResponse(
            name: "Email/set",
            arguments: ["accountId": .string("acc-test"), "newState": .string("e1"),
                        "notUpdated": .object(["em-1": .object(["type": .string(type)])])],
            callId: call.callId
        )
    }
}
