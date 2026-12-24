import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

private let account = "acc-test"
private let day: TimeInterval = 24 * 60 * 60

/// Rows as histories leave them, in an account that is otherwise empty.
private struct Fixture: Sendable {
    let backend = MockJMAPBackend()
    let database: AppGroupDatabase
    let clock = TestClock(CountingFixture.start)
    let engine: SyncEngine

    init() async throws {
        await backend.seedDefaultMailboxes()
        database = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
        engine = SyncEngine(
            accountId: account, client: await backend.makeClient(), database: database,
            configuration: SyncEngineConfiguration(now: { [clock] in clock.now() })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
    }

    /// Seconds since 1970, this many days ago.
    func ago(_ days: Double) -> Double { clock.now().timeIntervalSince1970 - days * day }

    func clean() async throws { try await engine.deltaSync.removeLeftovers() }

    /// With a sync between, after which submissions found gone are forgotten.
    func cleanTwice() async throws {
        try await clean()
        _ = try await engine.deltaSync.performDeltaSync()
        try await clean()
    }

    func insert(_ records: any PersistableRecord & Sendable...) async throws {
        try await database.writer.write { db in for record in records { try record.insert(db) } }
    }

    func rows() async throws -> [String] {
        try await database.reader.read { try String.fetchAll($0, sql: "SELECT id FROM pending_mutations ORDER BY id") }
    }

    func mappings() async throws -> [String] {
        try await database.reader.read { try String.fetchAll($0, sql: "SELECT clientId FROM id_mappings ORDER BY clientId") }
    }

    func totalChanges() async throws -> Int {
        try await database.writer.write { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 }
    }

    func submission(_ id: String, _ status: UndoStatus = .final) -> EmailSubmissionRecord {
        SyncRecordMapper.submissionRecord(
            from: EmailSubmission(id: id, identityId: "id-1", emailId: "em-\(id)", undoStatus: status),
            accountId: account, now: clock.now()
        )
    }
}

private func draft(_ clientId: String, server: String? = nil, updatedAt: Double = 0) -> LocalDraftRecord {
    var draft = LocalDraftRecord(
        accountId: account, clientId: clientId, identityId: "id-1", subject: "Lunch",
        toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]), bodyMarkdown: "Hello"
    )
    draft.serverEmailId = server
    draft.updatedAt = updatedAt
    return draft
}

private func sendPayload(
    _ draftId: String, draft: LocalDraftRecord?, creationId: String = "c-send", submission: String? = nil,
    mode: SubmitSendMode = .immediate
) -> SubmitEmailPayload {
    var payload = SubmitEmailPayload(
        localDraftId: draftId, emailCreationId: creationId,
        emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true], subject: "Lunch"),
        identityId: "id-1", identityEmail: "david@example.com", rcptTo: ["alice@example.com"],
        messageIdHeader: "m@example.com", sendMode: mode, draftsMailboxId: "mb-drafts", sentMailboxId: "mb-sent",
        serverSubmissionId: submission
    )
    payload.draft = draft
    return payload
}

private func row(
    _ id: String, _ type: MutationType = .emailPatch, target: String? = nil, payload: String = "{}",
    dependsOn: String? = nil, state: PendingMutationState = .failed, attemptId: String? = nil,
    nextAttemptAt: Double? = nil, at updatedAt: Double
) -> PendingMutationRecord {
    PendingMutationRecord(
        accountId: account, id: id, mutationType: type.rawValue, targetId: target, payloadJson: payload,
        dependsOnClientId: dependsOn, state: state, attemptId: attemptId, nextAttemptAt: nextAttemptAt,
        createdAt: updatedAt, updatedAt: updatedAt
    )
}

private func mapping(_ clientId: String, _ type: IDMappingEntityType = .email, to serverId: String, at: Double = 0) -> IDMappingRecord {
    IDMappingRecord(accountId: account, entityType: type.rawValue, clientId: clientId, serverId: serverId, createdAt: at)
}

@Suite("Rows nothing needs any more")
struct LeftoversTests {
    // MARK: Refused changes

    @Test("Refused changes the user knows of go, of any type")
    func toldFailuresGo() async throws {
        let f = try await Fixture()
        let old = f.ago(8)
        try await f.insert(
            row("patch", at: f.ago(0)),
            row("upload", .draftSync, target: "gone", at: old),
            row("send", .submitEmail, target: "gone", payload: StorageJSON.encode(sendPayload("gone", draft: draft("gone"))), at: old),
            // Saved on the server since.
            draft("saved", server: "em-1", updatedAt: f.ago(1)),
            row("saved", .draftSync, target: "saved", at: old)
        )
        try await f.clean()
        #expect(try await f.rows() == [])
    }

    @Test("A failure the user hasn't been told of stays, however old", arguments: MutationOutbox.untoldMarkers)
    func untoldFailureStays(marker: String) async throws {
        let f = try await Fixture()
        let old = f.ago(1000)
        try await f.insert(
            row("patch", attemptId: marker, at: old),
            row("send", .submitEmail, target: "d", payload: StorageJSON.encode(sendPayload("d", draft: draft("d"))), attemptId: marker, at: old)
        )
        try await f.clean()
        #expect(try await f.rows() == ["patch", "send"])
    }

    @Test("A refused change stays while the server's state has yet to be restored")
    func owedRestoreStays() async throws {
        let f = try await Fixture()
        try await f.insert(row("patch", nextAttemptAt: f.ago(900), at: f.ago(1000)))
        try await f.clean()
        #expect(try await f.rows() == ["patch"])
    }

    @Test("A refusal stays while it says that the draft is only on this phone, or not saved since", arguments: [nil, "em-1"])
    func draftNotOnServerStays(server: String?) async throws {
        let f = try await Fixture()
        let old = f.ago(100)
        try await f.insert(draft("d", server: server, updatedAt: server == nil ? f.ago(1) : old), row("upload", .draftSync, target: "d", at: old))
        let before = try await f.engine.unsentWork()
        try await f.clean()
        #expect(try await f.rows() == ["upload"])
        #expect(before.drafts == 1)
        #expect(try await f.engine.unsentWork() == before)
    }

    @Test("A refused send can still be undone while its Undo may be on offer")
    func recentSendStays() async throws {
        let f = try await Fixture()
        let payload = StorageJSON.encode(sendPayload("d", draft: draft("d")))
        try await f.insert(row("send", .submitEmail, target: "d", payload: payload, at: f.ago(6)))
        try await f.clean()
        #expect(try await f.rows() == ["send"])
        #expect(try await f.engine.submissionManager.cancelOfflineSubmission(mutationId: "send") != .alreadySent)
        #expect(try await f.database.reader.read { try LocalDraftRecord.fetchCount($0) } == 1)
    }

    @Test("A send that has the only copy of its email stays")
    func onlyCopyStays() async throws {
        let f = try await Fixture()
        let payload = StorageJSON.encode(sendPayload("d", draft: nil))
        try await f.insert(
            row("send", .submitEmail, target: "d", payload: payload, attemptId: "launch:attempt", at: f.ago(1000)),
            row("unreadable", .submitEmail, target: "e", payload: "?", at: f.ago(1000))
        )
        try await f.clean()
        #expect(try await f.rows() == ["send", "unreadable"])
    }

    @Test("A refused send that alone remembers whose a submission is stays")
    func onlyRecordOfSubmissionStays() async throws {
        let f = try await Fixture()
        let payload = StorageJSON.encode(sendPayload("d", draft: draft("d"), submission: "sub-1"))
        try await f.insert(row("send", .submitEmail, target: "d", payload: payload, at: f.ago(1000)))
        try await f.cleanTwice()
        #expect(try await f.rows() == ["send"])
        try await f.insert(mapping("c-send", .emailSubmission, to: "sub-1"))
        try await f.cleanTwice()
        #expect(try await f.rows() == [])
    }

    @Test("A refused send that must stay loses its copy of the email, not what the user is told")
    func bulkGoes() async throws {
        let f = try await Fixture()
        var payload = sendPayload("d", draft: draft("d"))
        payload.isSenderUnavailable = true
        try await f.insert(
            draft("d", updatedAt: f.ago(20)),
            row("send", .submitEmail, target: "d", payload: StorageJSON.encode(payload), attemptId: MutationOutbox.unreportedFailureMarker, at: f.ago(20))
        )
        let told = try await f.engine.unreportedFailures()
        try await f.clean()
        let json = try await f.database.reader.read { try String.fetchOne($0, sql: "SELECT payloadJson FROM pending_mutations") }
        let kept = try #require(StorageJSON.decode(SubmitEmailPayload.self, from: try #require(json)))
        #expect(kept.draft == nil && kept.emailCreate == nil)
        #expect(told.map(\.unavailableSender) == ["david@example.com"])
        #expect(try await f.engine.unreportedFailures() == told)
        // The draft is still there to edit.
        #expect(try await f.database.reader.read { try LocalDraftRecord.fetchCount($0) } == 1)
    }

    // MARK: Unresolved and accepted ones

    @Test("What is still to be sent, looked up or shown stays whole", arguments: [
        PendingMutationState.queued, .inFlight, .needsReconcile, .acked,
    ])
    func unresolvedStays(state: PendingMutationState) async throws {
        let f = try await Fixture()
        let sendAt = f.clock.now().addingTimeInterval(60 * day)
        let payload = StorageJSON.encode(sendPayload("d", draft: draft("d"), submission: "sub-1", mode: .scheduled(sendAt: sendAt)))
        try await f.insert(
            f.submission("sub-1", .pending), draft("d"), mapping("c-send", to: "em-9"),
            mapping("c-send", .emailSubmission, to: "sub-1"),
            row("patch", state: state, at: f.ago(100)),
            row("send", .submitEmail, target: "d", payload: payload, state: state, at: f.ago(100))
        )
        try await f.clean()
        #expect(try await f.rows() == ["patch", "send"])
        #expect(try await f.mappings() == ["c-send", "c-send"])
        let stored = try await f.database.reader.read {
            try String.fetchOne($0, sql: "SELECT payloadJson FROM pending_mutations WHERE id = 'send'")
        }
        #expect(stored == payload)
    }

    // MARK: Emails' client IDs

    @Test("An email's client ID goes once no row has it, and stays while it may be held in memory")
    func emailMappings() async throws {
        let f = try await Fixture()
        try await f.insert(
            mapping("c-old", to: "em-1", at: f.ago(31)), mapping("c-new", to: "em-2", at: f.ago(29)),
            mapping("c-mailbox", .mailbox, to: "mb-1", at: f.ago(1000))
        )
        try await f.clean()
        #expect(try await f.mappings() == ["c-mailbox", "c-new"])
    }

    @Test("An email's client ID stays while an outbox row, a draft or an email has it")
    func neededEmailMappingsStay() async throws {
        let f = try await Fixture()
        let old = f.ago(100)
        let patch = StorageJSON.encode(EmailPatchPayload(emailIds: ["c-payload"], patches: ["keywords/$seen": .bool(true)]))
        try await f.insert(
            row("a", payload: patch, state: .queued, at: old),
            row("b", target: "c-target", state: .acked, at: old),
            row("c", dependsOn: "c-parent", state: .needsReconcile, at: old),
            draft("d", server: "em-copy"), draft("e", server: "c-copy"),
            mapping("c-payload", to: "em-1"), mapping("c-target", to: "em-2"), mapping("c-parent", to: "em-3"),
            mapping("c-upload", to: "em-copy"), mapping("c-copy", to: "em-5"), mapping("c-stored", to: "em-6"),
            mapping("c-unused", to: "em-7")
        )
        try await f.database.writer.write { db in
            try SyncRecordMapper.emailRecord(from: Email(id: "c-stored", threadId: "t"), accountId: account).insert(db)
        }
        try await f.clean()
        #expect(try await f.mappings() == ["c-copy", "c-parent", "c-payload", "c-stored", "c-target", "c-upload"])
    }

    // MARK: Submissions

    @Test("A submission is forgotten only after a sync that began when it was already gone")
    func submissionMappings() async throws {
        let f = try await Fixture()
        try await f.insert(
            f.submission("sub-there"), mapping("c-there", .emailSubmission, to: "sub-there"),
            mapping("c-gone", .emailSubmission, to: "sub-gone")
        )
        try await f.clean()
        try await f.clean()
        #expect(try await f.mappings() == ["c-gone", "c-there"])

        // One that fails shows nothing.
        await f.backend.setDropNextBeforeCommit(true)
        _ = try? await f.engine.deltaSync.performDeltaSync()
        try await f.clean()
        #expect(try await f.mappings() == ["c-gone", "c-there"])

        _ = try await f.engine.deltaSync.performDeltaSync()
        try await f.clean()
        #expect(try await f.mappings() == ["c-there"])
    }

    @Test("A sync under way while a submission is found gone doesn't count")
    func syncDuringRead() async throws {
        let f = try await Fixture()
        try await f.insert(f.submission("sub-1"), mapping("c-1", .emailSubmission, to: "sub-1"))
        let (isBlocked, blocked) = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        // The read waits for this, and finds the submission gone; meanwhile a sync begins.
        async let write: Void = f.database.writer.write { db in
            blocked.finish()
            release.wait()
            try db.execute(sql: "DELETE FROM email_submissions")
        }
        for await _ in isBlocked {}
        async let look = f.engine.deltaSync.forgetGoneSubmissions()
        try await Task.sleep(for: .milliseconds(100))
        async let sync = f.engine.deltaSync.performDeltaSync()
        try await Task.sleep(for: .milliseconds(100))
        release.signal()
        _ = try await (write, look, sync)

        try await f.clean()
        #expect(try await f.mappings() == ["c-1"])
        _ = try await f.engine.deltaSync.performDeltaSync()
        try await f.clean()
        #expect(try await f.mappings() == [])
    }

    @Test("Submissions stay remembered while a send may ask whose they are", arguments: [
        PendingMutationState.queued, .inFlight, .needsReconcile, .acked,
    ])
    func submissionsStayForSends(state: PendingMutationState) async throws {
        let f = try await Fixture()
        try await f.insert(mapping("c-other", .emailSubmission, to: "sub-other"))
        try await f.clean()
        _ = try await f.engine.deltaSync.performDeltaSync()
        // Made after they were noted.
        try await f.insert(row("send", .submitEmail, target: "d", payload: "{}", state: state, at: f.ago(0)))
        try await f.clean()
        #expect(try await f.mappings() == ["c-other"])
    }

    // MARK: Cost

    @Test("Nothing is written when there is nothing to remove")
    func noWrite() async throws {
        let f = try await Fixture()
        try await f.insert(
            row("told", attemptId: MutationOutbox.unreportedFailureMarker, at: 0),
            mapping("c-new", to: "em-1", at: f.ago(1)), f.submission("sub-1"), mapping("c-1", .emailSubmission, to: "sub-1"),
            draft("d"), row("kept", .submitEmail, target: "d", payload: StorageJSON.encode(sendPayload("d", draft: nil)), at: 0)
        )
        try await f.cleanTwice()
        let before = try await f.totalChanges()
        try await f.clean()
        #expect(try await f.totalChanges() == before)
    }

    @Test("A sync has it done, a few rows at a time")
    func inSteps() async throws {
        let f = try await Fixture()
        let old = f.ago(100)
        try await f.database.writer.write { db in
            for n in 0..<250 {
                try row("r\(n)", at: old).insert(db)
                try mapping("c-\(n)", to: "em-\(n)").insert(db)
            }
        }
        let largest = Mutex(0)
        let left = Mutex(250)
        let observation = try DatabaseRegionObservation(tracking: Table("pending_mutations")).start(in: f.database.writer) { _ in
        } onChange: { db in
            let count = (try? Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations")) ?? 0
            let removed = left.withLock { old in defer { old = count }; return old - count }
            largest.withLock { $0 = max($0, removed) }
        }
        defer { observation.cancel() }
        _ = try await f.engine.syncNow()
        await f.engine.waitForOlderMail()
        #expect(try await f.rows() == [])
        #expect(try await f.mappings() == [])
        #expect(largest.withLock { $0 } == Leftovers.batchSize)
    }
}
