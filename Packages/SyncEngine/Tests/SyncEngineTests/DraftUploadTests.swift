import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Draft uploads")
struct DraftUploadTests {
    private final class Gate: Sendable {
        let isOpen = Mutex(false)
        let arrivals = Mutex(0)
        func open() { isOpen.withLock { $0 = true } }
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
    }

    private func makeFixture(idleDelay: TimeInterval = 10) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        // The mock keeps no change log, so lookups go by Message-ID query.
        await backend.setCannotCalculateChanges(["Email/changes"])
        let database = try AppGroupDatabase.openInMemory()
        let engine = await makeEngine(backend, database, idleDelay: idleDelay)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopBackgroundFetches()
        await backend.clearRecordedRequests()
        return Fixture(backend: backend, database: database, engine: engine)
    }

    /// Also stands for the next launch: a new engine on the same database.
    private func makeEngine(
        _ backend: MockJMAPBackend,
        _ database: AppGroupDatabase,
        idleDelay: TimeInterval = 10
    ) async -> SyncEngine {
        SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: database,
            configuration: SyncEngineConfiguration(
                draftAutoSaveDebounce: 0.05,
                draftRemoteSyncIdleDelay: idleDelay,
                outboxBaseRetryDelay: 0.05
            )
        )
    }

    private func draft(_ body: String) -> LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-1",
            identityId: "id-1",
            subject: "Going out",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: body
        )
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

    /// The bodies of what the server holds in Drafts.
    private func serverDrafts(_ backend: MockJMAPBackend) async -> [String] {
        await backend.emails.values
            .filter { $0.keywords?["$draft"] == true }
            .compactMap { $0.bodyValues?["text"]?.value }
    }

    private func uploadRows(_ database: AppGroupDatabase) async throws -> [String] {
        try await database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT state FROM pending_mutations WHERE mutationType = 'draftSync' ORDER BY rowid")
        }
    }

    private func requests(_ method: String, _ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == method }.count
    }

    private func makeDue(_ database: AppGroupDatabase) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE pending_mutations SET nextAttemptAt = NULL")
        }
    }

    @Test("An upload left waiting does not run over a newer one", arguments: [false, true])
    func olderWaitingRow(reachedServer: Bool) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("First"))
        if reachedServer {
            await fixture.backend.setCommitThenDropNext(true)
        } else {
            await fixture.backend.setDropNextBeforeCommit(true)
        }
        #expect(try await drafts.syncDraftNow(clientId: "draft-1") == nil)
        #expect(try await uploadRows(fixture.database) == [PendingMutationState.needsReconcile.rawValue])

        try await drafts.saveLocalDraft(draft("Latest"))
        _ = try await drafts.syncDraftNow(clientId: "draft-1")
        try await makeDue(fixture.database)
        _ = try await fixture.engine.flushOutbox()
        _ = try await fixture.engine.flushOutbox()

        #expect(await serverDrafts(fixture.backend) == ["Latest"])
        #expect(try await uploadRows(fixture.database) == [PendingMutationState.acked.rawValue])
    }

    @Test(
        "An old copy sent from another device is kept, on the server and on this phone",
        arguments: ["upload", "send", "queued send", "send with a stale snapshot"]
    )
    func sentCopySurvives(by route: String) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("First"))
        let firstId = try #require(try await drafts.syncDraftNow(clientId: "draft-1"))
        await fixture.backend.refile(firstId, to: ["mb-sent"])
        try await storeSent(firstId, in: fixture.database)

        var sent = draft("Latest")
        if route == "upload" || route == "send with a stale snapshot" {
            try await drafts.saveLocalDraft(sent)
            _ = try await drafts.syncDraftNow(clientId: "draft-1")
        }
        if route != "upload" {
            if route == "send with a stale snapshot" { sent.serverEmailId = firstId }
            _ = try await fixture.engine.submissionManager.send(
                draft: sent, mode: .immediate, isOffline: route == "queued send"
            )
        }
        _ = try await fixture.engine.flushOutbox()

        #expect(await fixture.backend.emails[firstId]?.mailboxIds == ["mb-sent": true])
        #expect(try await waitUntil { await fixture.backend.emails.count == 2 })
        let stored = try await fixture.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: firstId, in: db)
        }
        #expect(stored != nil)
    }

    private func storeSent(_ id: String, in database: AppGroupDatabase) async throws {
        try await database.writer.write { db in
            let email = EmailRecord(
                accountId: "acc-test", id: id, threadId: "th-\(id)", receivedAt: 1, sentAt: 1,
                subject: "Going out", fromJson: "[]", toJson: "[]", ccJson: "[]", bccJson: "[]",
                preview: "First", size: 1, keywordsJson: "{}",
                mailboxIdsJson: StorageJSON.encode(["mb-sent": true])
            )
            try email.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true)
        }
    }

    /// The server copies queued for removal.
    private func removals(_ database: AppGroupDatabase) async throws -> [String] {
        try await database.reader.read { db in
            try String.fetchAll(db, sql: """
                SELECT value FROM pending_mutations, json_each(payloadJson, '$.emailIds')
                WHERE mutationType = 'emailDestroy' ORDER BY pending_mutations.rowid
                """)
        }
    }

    private func uploaded(_ body: String, _ fixture: Fixture) async throws -> String {
        try await fixture.engine.draftSync.saveLocalDraft(draft(body))
        return try #require(try await fixture.engine.draftSync.syncDraftNow(clientId: "draft-1"))
    }

    @Test("A send is one request, and the old copy is checked and removed after it")
    func oldCopyRemovedAfterSend() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let first = try await uploaded("First", fixture)
        await fixture.backend.clearRecordedRequests()

        _ = try await fixture.engine.submissionManager.send(draft: draft("Latest"), mode: .immediate)

        #expect(await fixture.backend.recordedRequests.first?.methodCalls.map(\.name) == ["Email/set", "EmailSubmission/set"])
        let create = await fixture.backend.recordedRequests.first?.methodCalls.first
        #expect(create?.arguments["destroy"] == nil)
        #expect(try await removals(fixture.database) == [first])
        #expect(try await waitUntil { await fixture.backend.emails[first] == nil })
        #expect(await serverDrafts(fixture.backend).isEmpty)
    }

    @Test("A check of the old copy that fails does not touch the send", arguments: [false, true])
    func failingCheckAfterSend(isOffline: Bool) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        _ = try await uploaded("First", fixture)
        await fixture.backend.setCustomMethodHandler { call, _ in
            call.name == "Email/get"
                ? InvocationResponse(name: "error", arguments: ["type": .string("forbidden")], callId: call.callId)
                : nil
        }

        _ = try await fixture.engine.submissionManager.send(draft: draft("Latest"), mode: .immediate, isOffline: isOffline)
        _ = try await fixture.engine.flushOutbox()

        #expect(await fixture.backend.submissions.count == 1)
        let sendState = try await fixture.database.reader.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE mutationType = 'submitEmail'")
        }
        #expect(sendState == PendingMutationState.acked.rawValue)
    }

    @Test("A create the server refuses leaves the old copy", arguments: ["upload", "send", "queued send"])
    func refusedCreate(by route: String) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let first = try await uploaded("First", fixture)
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set", let key = call.arguments["create"]?.objectValue?.keys.first
            else { return nil }
            return InvocationResponse(
                name: "Email/set",
                arguments: [
                    "accountId": .string("acc-test"),
                    "newState": .string("e-refused"),
                    "notCreated": .object([key: .object(["type": .string("tooLarge")])]),
                ],
                callId: call.callId
            )
        }

        if route == "upload" {
            try await fixture.engine.draftSync.saveLocalDraft(draft("Latest"))
            _ = try? await fixture.engine.draftSync.syncDraftNow(clientId: "draft-1")
        } else {
            _ = try? await fixture.engine.submissionManager.send(
                draft: draft("Latest"), mode: .immediate, isOffline: route == "queued send"
            )
        }
        _ = try await fixture.engine.flushOutbox()

        #expect(await fixture.backend.emails[first] != nil)
        #expect(try await removals(fixture.database).isEmpty)
    }

    @Test("Several uploads in a row remove each replaced copy once")
    func uploadsInARow() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let first = try await uploaded("First", fixture)
        let second = try await uploaded("Second", fixture)
        _ = try await uploaded("Third", fixture)

        #expect(try await removals(fixture.database) == [first, second])
        #expect(try await waitUntil { await serverDrafts(fixture.backend) == ["Third"] })
    }

    @Test("A send whose reply is lost queues the old copy's removal once")
    func lostReplyToSend() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let first = try await uploaded("First", fixture)
        await fixture.backend.setCommitThenDropNext(true)

        _ = try await fixture.engine.submissionManager.send(draft: draft("Latest"), mode: .immediate)
        try await makeDue(fixture.database)
        _ = try await fixture.engine.flushOutbox()
        _ = try await fixture.engine.flushOutbox()

        #expect(try await removals(fixture.database) == [first])
        #expect(try await waitUntil { await fixture.backend.emails.count == 1 })
        #expect(await serverDrafts(fixture.backend).isEmpty)
    }

    @Test("An undone send leaves the draft on the server once, and complete", arguments: [false, true])
    func undoAfterOldCopyQueued(hasBcc: Bool) async throws {
        let fixture = try await makeFixture(idleDelay: 0)
        defer { Task { await fixture.backend.teardown() } }
        let first = try await uploaded("First", fixture)
        var latest = draft("Latest")
        if hasBcc {
            latest.bccJson = StorageJSON.encode([EmailAddressValue(email: "bcc@example.com")])
        }

        let undo = UndoableSend()
        _ = try await fixture.engine.submissionManager.send(draft: latest, mode: .undoSend(holdForSeconds: 30), undo: undo)
        #expect(try await removals(fixture.database) == [first])
        _ = try await fixture.engine.submissionManager.undoSend(undo, draft: latest)
        _ = try await fixture.engine.flushOutbox()
        _ = try await fixture.engine.flushOutbox()

        #expect(try await waitUntil { await serverDrafts(fixture.backend) == ["Latest"] })
        #expect(try await waitUntil { await fixture.backend.emails.count == 1 })
        let stored = try await fixture.engine.draftSync.fetchLocalDraft(clientId: "draft-1")
        #expect(stored?.bodyMarkdown == "Latest")
        #expect(StorageJSON.parseAddresses(from: stored?.bccJson ?? "[]").map(\.email) == (hasBcc ? ["bcc@example.com"] : []))
    }

    @Test("A save during an upload is uploaded after it")
    func saveDuringUpload() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("First"))
        let gate = await hold("Email/set", on: fixture.backend)
        let first = Task { try await drafts.syncDraftNow(clientId: "draft-1") }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        try await drafts.saveLocalDraft(draft("Latest"))
        let second = Task { try await drafts.syncDraftNow(clientId: "draft-1") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.arrivals.withLock { $0 } == 1)
        gate.open()
        _ = try await first.value
        _ = try await second.value

        #expect(await serverDrafts(fixture.backend) == ["Latest"])
        // Two creates, then the removal of the first copy.
        #expect(await requests("Email/set", fixture.backend) == 3)
    }

    @Test("A send waits for the upload under way and leaves no draft behind")
    func sendDuringUpload() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await fixture.engine.draftSync.saveLocalDraft(draft("Hello"))
        let gate = await hold("Email/set", on: fixture.backend)
        let upload = Task { try await fixture.engine.draftSync.syncDraftNow(clientId: "draft-1") }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        let send = Task { try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .immediate) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await requests("EmailSubmission/set", fixture.backend) == 0)
        gate.open()
        _ = try await send.value
        _ = try await upload.value

        #expect(await fixture.backend.submissions.count == 1)
        #expect(try await waitUntil { await serverDrafts(fixture.backend).isEmpty })
        #expect(await fixture.backend.emails.count == 1)
    }

    @Test("A send supersedes a queued upload")
    func sendWithQueuedUpload() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await fixture.engine.draftSync.saveLocalDraft(draft("Hello"))
        #expect(try await uploadRows(fixture.database) == [PendingMutationState.queued.rawValue])

        _ = try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .immediate)
        _ = try await fixture.engine.flushOutbox()

        #expect(try await uploadRows(fixture.database).isEmpty)
        #expect(await fixture.backend.submissions.count == 1)
        #expect(await serverDrafts(fixture.backend).isEmpty)
        #expect(await fixture.backend.emails.count == 1)
    }

    /// Leaves the draft's upload in doubt.
    private func loseAnUpload(_ fixture: Fixture, reachedServer: Bool = true) async throws {
        try await fixture.engine.draftSync.saveLocalDraft(draft("Hello"))
        if reachedServer {
            await fixture.backend.setCommitThenDropNext(true)
        } else {
            await fixture.backend.setDropNextBeforeCommit(true)
        }
        _ = try await fixture.engine.draftSync.syncDraftNow(clientId: "draft-1")
        await fixture.backend.clearRecordedRequests()
    }

    @Test("A send goes after an upload in doubt, at once and with no upload of its own", arguments: [false, true])
    func sendBehindUploadInDoubt(reachedServer: Bool) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await loseAnUpload(fixture, reachedServer: reachedServer)

        let sent = try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .immediate)
        guard case .queuedOffline = sent.state else {
            Issue.record("Expected the send to take its turn in the outbox")
            return
        }

        #expect(try await waitUntil { await fixture.backend.submissions.count == 1 })
        #expect(try await waitUntil { await serverDrafts(fixture.backend).isEmpty })
        // At most the send's create, and the removal of what the upload left.
        #expect(await requests("Email/set", fixture.backend) == (reachedServer ? 2 : 1))
        #expect(await fixture.backend.emails.count == 1)
    }

    @Test("A send that waits its turn returns at once, so Undo can stop it")
    func undoOfSendWaitingItsTurn() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await loseAnUpload(fixture)
        try await makeDue(fixture.database)
        let gate = await hold("Email/query", on: fixture.backend)
        defer { gate.open() }

        let sent = Mutex<SendSubmissionResult.DeliveryState?>(nil)
        let send = Task {
            let result = try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .undoSend(holdForSeconds: 10))
            sent.withLock { $0 = result.state }
        }
        let returned = try await waitUntil { sent.withLock { $0 } != nil }
        #expect(returned)
        if !returned { gate.open() }
        try await send.value
        guard case .queuedOffline(let mutationId) = sent.withLock({ $0 }) else {
            Issue.record("Expected the send to take its turn in the outbox")
            return
        }
        _ = try await fixture.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)
        gate.open()
        _ = try await fixture.engine.flushOutbox()
        await fixture.engine.outbox.waitForFlush()

        #expect(await fixture.backend.submissions.isEmpty)
    }

    @Test("A send that waited its turn is held as long as a direct one")
    func holdOfSendWaitingItsTurn() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await loseAnUpload(fixture)

        let begun = ContinuousClock.now
        _ = try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .undoSend(holdForSeconds: 10))

        #expect(try await waitUntil { await fixture.backend.submissions.count == 1 })
        let held = await fixture.backend.submissions.values.first?.envelope?.mailFrom.parameters?["HOLDFOR"]
        // Less the time it really waited.
        let waited = Int((ContinuousClock.now - begun).components.seconds)
        let seconds = try #require(Int((held ?? "") ?? ""))
        #expect((10 - waited...10).contains(seconds))
    }

    @Test("A draft discarded while its upload is being looked up leaves no copy")
    func discardDuringLookup() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await loseAnUpload(fixture)
        try await makeDue(fixture.database)
        let gate = await hold("Email/query", on: fixture.backend)
        let flush = Task { try await fixture.engine.flushOutbox() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        try await fixture.engine.draftSync.discardDraft(clientId: "draft-1")
        gate.open()
        _ = try await flush.value

        // In that same flush, not left for a later one to find.
        #expect(await serverDrafts(fixture.backend).isEmpty)
        #expect(try await uploadRows(fixture.database).isEmpty)
    }

    @Test("A discarded draft's copy stays owed until its removal is queued")
    func discardWhoseRemovalFails() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await fixture.engine.draftSync.saveLocalDraft(draft("Hello"))
        let isOpen = Mutex(false)
        let arrived = Mutex(false)
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set" else { return nil }
            if call.arguments["create"] == nil { throw URLError(.timedOut) }
            arrived.withLock { $0 = true }
            while !isOpen.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
        let upload = Task { try? await fixture.engine.draftSync.syncDraftNow(clientId: "draft-1") }
        #expect(try await waitUntil { arrived.withLock { $0 } })
        try await fixture.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER no_destroy BEFORE INSERT ON pending_mutations WHEN NEW.mutationType = 'emailDestroy'
                BEGIN SELECT RAISE(ABORT, 'full'); END
                """)
        }
        let retire = Task { await fixture.engine.draftSync.retireDraftAndAwaitInFlightSync(clientId: "draft-1") }
        try await Task.sleep(for: .milliseconds(100))
        isOpen.withLock { $0 = true }
        await retire.value
        _ = await upload.value
        #expect(try await uploadRows(fixture.database) == [PendingMutationState.needsReconcile.rawValue])

        try await fixture.database.writer.write { db in try db.execute(sql: "DROP TRIGGER no_destroy") }
        await fixture.backend.setCustomMethodHandler(nil)
        try await makeDue(fixture.database)
        _ = try await fixture.engine.flushOutbox()

        #expect(await serverDrafts(fixture.backend).isEmpty)
    }

    @Test("A row queued again keeps nothing of the last attempt")
    func requeuedRowIsFresh() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("First"))
        let gate = await hold("Email/set", on: fixture.backend)
        let first = Task { try await drafts.syncDraftNow(clientId: "draft-1") }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        try await drafts.saveLocalDraft(draft("Latest"))
        gate.open()
        _ = try await first.value

        let row = try #require(try await fixture.database.reader.read { db in
            try PendingMutationRecord.fetchOne(db, sql: "SELECT * FROM pending_mutations WHERE mutationType = 'draftSync'")
        })
        let payload = try #require(StorageJSON.decode(DraftSyncPayload.self, from: row.payloadJson))
        #expect(row.parsedState == .queued)
        #expect(row.messageIdHeader == nil && row.preRequestState == nil && row.attemptId == nil)
        #expect(payload.messageIdHeader == nil && payload.creationId == nil && payload.sentRevision == nil)

        // So an attempt that fails before it is recorded isn't taken for one that was overtaken.
        try await fixture.database.writer.write { db in try db.execute(sql: "DELETE FROM mailboxes WHERE role = 'drafts'") }
        try await makeDue(fixture.database)
        _ = try await fixture.engine.flushOutbox()
        #expect(try await uploadRows(fixture.database) == [PendingMutationState.failed.rawValue])
    }

    @Test("A send waits until a refused upload's outcome is stored")
    func sendDuringRefusedUpload() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await fixture.engine.draftSync.saveLocalDraft(draft("Hello"))
        let gate = Gate()
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set",
                  let key = call.arguments["create"]?.objectValue?.keys.first, key.contains("draft")
            else { return nil }
            gate.arrivals.withLock { $0 += 1 }
            while !gate.isOpen.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return InvocationResponse(
                name: "Email/set",
                arguments: [
                    "accountId": .string("acc-test"), "newState": .string("e1"),
                    "notCreated": .object([key: .object(["type": .string("tooLarge")])]),
                ],
                callId: call.callId
            )
        }
        let upload = Task { try? await fixture.engine.draftSync.syncDraftNow(clientId: "draft-1") }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        let send = Task { try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .immediate) }
        try await Task.sleep(for: .milliseconds(100))
        gate.open()
        let sent = try await send.value
        _ = await upload.value

        guard case .submittedOnline = sent.state else {
            Issue.record("Nothing was left to wait behind")
            return
        }
        #expect(gate.arrivals.withLock { $0 } == 1)
    }

    @Test("Undoing a queued send owes the draft an upload again, and a copy of it takes that over")
    func undoOfQueuedSend() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await loseAnUpload(fixture)
        let sent = try await fixture.engine.submissionManager.send(draft: draft("Hello"), mode: .immediate, isOffline: true)
        guard case .queuedOffline(let mutationId) = sent.state else {
            Issue.record("Expected a queued send")
            return
        }
        try await fixture.database.writer.write { db in
            try db.execute(sql: "DELETE FROM pending_mutations WHERE mutationType = 'draftSync'")
        }

        _ = try await fixture.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)

        #expect(try await uploadRows(fixture.database) == [PendingMutationState.queued.rawValue])
    }

    @Test("A copy replacing a draft takes over its upload in doubt")
    func replacingDraftInDoubt() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await loseAnUpload(fixture)

        var copy = draft("Hello")
        copy.clientId = "draft-2"
        try await fixture.engine.draftSync.saveLocalDraft(copy, replacing: "draft-1")
        _ = try await fixture.engine.draftSync.syncDraftNow(clientId: "draft-2")

        #expect(await serverDrafts(fixture.backend) == ["Hello"])
        // Removed once, by way of the copy's upload.
        let removals = try await fixture.database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE mutationType = 'emailDestroy'")
        }
        #expect(removals == 1)
    }

    @Test("An old failure isn't thrown again once a newer upload's row has been pruned")
    func prunedRowAfterFailure() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("Hello"))
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set" else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("forbidden")], callId: call.callId)
        }
        await #expect(throws: (any Error).self) { try await drafts.syncDraftNow(clientId: "draft-1") }
        await fixture.backend.setCustomMethodHandler(nil)
        try await drafts.saveLocalDraft(draft("Better"))
        _ = try await drafts.syncDraftNow(clientId: "draft-1")
        try await fixture.database.writer.write { db in
            try db.execute(sql: "DELETE FROM pending_mutations WHERE state = 'acked'")
        }

        let serverId = try await drafts.syncDraftNow(clientId: "draft-1")

        #expect(serverId != nil)
    }

    @Test("An upload's failure is no longer reported once a newer one succeeds")
    func failureClearedBySuccess() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("Hello"))
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set" else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("forbidden")], callId: call.callId)
        }
        await #expect(throws: (any Error).self) { try await drafts.syncDraftNow(clientId: "draft-1") }
        #expect(try await fixture.engine.unreportedFailures().count == 1)

        await fixture.backend.setCustomMethodHandler(nil)
        try await drafts.saveLocalDraft(draft("Better"))
        _ = try await drafts.syncDraftNow(clientId: "draft-1")

        #expect(try await fixture.engine.unreportedFailures().isEmpty)
    }

    @Test("A draft not uploaded before the app was killed is uploaded once at the next launch")
    func relaunch() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        try await fixture.engine.draftSync.saveLocalDraft(draft("Hello"))
        await fixture.engine.draftSync.cancelAllPendingTimers()
        // Time passes.
        try await makeDue(fixture.database)

        let next = await makeEngine(fixture.backend, fixture.database)
        _ = try await next.flushOutbox()
        _ = try await next.flushOutbox()

        #expect(await serverDrafts(fixture.backend) == ["Hello"])
        #expect(await requests("Email/set", fixture.backend) == 1)
    }

    @Test("Discarding stops every upload", arguments: [false, true])
    func discard(duringUpload: Bool) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("Hello"))
        let gate = await hold("Email/set", on: fixture.backend)
        if duringUpload {
            let upload = Task { try await drafts.syncDraftNow(clientId: "draft-1") }
            #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
            let discard = Task { try await drafts.discardDraft(clientId: "draft-1") }
            try await Task.sleep(for: .milliseconds(100))
            gate.open()
            try await discard.value
            _ = try await upload.value
        } else {
            gate.open()
            try await drafts.discardDraft(clientId: "draft-1")
        }
        _ = try await fixture.engine.flushOutbox()

        #expect(await serverDrafts(fixture.backend).isEmpty)
        #expect(try await uploadRows(fixture.database).isEmpty)
        #expect(try await drafts.fetchLocalDraft(clientId: "draft-1") == nil)
    }

    @Test("Autosave makes no request before the idle delay")
    func idleDelay() async throws {
        let fixture = try await makeFixture(idleDelay: 1)
        defer { Task { await fixture.backend.teardown() } }
        await fixture.backend.setCannotCalculateChanges([])
        // With the outbox's retry timer running.
        await fixture.engine.startListening()
        _ = try await fixture.engine.syncNow()

        await fixture.engine.draftSync.scheduleAutoSave(draft("Hello"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await uploadRows(fixture.database) == [PendingMutationState.queued.rawValue])
        #expect(await requests("Email/set", fixture.backend) == 0)

        #expect(try await waitUntil { await serverDrafts(fixture.backend) == ["Hello"] })
        try await Task.sleep(for: .milliseconds(300))
        #expect(await requests("Email/set", fixture.backend) == 1)
        await fixture.engine.stopListening()
    }

    @Test("A copy that replaces a draft takes over its server copy")
    func replacingDraft() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let drafts = fixture.engine.draftSync
        try await drafts.saveLocalDraft(draft("Hello"))
        _ = try await drafts.syncDraftNow(clientId: "draft-1")

        var copy = draft("Hello again")
        copy.clientId = "draft-2"
        try await drafts.saveLocalDraft(copy, replacing: "draft-1")
        _ = try await drafts.syncDraftNow(clientId: "draft-2")

        #expect(await serverDrafts(fixture.backend) == ["Hello again"])
        #expect(try await drafts.fetchLocalDraft(clientId: "draft-1") == nil)
    }
}
