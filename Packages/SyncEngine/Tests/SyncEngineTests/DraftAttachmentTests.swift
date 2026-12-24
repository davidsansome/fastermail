import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// The file attached in most tests. Names must be UUIDs.
private let photo = "00000000-0000-0000-0000-00000000000F"

@Suite("Attachments of drafts")
struct DraftAttachmentTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
        var drafts: DraftSyncManager { engine.draftSync }
        var store: DraftAttachmentStore { database.draftAttachments }

        /// What the next launch has: another engine on the same database and files.
        func relaunched() async throws -> Fixture {
            await engine.shutDown()
            let next = await DraftAttachmentTests.makeEngine(backend, database)
            return Fixture(backend: backend, database: database, engine: next)
        }
    }

    private static func makeEngine(_ backend: MockJMAPBackend, _ database: AppGroupDatabase) async -> SyncEngine {
        SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: database,
            configuration: SyncEngineConfiguration(
                draftAutoSaveDebounce: 0.05, draftRemoteSyncIdleDelay: 0.05, outboxBaseRetryDelay: 0.05
            )
        )
    }

    private func makeFixture() async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setCannotCalculateChanges(["Email/changes"])
        let database = try AppGroupDatabase.openInMemory()
        let engine = await Self.makeEngine(backend, database)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return Fixture(backend: backend, database: database, engine: engine)
    }

    private func finish(_ fixture: Fixture) async {
        await fixture.engine.shutDown()
        await fixture.backend.teardown()
        try? FileManager.default.removeItem(at: fixture.store.directory)
    }

    private func attach(_ content: String, as file: String, in fixture: Fixture) throws -> EmailAttachmentValue {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(content.utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let size = try fixture.store.add(source, as: file)
        return EmailAttachmentValue(blobId: "", name: "\(file).txt", type: "text/plain", size: size, localFile: file)
    }

    private func draft(_ attachments: [EmailAttachmentValue], id: String = "draft-1") -> LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test", clientId: id, identityId: "id-1", subject: "With a file",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "See attached", attachmentsJson: StorageJSON.encode(attachments)
        )
    }

    private func stored(_ fixture: Fixture) async throws -> [EmailAttachmentValue] {
        try await fixture.drafts.fetchLocalDraft(clientId: "draft-1")?.parsedAttachments ?? []
    }

    /// The contents of what is attached to each message on the server.
    private func onServer(_ fixture: Fixture) async -> [[String]] {
        let blobs = await fixture.backend.blobs
        return await fixture.backend.emails.values.map { email in
            (email.attachments ?? []).map { part in
                part.blobId.flatMap { blobs[$0] }.map { String(decoding: $0, as: UTF8.self) } ?? "no such blob"
            }
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<2000 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func refuseUploads(_ fixture: Fixture) async {
        await fixture.backend.setUploadGate { throw URLError(.notConnectedToInternet) }
    }

    @Test("Attached offline: the text goes up without it, and after a restart the file follows")
    func offlineThenRestart() async throws {
        var fixture = try await makeFixture()
        await refuseUploads(fixture)
        let attachment = try attach("photo", as: photo, in: fixture)
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        _ = try await fixture.drafts.syncDraftNow(clientId: "draft-1")

        #expect(await onServer(fixture) == [[]])
        #expect(try await stored(fixture) == [attachment])
        #expect(try await fixture.engine.unsentWork() == UnsentWork(drafts: 1))

        fixture = try await fixture.relaunched()
        await fixture.backend.setUploadGate(nil)
        _ = try await fixture.engine.bootstrap()

        #expect(try await waitUntil { await onServer(fixture) == [["photo"]] })
        #expect(try await waitUntil { !fixture.store.contains(photo) })
        let after = try await stored(fixture)
        #expect(after.count == 1 && after[0].isUploaded && after[0].localFile == nil && after[0].name == "\(photo).txt")
        // The removal of the first copy included.
        #expect(try await waitUntil { try await fixture.engine.unsentWork().isEmpty })
        await finish(fixture)
    }

    @Test("Closed during the upload: it finishes, and so does the draft")
    func closedDuringUpload() async throws {
        let fixture = try await makeFixture()
        let gate = Gate()
        await fixture.backend.setUploadGate {
            while !gate.isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            return nil
        }
        let attachment = try attach("photo", as: photo, in: fixture)
        // Compose, which goes away.
        let compose = Task { try await fixture.drafts.uploadAttachment(attachment) }
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        #expect(try await waitUntil { await fixture.backend.uploadAttempts == 1 })
        compose.cancel()
        await fixture.drafts.tendAttachments()

        gate.isOpen.withLock { $0 = true }
        #expect(try await waitUntil { await onServer(fixture) == [["photo"]] })
        #expect(await fixture.backend.uploadAttempts == 1)
        await finish(fixture)
    }

    private final class Gate: Sendable {
        let isOpen = Mutex(false)
    }

    @Test("A snapshot from before the upload ended doesn't undo it")
    func staleSnapshot() async throws {
        let fixture = try await makeFixture()
        let attachment = try attach("photo", as: photo, in: fixture)
        // The upload ends before any draft is stored, and again with one stored.
        let uploaded = try await fixture.drafts.uploadAttachment(attachment)
        for _ in 0..<2 {
            try await fixture.drafts.saveLocalDraft(draft([attachment]))
            #expect(try await stored(fixture).map(\.blobId) == [uploaded.blobId])
        }
        await finish(fixture)
    }

    @Test("An open message's files are kept, and uploaded only once whoever asks")
    func openMessage() async throws {
        let fixture = try await makeFixture()
        let attachment = try attach("photo", as: photo, in: fixture)
        let hold = fixture.store.makeHold()
        hold.add(photo)
        await fixture.drafts.tendAttachments()
        #expect(fixture.store.contains(photo))
        async let first = fixture.drafts.uploadAttachment(attachment)
        async let second = fixture.drafts.uploadAttachment(attachment)
        #expect(try await first.blobId == second.blobId)
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        _ = try await fixture.drafts.syncDraftNow(clientId: "draft-1")
        #expect(await onServer(fixture) == [["photo"]])

        // Even when the draft has let go of the file, for a message read before that.
        hold.releaseAll()
        #expect(try await waitUntil { !fixture.store.contains(photo) })
        #expect(try await fixture.drafts.uploadAttachment(attachment).isUploaded)
        #expect(await fixture.backend.uploadAttempts == 1)
        await finish(fixture)
    }

    @Test("A message is not sent without something attached to it", arguments: [false, true])
    func sendIsRefused(isOffline: Bool) async throws {
        let fixture = try await makeFixture()
        await refuseUploads(fixture)
        let attachment = try attach("photo", as: photo, in: fixture)
        await #expect(throws: SyncEngineError.attachmentsNotUploaded) {
            try await fixture.engine.submissionManager.send(
                draft: draft([attachment]), mode: .immediate, isOffline: isOffline
            )
        }
        _ = try await fixture.engine.flushOutbox()
        #expect(await fixture.backend.submissions.isEmpty)
        #expect(try await stored(fixture) == [attachment])
        #expect(fixture.store.contains(photo))
        await finish(fixture)
    }

    @Test("Once sent or discarded the file goes", arguments: ["send", "queued send", "discard"])
    func cleanup(after route: String) async throws {
        let fixture = try await makeFixture()
        let attachment = try attach("photo", as: photo, in: fixture)
        if route == "discard" {
            await refuseUploads(fixture)
            try await fixture.drafts.saveLocalDraft(draft([attachment]))
            try await fixture.drafts.discardDraft(clientId: "draft-1")
        } else {
            let uploaded = try await fixture.drafts.uploadAttachment(attachment)
            _ = try await fixture.engine.submissionManager.send(
                draft: draft([uploaded]), mode: .immediate, isOffline: route == "queued send"
            )
            _ = try await fixture.engine.flushOutbox()
            #expect(try await waitUntil { await onServer(fixture) == [["photo"]] })
            #expect(await fixture.backend.submissions.count == 1)
            let sent = try await fixture.database.reader.read { db in
                try String.fetchAll(db, sql: "SELECT attachmentsJson FROM emails")
            }
            #expect(!sent.contains { $0.contains("localFile") })
        }
        #expect(try await waitUntil { !fixture.store.contains(photo) })
        await finish(fixture)
    }

    @Test("A blob the server has dropped is uploaded again for the draft")
    func droppedBlobOfDraft() async throws {
        let fixture = try await makeFixture()
        await fixture.backend.checkBlobs()
        var attachment = try attach("photo", as: photo, in: fixture)
        attachment.blobId = "expired"
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        _ = try? await fixture.drafts.syncDraftNow(clientId: "draft-1")

        #expect(try await waitUntil { await onServer(fixture) == [["photo"]] })
        #expect(try await fixture.engine.unreportedFailures().isEmpty)
        await finish(fixture)
    }

    @Test("A send refused for a dropped blob keeps the draft, with the file uploaded again", arguments: [false, true])
    func droppedBlobOfSend(isOffline: Bool) async throws {
        let fixture = try await makeFixture()
        await fixture.backend.checkBlobs()
        var attachment = try attach("photo", as: photo, in: fixture)
        attachment.blobId = "expired"
        let snapshot = draft([attachment])
        if isOffline {
            _ = try await fixture.engine.submissionManager.send(draft: snapshot, mode: .immediate, isOffline: true)
            _ = try await fixture.engine.flushOutbox()
        } else {
            await #expect(throws: (any Error).self) {
                try await fixture.engine.submissionManager.send(draft: snapshot, mode: .immediate)
            }
            // As Compose does, from its own snapshot.
            var copy = snapshot
            copy.clientId = "draft-2"
            try await fixture.drafts.saveLocalDraft(copy, replacing: "draft-1")
        }

        #expect(try await waitUntil { await onServer(fixture) == [["photo"]] })
        #expect(await fixture.backend.submissions.isEmpty)
        // And can be sent now.
        let kept = try #require(try await fixture.drafts.fetchLocalDraft(clientId: isOffline ? "draft-1" : "draft-2"))
        _ = try await fixture.engine.submissionManager.send(draft: kept, mode: .immediate)
        #expect(await fixture.backend.submissions.count == 1)
        await finish(fixture)
    }

    @Test("What the server refuses, or is gone from the device, stays listed in the draft", arguments: [false, true])
    func stuck(isMissing: Bool) async throws {
        let fixture = try await makeFixture()
        await fixture.backend.setUploadGate { 413 }
        let attachment = try attach("photo", as: photo, in: fixture)
        if isMissing {
            try FileManager.default.removeItem(at: #require(fixture.store.url(for: photo)))
        }
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        for _ in 0..<3 {
            await fixture.drafts.tendAttachments()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await fixture.backend.uploadAttempts == (isMissing ? 0 : 1))
        _ = try await fixture.drafts.syncDraftNow(clientId: "draft-1")
        #expect(await onServer(fixture) == [[]])
        #expect(try await stored(fixture) == [attachment])
        await finish(fixture)
    }

    @Test("Going to the background waits for an upload, and sends the draft with it")
    func windDown() async throws {
        let fixture = try await makeFixture()
        let gate = Gate()
        await fixture.backend.setUploadGate {
            while !gate.isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            return nil
        }
        let attachment = try attach("photo", as: photo, in: fixture)
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        await fixture.drafts.tendAttachments()
        #expect(try await waitUntil { await fixture.backend.uploadAttempts == 1 })

        let stopping = Task { await fixture.engine.stopForBackground(within: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(200))
        gate.isOpen.withLock { $0 = true }
        #expect(await stopping.value == false)
        #expect(await onServer(fixture) == [["photo"]])
        await finish(fixture)
    }

    @Test("A blob lost again is not uploaded again by itself, not even after a restart, but it is if asked")
    func lostTwice() async throws {
        var fixture = try await makeFixture()
        await fixture.backend.checkBlobs()
        // Everything uploaded is lost at once.
        await fixture.backend.setLosesUploads(true)
        var attachment = try attach("photo", as: photo, in: fixture)
        attachment.blobId = "expired"
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        _ = try? await fixture.drafts.syncDraftNow(clientId: "draft-1")
        #expect(try await waitUntil { try await stored(fixture).first?.awaitsRetry == true })
        #expect(await fixture.backend.uploadAttempts == 1)

        for _ in 0..<2 {
            fixture = try await fixture.relaunched()
            _ = try await fixture.engine.bootstrap()
            await fixture.drafts.tendAttachments()
            _ = try? await fixture.engine.flushOutbox()
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect(await fixture.backend.uploadAttempts == 1)
        #expect(fixture.store.contains(photo))
        #expect(try await !fixture.engine.unreportedFailures().isEmpty)

        await fixture.backend.setLosesUploads(false)
        let kept = try #require(try await stored(fixture).first)
        #expect(try await fixture.drafts.uploadAttachment(kept).isUploaded)
        #expect(try await waitUntil { await onServer(fixture).contains(["photo"]) })
        #expect(await fixture.backend.uploadAttempts == 2)
        await finish(fixture)
    }

    @Test("A lost blob without a file here has nothing else uploaded again")
    func lostForwardedBlob() async throws {
        let fixture = try await makeFixture()
        await fixture.backend.checkBlobs()
        let own = try await fixture.drafts.uploadAttachment(try attach("photo", as: photo, in: fixture))
        let forwarded = EmailAttachmentValue(blobId: "forwarded", name: "a.pdf", type: "application/pdf", size: 3)
        try await fixture.drafts.saveLocalDraft(draft([own, forwarded]))
        _ = try? await fixture.drafts.syncDraftNow(clientId: "draft-1")
        #expect(try await waitUntil { try await !fixture.engine.unreportedFailures().isEmpty })
        await fixture.drafts.tendAttachments()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await fixture.backend.uploadAttempts == 1)
        #expect(try await stored(fixture) == [own, forwarded])
        await finish(fixture)
    }

    @Test("An upload stops before the database closes, and goes on by itself on return", arguments: [false, true])
    func paused(isExpiry: Bool) async throws {
        let fixture = try await makeFixture()
        let gate = Gate()
        await fixture.backend.setUploadGate {
            while !gate.isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            return nil
        }
        let attachment = try attach("photo", as: photo, in: fixture)
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        let compose = Task { try await fixture.drafts.uploadAttachment(attachment) }
        #expect(try await waitUntil { await fixture.backend.uploadAttempts == 1 })

        if isExpiry {
            await fixture.engine.abandonForExpiry().value
        } else {
            #expect(await fixture.engine.stopForBackground(within: .milliseconds(200)))
        }
        gate.isOpen.withLock { $0 = true }
        await fixture.drafts.tendAttachments()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await fixture.backend.uploadAttempts == 1)
        #expect(try await stored(fixture) == [attachment])

        fixture.engine.resumeSending()
        try #require(try await waitUntil { await fixture.backend.uploadAttempts == 2 })
        #expect(try await compose.value.isUploaded)
        #expect(await fixture.backend.uploadAttempts == 2)
        #expect(try await waitUntil { try await stored(fixture).first?.isUploaded == true })
        await finish(fixture)
    }

    @Test("Removed or signed out during the pause, an upload ends there, and writes nothing", arguments: [false, true])
    func cancelledWhilePaused(isSignOut: Bool) async throws {
        let fixture = try await makeFixture()
        let attachment = try attach("photo", as: photo, in: fixture)
        let hold = fixture.store.makeHold()
        hold.add(photo)
        // Its blob is known, so it takes no request that would notice.
        _ = try await fixture.drafts.uploadAttachment(attachment)
        await fixture.engine.abandonForExpiry().value
        let unfinished = draft([attachment])
        try await fixture.database.writer.write { try unfinished.insert($0) }

        let upload = Task { try await fixture.drafts.uploadAttachment(attachment) }
        try await Task.sleep(for: .milliseconds(100))
        if isSignOut {
            await fixture.drafts.stopAttachmentUploads()
        } else {
            await fixture.drafts.cancelUpload(of: photo)
        }
        await #expect(throws: CancellationError.self) { try await upload.value }
        #expect(try await stored(fixture) == [attachment])
        await finish(fixture)
    }

    @Test("None begins between the end of the background work and the return")
    func begunWhilePaused() async throws {
        let fixture = try await makeFixture()
        let attachment = try attach("photo", as: photo, in: fixture)
        let hold = fixture.store.makeHold()
        hold.add(photo)
        await fixture.engine.stopForBackground(within: .seconds(5))
        let compose = Task { try await fixture.drafts.uploadAttachment(attachment) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await fixture.backend.uploadAttempts == 0)
        await fixture.engine.startListening()
        #expect(try await compose.value.isUploaded)
        await finish(fixture)
    }

    @Test("The snapshot of a message made last stays, whichever arrives last")
    func overtakenSnapshots() async throws {
        let fixture = try await makeFixture()
        func snapshot(_ subject: String) -> LocalDraftRecord {
            var snapshot = draft([])
            snapshot.subject = subject
            snapshot.revision = LocalDraftRecord.nextRevision()
            return snapshot
        }
        func subject() async throws -> String? { try await fixture.drafts.fetchLocalDraft(clientId: "draft-1")?.subject }

        let early = snapshot("early")
        let closing = snapshot("closed")
        try await fixture.drafts.saveLocalDraft(closing)
        await fixture.drafts.scheduleAutoSave(early)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await subject() == "closed")

        // Opened again, with an edit waiting to be saved when the first message's last saves arrive.
        await fixture.drafts.scheduleAutoSave(snapshot("reopened"))
        await fixture.drafts.scheduleAutoSave(early)
        #expect(try await fixture.drafts.saveLocalDraft(closing).subject == "closed")
        #expect(try await waitUntil { try await subject() == "reopened" })
        #expect(try await fixture.drafts.saveLocalDraft(closing).subject == "reopened")
        #expect(try await subject() == "reopened")

        // Sending and undoing are later than anything before them.
        _ = try await fixture.engine.submissionManager.undoSend(UndoableSend(), draft: snapshot("undone"))
        try await fixture.drafts.saveLocalDraft(early)
        #expect(try await subject() == "undone")
        await finish(fixture)
    }

    @Test("A save that fails doesn't shut out the snapshot before it", arguments: [false, true])
    func failedSave(isScheduled: Bool) async throws {
        let fixture = try await makeFixture()
        try await fixture.database.writer.write { db in
            // After the draft itself is written.
            try db.execute(sql: """
                CREATE TRIGGER fail AFTER INSERT ON pending_mutations BEGIN SELECT RAISE(ABORT, 'full'); END
            """)
        }
        var early = draft([])
        early.subject = "early"
        early.revision = LocalDraftRecord.nextRevision()
        var late = early
        late.subject = "late"
        late.revision = LocalDraftRecord.nextRevision()
        if isScheduled { await fixture.drafts.scheduleAutoSave(early) }
        await #expect(throws: (any Error).self) { try await fixture.drafts.saveLocalDraft(late) }
        #expect(try await fixture.drafts.fetchLocalDraft(clientId: "draft-1") == nil)

        try await fixture.database.writer.write { try $0.execute(sql: "DROP TRIGGER fail") }
        if isScheduled {
            #expect(try await waitUntil {
                try? await fixture.drafts.flushLocalAutoSave(clientId: "draft-1")
                return try await fixture.drafts.fetchLocalDraft(clientId: "draft-1")?.subject == "early"
            })
        } else {
            #expect(try await fixture.drafts.saveLocalDraft(early).subject == "early")
            #expect(try await fixture.drafts.fetchLocalDraft(clientId: "draft-1")?.subject == "early")
        }
        await finish(fixture)
    }

    @Test("An open message's old blob doesn't come back over the new one", arguments: ["save", "send", "undo", "failure"])
    func staleBlob(route: String) async throws {
        let fixture = try await makeFixture()
        await fixture.backend.checkBlobs()
        let attachment = try attach("photo", as: photo, in: fixture)
        let hold = fixture.store.makeHold()
        hold.add(photo)
        let uploaded = try await fixture.drafts.uploadAttachment(attachment)
        await fixture.backend.forgetBlobs()
        try await fixture.drafts.saveLocalDraft(draft([uploaded]))
        _ = try? await fixture.drafts.syncDraftNow(clientId: "draft-1")
        // Uploaded again, and forgotten, as the server's copy has it.
        #expect(try await waitUntil {
            guard let now = try await stored(fixture).first else { return false }
            return now.isUploaded && now.localFile == nil && now.blobId != uploaded.blobId
        })
        let blobId = try await stored(fixture).first?.blobId

        // From the message, which doesn't know.
        var stale = draft([uploaded])
        switch route {
        case "save": try await fixture.drafts.saveLocalDraft(stale)
        case "send": _ = try await fixture.engine.submissionManager.send(draft: stale, mode: .immediate)
        case "undo": _ = try await fixture.engine.submissionManager.undoSend(UndoableSend(), draft: stale)
        default:
            stale.clientId = "draft-2"
            try await fixture.drafts.saveLocalDraft(stale, replacing: "draft-1")
        }
        if route == "send" {
            #expect(await fixture.backend.submissions.count == 1)
        } else {
            let kept = try await fixture.drafts.fetchLocalDraft(clientId: stale.clientId)
            #expect(kept?.parsedAttachments.map(\.blobId) == [try #require(blobId)])
        }
        #expect(try await fixture.drafts.uploadAttachment(uploaded).blobId == blobId)
        #expect(await fixture.backend.uploadAttempts == 2)
        await finish(fixture)
    }

    @Test("Waiting for uploads ends when it is cancelled, or out of time")
    func waitingEnds() async throws {
        let fixture = try await makeFixture()
        await fixture.backend.setUploadGate {
            try await Task.sleep(for: .seconds(60))
            return nil
        }
        let attachment = try attach("photo", as: photo, in: fixture)
        try await fixture.drafts.saveLocalDraft(draft([attachment]))
        let start = ContinuousClock.now
        let waiting = Task { await fixture.drafts.waitForAttachmentUploads(until: .now + .seconds(30)) }
        #expect(try await waitUntil { await fixture.backend.uploadAttempts == 1 })
        waiting.cancel()
        await waiting.value
        await fixture.drafts.waitForAttachmentUploads(until: .now + .milliseconds(100))
        #expect(ContinuousClock.now - start < .seconds(10))
        await finish(fixture)
    }

    @Test("Undoing a send brings back the attachment, uploaded or not", arguments: [false, true], [false, true])
    func undoneSend(isUploaded: Bool, isUndoneFirst: Bool) async throws {
        let fixture = try await makeFixture()
        var attachment = try attach("photo", as: photo, in: fixture)
        let hold = fixture.store.makeHold()
        hold.add(photo)
        if isUploaded {
            attachment = try await fixture.drafts.uploadAttachment(attachment)
        } else {
            await refuseUploads(fixture)
        }
        let undo = UndoableSend()
        let snapshot = draft([attachment])
        if isUndoneFirst { _ = undo.undo() }
        let sending = Task {
            try await fixture.engine.submissionManager.send(
                draft: snapshot, mode: .undoSend(holdForSeconds: 10), isOffline: true, undo: undo
            )
        }
        switch await sending.result {
        case .success: #expect(isUploaded && !isUndoneFirst)
        case .failure(let error as SyncEngineError): #expect(error == .attachmentsNotUploaded && !isUploaded)
        case .failure(let error): #expect(error is SendUndoneError && isUndoneFirst)
        }
        _ = try await fixture.engine.submissionManager.undoSend(undo, draft: snapshot)
        hold.releaseAll()
        await fixture.drafts.tendAttachments()

        #expect(try await stored(fixture) == [attachment])
        #expect(fixture.store.contains(photo))
        _ = try await fixture.engine.flushOutbox()
        #expect(await fixture.backend.submissions.isEmpty)
        // The file follows as with any draft.
        await fixture.backend.setUploadGate(nil)
        await fixture.drafts.tendAttachments()
        #expect(try await waitUntil { await onServer(fixture).contains(["photo"]) })
        await finish(fixture)
    }

    /// What Compose does with the engine, without its views.
    private final class Message {
        var draft: LocalDraftRecord
        var attachments: [EmailAttachmentValue]
        let hold: DraftAttachmentStore.Hold

        init(_ draft: LocalDraftRecord, hold: DraftAttachmentStore.Hold) {
            self.draft = draft
            self.hold = hold
            attachments = draft.parsedAttachments
        }

        var snapshot: LocalDraftRecord {
            var draft = draft
            draft.attachmentsJson = StorageJSON.encode(attachments)
            draft.revision = LocalDraftRecord.nextRevision()
            return draft
        }
    }

    @Test("In any order, every attachment has its file or its blob, and no file is left or sent twice", arguments: 1...16)
    func anyOrder(seed: UInt64) async throws {
        var random = SeededGenerator(state: seed &* 0x9E37_79B9_7F4A_7C15)
        let fixture = try await makeFixture()
        let (engine, store) = (fixture.engine, fixture.store)
        await fixture.backend.checkBlobs()
        await fixture.backend.setUploadGate {
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...20)))
            return nil
        }
        /// What each draft closed by saving must stay like until it is opened again.
        var closed: [String: [String?]] = [:]
        var edits = 0
        var losses: [Data: Int] = [:]
        func content(_ draft: LocalDraftRecord) -> [String?] {
            [draft.subject] + draft.parsedAttachments.map(\.name)
        }
        var late: [Task<Void, Never>] = []
        var open: Message?
        var sent: (undo: UndoableSend, draft: LocalDraftRecord, hold: DraftAttachmentStore.Hold)?
        var steps: [String] = []
        var count = 0

        for _ in 0..<60 {
            if let message = open {
                switch Int.random(in: 0..<15, using: &random) {
                case 0...2:
                    steps.append("attach")
                    count += 1
                    let file = UUID().uuidString
                    message.hold.add(file)
                    let attachment = try attach("content \(count)", as: file, in: fixture)
                    message.attachments.append(attachment)
                    Task { _ = try? await engine.draftSync.uploadAttachment(attachment) }
                case 3:
                    steps.append("remove")
                    guard let index = message.attachments.indices.randomElement(using: &random) else { break }
                    if let file = message.attachments.remove(at: index).localFile {
                        await engine.draftSync.cancelUpload(of: file)
                    }
                case 4, 5:
                    steps.append("auto-save")
                    try await engine.draftSync.saveLocalDraft(message.snapshot)
                case 11, 12:
                    // Overtaken by whatever follows, closing and opening again included.
                    steps.append("late auto-save")
                    let snapshot = message.snapshot
                    let delay = Int.random(in: 0...30, using: &random)
                    late.append(Task {
                        try? await Task.sleep(for: .milliseconds(delay))
                        await engine.draftSync.scheduleAutoSave(snapshot)
                    })
                    edits += 1
                    message.draft.subject = "Edit \(edits)"
                case 13, 14:
                    steps.append("lose a blob")
                    if let lost = await fixture.backend.dropUnusedBlob() { losses[lost, default: 0] += 1 }
                case 6:
                    steps.append("close")
                    try await engine.draftSync.saveLocalDraft(message.snapshot)
                    closed[message.draft.clientId] = content(message.snapshot)
                    let id = message.draft.clientId
                    Task { _ = try? await engine.draftSync.syncDraftNow(clientId: id) }
                    open = nil
                case 7:
                    steps.append("discard")
                    try await engine.draftSync.discardDraft(clientId: message.draft.clientId)
                    open = nil
                case 8, 9:
                    // Compose lets only a message with everything uploaded go; the engine must say so itself.
                    steps.append("send")
                    if Bool.random(using: &random) {
                        for index in message.attachments.indices where !message.attachments[index].isUploaded {
                            message.attachments[index] = try await engine.draftSync.uploadAttachment(message.attachments[index])
                        }
                    }
                    let undo = UndoableSend()
                    let snapshot = message.snapshot
                    let hold = message.hold
                    let isOffline = Bool.random(using: &random)
                    let sending = Task {
                        do {
                            _ = try await engine.submissionManager.send(
                                draft: snapshot, mode: .undoSend(holdForSeconds: 5), isOffline: isOffline, undo: undo
                            )
                        } catch is SendUndoneError {
                        } catch {
                            var copy = snapshot
                            copy.clientId = UUID().uuidString
                            _ = try? await engine.draftSync.saveLocalDraft(copy, replacing: snapshot.clientId)
                        }
                        withExtendedLifetime(hold) {}
                    }
                    if Bool.random(using: &random) { _ = await sending.result }
                    sent = (undo, snapshot, hold)
                    open = nil
                default:
                    steps.append("clean up")
                    Task { await engine.draftSync.tendAttachments() }
                }
            } else if let offer = sent {
                sent = nil
                guard Bool.random(using: &random) else { continue }
                steps.append("undo")
                _ = try? await engine.submissionManager.undoSend(offer.undo, draft: offer.draft)
                withExtendedLifetime(offer.hold) {}
            } else {
                let reading = store.makeHold(keepingEverything: true)
                let drafts = try await fixture.database.reader.read { db in
                    try LocalDraftRecord.fetchAll(db, sql: """
                        SELECT * FROM local_drafts WHERE clientId NOT IN
                        (SELECT targetId FROM pending_mutations WHERE mutationType = 'submitEmail')
                    """)
                }
                let old = Bool.random(using: &random) ? drafts.randomElement(using: &random) : nil
                steps.append(old == nil ? "new" : "reopen")
                let message = Message(
                    old ?? draft([], id: UUID().uuidString), hold: store.makeHold()
                )
                await engine.draftSync.unretireDraft(clientId: message.draft.clientId)
                if let expected = closed.removeValue(forKey: message.draft.clientId) {
                    #expect(content(message.draft) == expected, "\(steps)")
                }
                message.attachments.compactMap(\.localFile).forEach(message.hold.add)
                for attachment in message.attachments where !attachment.isUploaded {
                    Task { _ = try? await engine.draftSync.uploadAttachment(attachment) }
                }
                reading.releaseAll()
                open = message
            }
            if Bool.random(using: &random) {
                try await Task.sleep(for: .milliseconds(Int.random(in: 1...15, using: &random)))
            }

            let checking = store.makeHold(keepingEverything: true)
            let stored = try await fixture.database.reader.read { try LocalDraftRecord.fetchAll($0) }
            let blobs = await fixture.backend.blobs
            for draft in stored {
                if let expected = closed[draft.clientId] { #expect(content(draft) == expected, "\(steps)") }
            }
            for value in stored.flatMap(\.parsedAttachments) + (open?.attachments ?? []) {
                #expect(
                    value.localFile.map(store.contains) == true || blobs[value.blobId] != nil,
                    "\(value) after \(steps)"
                )
            }
            checking.releaseAll()
        }

        if let message = open {
            try await engine.draftSync.saveLocalDraft(message.snapshot)
            closed[message.draft.clientId] = content(message.snapshot)
        }
        open = nil
        sent = nil
        for task in late { await task.value }
        #expect(try await waitUntil {
            await engine.draftSync.tendAttachments()
            let stored = try await fixture.database.reader.read { try LocalDraftRecord.fetchAll($0) }
                .flatMap(\.parsedAttachments)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
            return stored.allSatisfy { $0.isUploaded || $0.awaitsRetry } && Set(files).isSubset(of: stored.compactMap(\.localFile))
        }, "\(steps)")
        // An auto-save that would still win.
        try await Task.sleep(for: .milliseconds(80))
        for draft in try await fixture.database.reader.read({ try LocalDraftRecord.fetchAll($0) }) {
            if let expected = closed[draft.clientId] { #expect(content(draft) == expected, "\(steps)") }
        }
        // Empty if the attachment was removed just as its upload began, which is then cancelled.
        for (content, uploads) in Dictionary(grouping: await fixture.backend.uploadedContents, by: { $0 })
        where !content.isEmpty {
            #expect(uploads.count <= 1 + losses[content, default: 0], "\(steps)")
        }

        await engine.shutDown()
        try await fixture.database.eraseAccounts(keeping: nil)
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
        await fixture.backend.teardown()
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }
}
