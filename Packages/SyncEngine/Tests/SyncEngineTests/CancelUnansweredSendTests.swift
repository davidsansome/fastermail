import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// A held send whose answer was lost, and that is canceled before the phone has looked up what became of it.
@Suite("Canceling a send before its lost answer is looked up")
struct CancelUnansweredSendTests {
    /// With the connection, nothing gets through after the lost answer either, until `reconnect`.
    enum Loss: CaseIterable { case request, answer, connection }

    private final class Fixture {
        let backend = MockJMAPBackend()
        let db: AppGroupDatabase
        let clock = TestClock(CountingFixture.start)
        private(set) var engine: SyncEngine

        init() async throws {
            await backend.seedDefaultMailboxes()
            db = try AppGroupDatabase.openInMemory()
            engine = Self.engine(await backend.makeClient(), db, clock)
            _ = try await engine.bootstrap()
            await engine.stopListening()
            await relaunch()
            // Emails are looked up by Message-ID. Those of submissions say nothing of what was made and destroyed since.
            await backend.setCannotCalculateChanges(["Email/changes"])
        }

        private static func engine(_ client: JMAPClient, _ db: AppGroupDatabase, _ clock: TestClock) -> SyncEngine {
            SyncEngine(
                accountId: "acc-test", client: client, database: db,
                configuration: SyncEngineConfiguration(
                    draftAutoSaveDebounce: 1e6, draftRemoteSyncIdleDelay: 5000, outboxBaseRetryDelay: 5000,
                    outboxMaxRetryDelay: 5000, now: { clock.now() }
                )
            )
        }

        func relaunch() async {
            engine = Self.engine(await backend.makeClient(), db, clock)
        }

        var later: ComposeSendMode { .scheduled(sendAt: clock.now().addingTimeInterval(24 * 3600)) }

        func draft(_ id: String = "draft-1", serverEmailId: String? = nil) -> LocalDraftRecord {
            LocalDraftRecord(
                accountId: "acc-test", clientId: id, serverEmailId: serverEmailId, identityId: "id-1", subject: "Lunch",
                toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]), bodyMarkdown: "Hello"
            )
        }

        /// Of the next request to change something.
        func lose(_ loss: Loss) async {
            let isNext = Mutex(true)
            switch loss {
            case .request:
                await backend.setCustomMethodHandler { call, _ in
                    if call.name.hasSuffix("/set"), isNext.withLock({ defer { $0 = false }; return $0 }) {
                        throw URLError(.networkConnectionLost)
                    }
                    return nil
                }
            case .answer, .connection:
                await backend.setResponseGate { request in
                    let isLost = request.methodCalls.contains { $0.name.hasSuffix("/set") }
                        && isNext.withLock { defer { $0 = false }; return $0 }
                    if isLost || loss == .connection && isNext.withLock({ !$0 }) {
                        throw URLError(.networkConnectionLost)
                    }
                }
            }
        }

        func reconnect() async { await backend.setResponseGate(nil) }

        /// The server does it, and its answer is lost.
        @discardableResult
        func sendUnanswered(
            _ draft: LocalDraftRecord? = nil, _ mode: ComposeSendMode? = nil, undo: UndoableSend? = nil
        ) async throws -> String {
            await lose(.answer)
            let result = try await engine.submissionManager.send(draft: draft ?? self.draft(), mode: mode ?? later, undo: undo)
            guard case .queuedOffline(let id) = result.state else {
                throw SyncEngineError.invalidOperation("Expected an unanswered send")
            }
            return id
        }

        /// The Scheduled list shows it, though its send is still to be looked up.
        func sync() async throws {
            await backend.setCannotCalculateChanges(["Email/changes", "EmailSubmission/changes"])
            _ = try await engine.deltaSync.performDeltaSync()
            await backend.setCannotCalculateChanges(["Email/changes"])
        }

        func standing() async -> [EmailSubmission] {
            await backend.submissions.values.filter { $0.undoStatus != .canceled }
        }

        /// Flushes and syncs until nothing is owed.
        func settle() async throws {
            for _ in 0..<4 {
                _ = try await engine.flushOutbox()
                try await sync()
                clock.advance(6000)
            }
            let unresolved = try await db.reader.read {
                try String.fetchAll($0, sql: "SELECT mutationType FROM pending_mutations WHERE state NOT IN ('acked', 'failed')")
            }
            #expect(unresolved == [])
        }

        /// A scheduled send that another client has canceled, and whose reschedule here is cut off. The phone has
        /// heard that the email is in Drafts. Returns its ID.
        func rescheduleCut() async throws -> String {
            _ = try await engine.submissionManager.send(draft: draft(), mode: later)
            let submission = try #require(await standing().first)
            await cancelElsewhere(destroys: false)
            await lose(.connection)
            await #expect(throws: (any Error).self) {
                _ = try await engine.submissionManager.cancelToReschedule(
                    submissionId: submission.id, identityId: "id-1", address: "david@example.com",
                    hold: OutcomeHold(on: engine.outbox)
                )
            }
            await reconnect()
            try await sync()
            return try #require(submission.emailId)
        }

        func stored(_ emailId: String) async throws -> Set<String>? {
            try await db.reader.read { try EmailFlags.fetch(accountId: "acc-test", ids: [emailId], in: $0).first?.mailboxIds }
        }

        func rows(_ type: String, state: String? = nil) async throws -> Int {
            try await db.reader.read {
                try Int.fetchOne($0, sql: """
                    SELECT COUNT(*) FROM pending_mutations WHERE mutationType = ? AND state = IFNULL(?, state)
                """, arguments: [type, state]) ?? 0
            }
        }

        func localDrafts() async throws -> [String] {
            try await db.reader.read { try String.fetchAll($0, sql: "SELECT clientId FROM local_drafts ORDER BY clientId") }
        }

        func drafts() async -> Int {
            await backend.emails.values.filter { $0.mailboxIds?["mb-drafts"] == true && $0.subject == "Lunch" }.count
        }

        func cancelElsewhere(destroys: Bool) async {
            await backend.cancelElsewhere(destroys: destroys)
        }

        static func remove(
            _ emailId: String?, from mailboxId: String = "mb-scheduled", by removal: Removal, with engine: SyncEngine
        ) async throws {
            let ids = [try #require(emailId)]
            switch removal {
            case .trash: _ = try await engine.outbox.moveToTrash(emailIds: ids)
            case .spam: _ = try await engine.outbox.reportSpam(emailIds: ids)
            case .move:
                _ = try await engine.outbox.moveToMailbox(
                    emailIds: ids, toMailboxId: removal.mailboxId, fromMailboxId: mailboxId
                )
            }
        }

        func expectOnly(_ emailId: String?, in removal: Removal) async throws {
            let id = try #require(emailId)
            #expect(await backend.emails[id]?.mailboxIds == [removal.mailboxId: true])
            #expect(try await stored(id) == [removal.mailboxId])
        }
    }

    enum Way: CaseIterable { case cancel, reschedule, undo }
    enum Meanwhile: CaseIterable {
        case nothing, relaunch
        /// The lookup has begun, and hears nothing before the cancel is done.
        case lookupBefore, lookupBeforeLast
        /// The lookup runs once the server has canceled it, and before the phone has heard so.
        case lookupDuring
    }

    @Test("Canceled, it never goes out; rescheduled, it does once", arguments: Way.allCases, Meanwhile.allCases)
    func canceled(way: Way, meanwhile: Meanwhile) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        let undo = UndoableSend()
        let mutationId = try await f.sendUnanswered(undo: undo)
        try await f.sync()
        let submission = try #require(await f.standing().first)
        if meanwhile == .relaunch { await f.relaunch() }
        let engine = f.engine

        let (reached, reaching) = AsyncStream.makeStream(of: Void.self)
        let (resumes, resuming) = AsyncStream.makeStream(of: Void.self)
        var lookup: Task<Void, Never>?
        switch meanwhile {
        case .nothing, .relaunch: break
        case .lookupBefore, .lookupBeforeLast:
            let method = meanwhile == .lookupBefore ? "EmailSubmission/changes" : "EmailSubmission/query"
            let isFirst = Mutex(true)
            await f.backend.setCustomMethodHandler { call, _ in
                guard call.name == method, isFirst.withLock({ defer { $0 = false }; return $0 }) else { return nil }
                reaching.yield()
                for await _ in resumes { break }
                return nil
            }
            lookup = Task { _ = try? await engine.flushOutbox() }
            for await _ in reached { break }
        case .lookupDuring:
            let isFirst = Mutex(true)
            await f.backend.setResponseGate { request in
                guard request.methodCalls.contains(where: {
                    $0.name == "EmailSubmission/set" && $0.arguments["update"] != nil
                }), isFirst.withLock({ defer { $0 = false }; return $0 }) else { return }
                _ = try? await engine.flushOutbox()
            }
        }

        switch way {
        case .cancel:
            let result = try await engine.submissionManager.cancelSubmission(submissionId: submission.id)
            #expect(result == .canceled(restoredEmailId: try #require(submission.emailId)))
        case .reschedule:
            let hold = OutcomeHold(on: engine.outbox)
            _ = try await engine.submissionManager.cancelToReschedule(
                submissionId: submission.id, identityId: "id-1", address: "david@example.com", hold: hold
            )
            let again = try await engine.submissionManager.send(
                draft: f.draft("draft-2", serverEmailId: submission.emailId),
                mode: .scheduled(sendAt: f.clock.now().addingTimeInterval(48 * 3600)), hold: hold
            )
            if meanwhile == .nothing {
                guard case .submittedOnline = again.state else { Issue.record("Not sent"); return }
            }
        case .undo:
            _ = try await engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)
        }
        resuming.yield()
        await lookup?.value
        await engine.submissionManager.waitForOwnFlushes()
        await f.backend.setCustomMethodHandler(nil)
        await f.backend.setResponseGate(nil)
        try await f.settle()

        let standing = await f.standing()
        #expect(standing.count == (way == .reschedule ? 1 : 0))
        #expect(!standing.contains { $0.id == submission.id })
        // The mail isn't lost, nor there twice.
        #expect(await f.drafts() == (way == .reschedule ? 0 : 1))
        #expect(try await f.engine.unreportedFailures().map(\.undo) == (way == .undo ? [.canceled] : []))
    }

    @Test("Canceled by another client, it isn't sent again", arguments: [true, false], [true, false])
    func canceledElsewhere(isDestroyed: Bool, isKnown: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        if isKnown { try await f.sync() }
        await f.cancelElsewhere(destroys: isDestroyed)
        if isKnown { try await f.sync() }
        await f.relaunch()
        try await f.settle()

        #expect(await f.standing().isEmpty)
        let told = try await f.engine.unreportedFailures()
        // Without having heard of the submission, a draft in Drafts may as well never have been submitted.
        if isDestroyed, !isKnown {
            #expect(told.map(\.unconfirmedSubject) == ["Lunch"])
        } else {
            #expect(told.map(\.undo) == [.canceled])
        }
        #expect(told.map(\.draftId) == ["draft-1"])
    }

    @Test("Canceled and deleted by another client, it isn't sent again if the phone had heard of it")
    func deletedElsewhere() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        try await f.sync()
        await f.cancelElsewhere(destroys: true)
        for id in await f.backend.emails.keys { await f.backend.destroyEmail(id) }
        try await f.settle()

        #expect(await f.standing().isEmpty)
        #expect(try await f.engine.unreportedFailures().map(\.unconfirmedSubject) == ["Lunch"])
    }

    @Test("Canceled elsewhere while a lookup that hasn't heard of it is under way")
    func lookupLearnsMeanwhile() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        let engine = f.engine
        let isFirst = Mutex(true)
        let backend = f.backend
        await f.backend.setCustomMethodHandler { call, _ in
            guard call.name == "EmailSubmission/changes", isFirst.withLock({ defer { $0 = false }; return $0 }) else { return nil }
            await backend.setCannotCalculateChanges(["Email/changes", "EmailSubmission/changes"])
            _ = try await engine.deltaSync.performDeltaSync()
            await backend.setCannotCalculateChanges(["Email/changes"])
            await backend.cancelElsewhere(destroys: true)
            return nil
        }
        try await f.settle()
        #expect(await f.standing().isEmpty)
        #expect(try await f.engine.unreportedFailures().map(\.draftId) == ["draft-1"])
    }

    @Test("Of two sends to the same people, only the one canceled is stopped")
    func twoSends() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        let first = try #require(await f.standing().first)
        try await f.sendUnanswered(f.draft("draft-2"))
        try await f.sync()
        let second = try #require(await f.standing().first { $0.id != first.id })

        _ = try await f.engine.submissionManager.cancelSubmission(submissionId: first.id)
        try await f.settle()
        #expect(await f.standing().map(\.id) == [second.id])
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("Canceled each time, a draft sent several times never goes out")
    func sentRepeatedly() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        var emailId: String?
        for n in 1...3 {
            try await f.sendUnanswered(f.draft("draft-\(n)", serverEmailId: emailId))
            try await f.sync()
            let submission = try #require(await f.standing().first)
            emailId = submission.emailId
            _ = try await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        }
        try await f.settle()
        #expect(await f.standing().isEmpty)
        #expect(await f.drafts() == 1)
    }

    @Test("A cancel that fails settles nothing; one the server did is finished", arguments: Loss.allCases, [true, false])
    func cancelUnanswered(loss: Loss, isLookedUp: Bool) async throws {
        for isScheduled in [true, false] {
            try await cancelUnanswered(loss: loss, isLookedUp: isLookedUp, isScheduled: isScheduled)
        }
    }

    private func cancelUnanswered(loss: Loss, isLookedUp: Bool, isScheduled: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered(nil, isScheduled ? nil : .undoSend(holdForSeconds: 60))
        try await f.sync()
        if isLookedUp { _ = try await f.engine.flushOutbox() }
        let submission = try #require(await f.standing().first)

        await f.lose(loss)
        let result = try? await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        // It asks again at once if it can.
        #expect((result != nil) == (loss == .answer))
        #expect(try await f.localDrafts() == (isLookedUp || loss == .answer ? [] : ["draft-1"]))
        await f.reconnect()
        await f.relaunch()
        try await f.settle()

        let told = try await f.engine.unreportedFailures().map(\.undo)
        switch loss {
        case .request:
            #expect(await f.standing().map(\.id) == [submission.id])
            #expect(await f.drafts() == 0)
            #expect(told.isEmpty)
        case .answer, .connection:
            #expect(await f.standing().isEmpty)
            #expect(await f.drafts() == 1)
            #expect(await f.backend.emails.values.allSatisfy { $0.mailboxIds?["mb-scheduled"] == nil && $0.mailboxIds?["mb-sent"] == nil })
            // Its cancel was said to have failed.
            #expect(told == (isLookedUp || loss == .answer ? [] : [.canceled]))
        }
    }

    @Test("Canceled again after the answer was lost, it is told of by that")
    func canceledAgain() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        try await f.sync()
        let submission = try #require(await f.standing().first)
        await f.lose(.connection)
        _ = try? await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        await f.reconnect()
        _ = try await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        try await f.settle()
        #expect(await f.standing().isEmpty)
        #expect(await f.drafts() == 1)
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    enum Since: CaseIterable {
        /// Another client sent it again, and the server has forgotten the submission.
        case sent
        /// It scheduled it again, and the sync hasn't got to that.
        case scheduled
        /// Archived just before the move back to Drafts.
        case archived
    }

    @Test("A cancel finished late doesn't overrule what became of the mail since", arguments: Since.allCases)
    func overtaken(since: Since) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        _ = try await f.engine.flushOutbox()
        try await f.sync()
        let submission = try #require(await f.standing().first)
        let emailId = try #require(submission.emailId)
        await f.lose(.connection)
        _ = try? await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        await f.reconnect()

        let place: String
        switch since {
        case .sent:
            place = "mb-sent"
            await f.backend.patchElsewhere(emailId, [
                "mailboxIds/mb-scheduled": .null, "mailboxIds/mb-sent": .bool(true), "keywords/$draft": .null,
            ])
        case .scheduled:
            place = "mb-scheduled"
            await f.backend.putSubmission(EmailSubmission(id: "web-1", identityId: "id-1", emailId: emailId, undoStatus: .pending))
        case .archived:
            place = "mb-archive"
            let isFirst = Mutex(true)
            await f.backend.setCustomMethodHandler { call, backend in
                if call.name == "Email/set", isFirst.withLock({ defer { $0 = false }; return $0 }) {
                    await backend.refile(emailId, to: ["mb-archive"])
                }
                return nil
            }
        }
        await f.backend.setSubmissionState("web")
        try await f.sync()
        if since == .scheduled {
            try await f.db.writer.write { try $0.execute(sql: "DELETE FROM email_submissions WHERE id = 'web-1'") }
        }
        try await f.settle()
        #expect(await f.backend.emails[emailId]?.mailboxIds == [place: true])
        #expect(await f.standing().map(\.id) == (since == .scheduled ? ["web-1"] : []))
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("An undo without an answer doesn't overrule what became of the mail since", arguments: Since.allCases, [true, false])
    func undoOvertaken(since: Since, isAskedAgain: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        let mutationId = try await f.sendUnanswered()
        _ = try await f.engine.flushOutbox()
        try await f.sync()
        let submission = try #require(await f.standing().first)
        let emailId = try #require(submission.emailId)
        await f.lose(.connection)
        #expect(try await f.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId) == .cancelPending)
        await f.engine.submissionManager.waitForOwnFlushes()
        await f.reconnect()

        let place = switch since {
        case .sent: "mb-sent"
        case .scheduled: "mb-scheduled"
        case .archived: "mb-archive"
        }
        await f.backend.refile(emailId, to: [place])
        if since == .sent { await f.backend.patchElsewhere(emailId, ["keywords/$draft": .null]) }
        if since != .archived {
            await f.backend.putSubmission(EmailSubmission(
                id: "web-1", identityId: "id-1", emailId: emailId, undoStatus: since == .sent ? .final : .pending
            ))
        }
        if isAskedAgain {
            // From the Scheduled list, which hasn't heard of it.
            let result = try await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
            #expect(result != .canceled(restoredEmailId: emailId))
        }
        try await f.settle()
        #expect(await f.backend.emails[emailId]?.mailboxIds == [place: true])
        #expect(await f.standing().map(\.id) == (since == .archived ? [] : ["web-1"]))
        #expect(try await f.engine.unreportedFailures().filter { $0.undo != nil }.count == 1)
    }

    @Test("A flush that comes right after the Undo of an accepted send leaves it to the Undo", arguments: [true, false])
    func flushDuringUndo(isScheduled: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        let mutationId = try await f.sendUnanswered(nil, isScheduled ? nil : .undoSend(holdForSeconds: 60))
        _ = try await f.engine.flushOutbox()
        let submission = try #require(await f.standing().first)

        let outbox = f.engine.outbox
        let hold = OutcomeHold(on: outbox)
        let undo = try await outbox.cancelOrMarkSubmissionForCancel(mutationId: mutationId, hold: hold)
        _ = try await outbox.flush()
        #expect(await f.standing().map(\.id) == [submission.id])

        guard case .accepted(let cancel) = undo else { Issue.record("Not accepted"); return }
        #expect(try await outbox.requestCancel(cancel) == .canceled(restoredEmailId: try #require(submission.emailId)))
        #expect(await f.standing().isEmpty)
        #expect(await f.drafts() == 1)
        #expect(hold.rowIds == [mutationId])
        try await f.settle()
        #expect(await f.drafts() == 1)
    }

    @Test("A cancel overtaken by a newer one leaves the submission for that to find")
    func superseded() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        _ = try await f.engine.flushOutbox()
        try await f.sync()
        let submission = try #require(await f.standing().first)
        await f.lose(.connection)
        await #expect(throws: (any Error).self) {
            _ = try await f.engine.submissionManager.cancelToReschedule(
                submissionId: submission.id, identityId: "id-1", address: "david@example.com"
            )
        }
        await f.reconnect()

        let engine = f.engine
        let (moved, moving) = AsyncStream.makeStream(of: Void.self)
        let (asked, asking) = AsyncStream.makeStream(of: Void.self)
        let (resumes, resuming) = AsyncStream.makeStream(of: Void.self)
        let stage = Mutex(0)
        await f.backend.setCustomMethodHandler { call, _ in
            let step = stage.withLock { stage in
                if stage == 0, call.name == "Email/set" { stage = 1; return 1 }
                if stage == 1, call.name.hasPrefix("EmailSubmission/") { stage = 2; return 2 }
                return 0
            }
            if step == 1 {
                moving.yield()
                for await _ in asked { break }
            } else if step == 2 {
                asking.yield()
                for await _ in resumes { break }
            }
            return nil
        }
        let flush = Task { _ = try? await engine.flushOutbox() }
        for await _ in moved { break }
        let again = Task {
            try await engine.submissionManager.cancelToReschedule(
                submissionId: submission.id, identityId: "id-1", address: "david@example.com"
            )
        }
        await flush.value
        resuming.yield()
        #expect(try await again.value == .canceled(restoredEmailId: try #require(submission.emailId)))
        try await f.settle()
        #expect(await f.drafts() == 1)
        #expect(await f.backend.submissions.isEmpty)
        #expect(try await f.engine.unreportedFailures().map(\.isUnsentEmail) == [true])
    }

    @Test("Mail in Sent stays there unless it is known to have been an undo send's")
    func unknownKind() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        // No sync: the email isn't stored.
        _ = try await f.engine.flushOutbox()
        let submission = try #require(await f.standing().first)
        let emailId = try #require(submission.emailId)
        #expect(try await f.db.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM emails") } == 0)
        await f.lose(.connection)
        _ = try? await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        await f.reconnect()
        await f.backend.refile(emailId, to: ["mb-sent"])
        await f.backend.patchElsewhere(emailId, ["keywords/$draft": .null])
        _ = try await f.engine.flushOutbox()
        #expect(await f.backend.emails[emailId]?.mailboxIds == ["mb-sent": true])
    }

    enum Trouble: CaseIterable { case changing, refused, failing }

    @Test("A send waits for its cancel, and what goes wrong with that is the cancel's", arguments: Trouble.allCases)
    func waitsForCancel(trouble: Trouble) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        try await f.sync()
        let submission = try #require(await f.standing().first)
        await f.lose(.connection)
        _ = try? await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        await f.reconnect()

        let moves = Mutex(0)
        await f.backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/set" else { return nil }
            let n = moves.withLock { $0 += 1; return $0 }
            switch trouble {
            case .changing:
                await backend.setEmailState("busy-\(n)")
                return nil
            case .refused, .failing:
                return InvocationResponse(
                    name: "error", arguments: ["type": .string(trouble == .refused ? "forbidden" : "serverFail")],
                    callId: call.callId
                )
            }
        }
        for n in 1...3 {
            _ = try await f.engine.flushOutbox()
            // Nor does asking again before its time do anything.
            _ = try await f.engine.flushOutbox()
            #expect(moves.withLock { $0 } == n * (trouble == .changing ? 5 : 1))
            #expect(try await f.engine.outbox.delayUntilNextAttempt() ?? 0 > 1)
            f.clock.advance(6000)
        }
        let rows = try await f.db.reader.read {
            try Row.fetchAll($0, sql: "SELECT state, retryCount FROM pending_mutations ORDER BY mutationType")
                .map { "\($0["state"] as String) \($0["retryCount"] as Int)" }
        }
        #expect(rows == ["needsReconcile 3", "needsReconcile 0"])
        await f.backend.setCustomMethodHandler(nil)
        try await f.settle()
        #expect(await f.drafts() == 1)
        #expect(await f.standing().isEmpty)
        #expect(try await f.engine.unreportedFailures().map(\.undo) == [.canceled])
    }

    @Test("A reschedule that got no further than a cancel without an answer is told of once", arguments: [true, false])
    func rescheduleCut(isLookedUp: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        try await f.sync()
        if isLookedUp { _ = try await f.engine.flushOutbox() }
        let submission = try #require(await f.standing().first)
        await f.lose(.connection)
        await #expect(throws: (any Error).self) {
            _ = try await f.engine.submissionManager.cancelToReschedule(
                submissionId: submission.id, identityId: "id-1", address: "david@example.com",
                hold: OutcomeHold(on: f.engine.outbox)
            )
        }
        await f.reconnect()
        await f.relaunch()
        try await f.settle()

        #expect(await f.standing().isEmpty)
        #expect(await f.drafts() == 1)
        let told = try await f.engine.unreportedFailures()
        #expect(told.map(\.isUnsentEmail) == [true])
        #expect(told.map(\.draftId) == [submission.emailId])
        #expect(told.allSatisfy { $0.undo == nil && $0.unconfirmedSubject == nil })
        try await f.engine.acknowledgeFailures(ids: told.flatMap(\.ids))
        try await f.settle()
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("Sent again before the cancel of a cut-off reschedule is finished, only that send is told of", arguments: [true, false])
    func rescheduleCutAndSentAgain(isRefused: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        // The email is in Drafts, from where the user schedules it again, and thinks better of it.
        let again = f.draft("draft-2", serverEmailId: try await f.rescheduleCut())
        if isRefused {
            await f.backend.setCustomMethodHandler { call, _ in
                guard ["Email/set", "EmailSubmission/set"].contains(call.name),
                      let create = call.arguments["create"]?.objectValue
                else { return nil }
                return InvocationResponse(name: call.name, arguments: [
                    "accountId": .string("acc-test"),
                    "notCreated": .object(create.mapValues { _ in .object(["type": .string("forbidden")]) }),
                ], callId: call.callId)
            }
            await #expect(throws: (any Error).self) {
                try await f.engine.submissionManager.send(draft: again, mode: f.later)
            }
        } else {
            try await f.sendUnanswered(again)
            _ = try await f.engine.flushOutbox()
            let second = try #require(await f.standing().first)
            guard case .canceled = try await f.engine.submissionManager.cancelSubmission(submissionId: second.id) else {
                Issue.record("Expected it to be canceled")
                return
            }
        }
        try await f.settle()

        #expect(await f.standing().isEmpty)
        #expect(await f.drafts() == 1)
        let told = try await f.engine.unreportedFailures()
        #expect(told.map(\.draftId) == (isRefused ? ["draft-2"] : []))
    }

    @Test("Sent and synced while a canceled email is looked at, it is neither put back in Drafts nor called unsent",
          arguments: [true, false])
    func syncedDuringLook(isScheduled: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        _ = try await f.engine.submissionManager.send(
            draft: f.draft(), mode: isScheduled ? f.later : .undoSend(holdForSeconds: 60)
        )
        try await f.sync()
        let submission = try #require(await f.standing().first)
        let emailId = try #require(submission.emailId)
        await f.cancelElsewhere(destroys: false)
        await f.backend.setEmailState("web-1")
        let isFirst = Mutex(true)
        await f.backend.setResponseGate { [backend = f.backend, engine = f.engine] request in
            // The email has been fetched.
            guard request.methodCalls.contains(where: { $0.name == "EmailSubmission/query" }),
                  isFirst.withLock({ defer { $0 = false }; return $0 })
            else { return }
            await backend.patchElsewhere(emailId, [
                "mailboxIds/mb-drafts": .null, "mailboxIds/mb-sent": .bool(true), "keywords/$draft": .null,
            ])
            await backend.setEmailState("web-2")
            _ = try await engine.deltaSync.performDeltaSync()
        }
        let result = try await f.engine.submissionManager.cancelToReschedule(
            submissionId: submission.id, identityId: "id-1", address: "david@example.com"
        )
        #expect(!isFirst.withLock { $0 })
        #expect(result == .noLongerScheduled)
        #expect(try await f.stored(emailId) == ["mb-sent"])
        #expect(try await f.engine.unreportedFailures().isEmpty)
        try await f.settle()
        #expect(try await f.stored(emailId) == ["mb-sent"])
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("Moved to Trash before a cut-off reschedule is finished, it stays there")
    func trashedDuringCancel() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        let emailId = try await f.rescheduleCut()
        _ = try await f.engine.outbox.moveToTrash(emailIds: [emailId])
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set" { throw URLError(.networkConnectionLost) }
            return nil
        }
        _ = try await f.engine.flushOutbox()
        #expect(try await f.rows("cancelSubmission") == 0)
        #expect(try await f.stored(emailId) == ["mb-trash"])
        try await f.sync()
        #expect(try await f.stored(emailId) == ["mb-trash"])

        await f.backend.setCustomMethodHandler(nil)
        try await f.settle()
        #expect(await f.backend.emails[emailId]?.mailboxIds == ["mb-trash": true])
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    enum Removal: CaseIterable {
        case trash, spam, move

        var mailboxId: String {
            switch self {
            case .trash: "mb-trash"
            case .spam: "mb-junk"
            case .move: "mb-work"
            }
        }
    }

    @Test("Moved away before a cut-off cancel is finished, it is only where the user put it",
          arguments: Loss.allCases, Removal.allCases)
    func removedAfterCutCancel(loss: Loss, removal: Removal) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        _ = try await f.engine.submissionManager.send(draft: f.draft(), mode: f.later)
        try await f.sync()
        let submission = try #require(await f.standing().first)
        await f.lose(loss)
        _ = try? await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        // If it was finished after all, the phone shows it in Drafts.
        let place = try #require(try await f.stored(submission.emailId ?? "")?.first)
        try await Fixture.remove(submission.emailId, from: place, by: removal, with: f.engine)
        await f.backend.setCustomMethodHandler(nil)
        await f.reconnect()
        try await f.settle()
        try await f.expectOnly(submission.emailId, in: removal)
        // The server never heard of it, and the user was told so.
        #expect(await f.standing().count == (loss == .request ? 1 : 0))
    }

    @Test("Moved away while the server is asked to cancel, it is only where the user put it", arguments: Removal.allCases)
    func removedDuringCancel(removal: Removal) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        _ = try await f.engine.submissionManager.send(draft: f.draft(), mode: f.later)
        try await f.sync()
        let submission = try #require(await f.standing().first)
        let engine = f.engine
        let isFirst = Mutex(true)
        await f.backend.setResponseGate { request in
            guard request.methodCalls.contains(where: {
                $0.name == "EmailSubmission/set" && $0.arguments["update"] != nil
            }), isFirst.withLock({ defer { $0 = false }; return $0 }) else { return }
            try await Fixture.remove(submission.emailId, by: removal, with: engine)
        }
        _ = try await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        #expect(try await f.stored(submission.emailId ?? "") == [removal.mailboxId], "Nor shown elsewhere meanwhile")
        await f.backend.setResponseGate(nil)
        try await f.settle()
        try await f.expectOnly(submission.emailId, in: removal)
    }

    enum Meantime: CaseIterable { case replaced, replacedAndSent, discarded }

    @Test("Replaced or discarded before the cancel of a cut-off reschedule is finished, only a copy that stays is told of",
          arguments: Meantime.allCases)
    func replacedDuringCancel(what: Meantime) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        let emailId = try await f.rescheduleCut()
        // Compose has it open.
        let draft = f.draft("draft-2", serverEmailId: emailId)
        _ = try await f.engine.draftSync.saveLocalDraft(draft)
        // Nothing is heard of the cancel, nor is the old copy removed, before that is done.
        let isDone = Mutex(false)
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "EmailSubmission/get" && !isDone.withLock({ $0 }) || call.arguments["destroy"] != nil {
                throw URLError(.networkConnectionLost)
            }
            return nil
        }
        var copy: String?
        if what == .discarded {
            try await f.engine.draftSync.discardDraft(clientId: "draft-2")
        } else {
            copy = try await f.engine.draftSync.syncDraftNow(clientId: "draft-2")
            #expect(copy != nil && copy != emailId)
        }
        if what == .replacedAndSent {
            _ = try await f.engine.submissionManager.send(draft: draft, mode: f.later, isOffline: true)
        }
        #expect(try await f.rows("cancelSubmission") == 1)
        isDone.withLock { $0 = true }
        f.clock.advance(6000)
        _ = try await f.engine.flushOutbox()
        #expect(try await f.rows("cancelSubmission") == 0)
        #expect(try await f.rows("submitEmail", state: "failed") == (what == .replaced ? 1 : 0))
        await f.backend.setCustomMethodHandler(nil)
        try await f.settle()
        #expect(await f.drafts() == (what == .replaced ? 1 : 0))
        #expect(await f.standing().count == (what == .replacedAndSent ? 1 : 0))
        #expect(try await f.engine.unreportedFailures().map(\.draftId) == (what == .replaced ? [copy] : []))
    }

    @Test("A draft without a server copy has nothing to do with the cancel of an email that isn't known")
    func unknownEmailIsNoMatch() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.db.writer.write {
            try EmailSubmissionRecord(
                accountId: "acc-test", id: "sub-1", identityId: "id-1", emailId: "", undoStatus: "pending"
            ).save($0)
        }
        _ = try await f.engine.outbox.noteCancel(of: "sub-1", emailId: "", isToBeSentAgain: true)
        _ = try await f.engine.submissionManager.send(draft: f.draft(serverEmailId: ""), mode: f.later, isOffline: true)
        let payload = try await f.db.reader.read {
            try String.fetchOne($0, sql: "SELECT payloadJson FROM pending_mutations WHERE mutationType = 'cancelSubmission'")
        }
        let cancel = try #require(StorageJSON.decode(CancelSubmissionPayload.self, from: payload ?? ""))
        #expect(cancel.isToBeSentAgain && cancel.isUnsentSettled == nil)
    }

    @Test("A cancel without an answer is looked into by itself, however little else there is to do")
    func pickedUp() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        _ = try await f.engine.flushOutbox()
        try await f.sync()
        let submission = try #require(await f.standing().first)
        let engine = f.engine
        let isFirst = Mutex(true)
        // A sync and a flush that hear of it before the answer is given up.
        await f.backend.setResponseGate { request in
            guard isFirst.withLock({ $0 }) else { throw URLError(.networkConnectionLost) }
            guard request.methodCalls.contains(where: { $0.name == "EmailSubmission/set" }) else { return }
            _ = try? await engine.deltaSync.performDeltaSync()
            _ = try? await engine.flushOutbox()
            isFirst.withLock { $0 = false }
            throw URLError(.networkConnectionLost)
        }
        _ = try? await engine.submissionManager.cancelSubmission(submissionId: submission.id)
        #expect(try await engine.outbox.delayUntilNextAttempt() == 0)
        #expect(await engine.outbox.hasUnsentChanges())
        _ = try? await engine.flushOutbox()
        // Still cut off.
        #expect(try await engine.outbox.delayUntilNextAttempt() ?? 0 > 1)

        await f.reconnect()
        await f.backend.refuseNextChange()
        f.clock.advance(6000)
        _ = try await engine.flushOutbox()
        #expect(await f.drafts() == 0)
        #expect(try await engine.outbox.delayUntilNextAttempt() ?? 0 > 1)

        f.clock.advance(6000)
        _ = try await engine.flushOutbox()
        #expect(await f.drafts() == 1)
        #expect(try await engine.outbox.delayUntilNextAttempt() == nil)
    }

    @Test("Another send to the same people is never taken for the one canceled", arguments: [true, false])
    func guessed(hasArrived: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        for id in await f.backend.emails.keys { await f.backend.destroyEmail(id) }
        try await f.sync()
        let first = try #require(await f.standing().first)
        let mutationId: String
        if hasArrived {
            mutationId = try await f.sendUnanswered(f.draft("draft-2"))
        } else {
            await f.lose(.request)
            let sent = try await f.engine.submissionManager.send(draft: f.draft("draft-2"), mode: f.later)
            guard case .queuedOffline(let id) = sent.state else { Issue.record("Answered"); return }
            mutationId = id
        }

        await f.lose(.request)
        _ = try? await f.engine.submissionManager.cancelSubmission(submissionId: first.id)
        _ = try await f.engine.submissionManager.cancelSubmission(submissionId: first.id)
        #expect(try await f.localDrafts() == ["draft-1", "draft-2"])
        if hasArrived {
            _ = try await f.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)
            await f.engine.submissionManager.waitForOwnFlushes()
        }
        try await f.settle()
        #expect(await f.standing().isEmpty)
        #expect(try await f.localDrafts() == ["draft-1", "draft-2"])
        let told = try await f.engine.unreportedFailures()
        #expect(told.first { $0.draftId == "draft-2" }?.undo == (hasArrived ? .canceled : nil))
        #expect(Set(told.map(\.draftId)) == ["draft-1", "draft-2"])
    }

    @Test("Submitted by another client while being prepared, it isn't submitted again", arguments: [true, false])
    func submittedElsewhere(isPrepared: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        await f.backend.putEmail(Email(
            id: "e-1", threadId: "t-1", mailboxIds: ["mb-drafts": true], keywords: ["$draft": true],
            messageId: ["m-1@example.com"], subject: "Lunch"
        ))
        // Its last identity was refused, so the current ones are fetched first.
        var payload = SubmitEmailPayload(
            emailCreationId: "send-1", existingServerEmailId: "e-1", identityId: "id-1", identityEmail: "david@example.com",
            rcptTo: ["alice@example.com"], messageIdHeader: "m-1@example.com",
            sendMode: .scheduled(sendAt: f.clock.now().addingTimeInterval(24 * 3600)),
            draftsMailboxId: "mb-drafts", sentMailboxId: "mb-sent", scheduledMailboxId: "mb-scheduled"
        )
        payload.refusedIdentityId = "gone"
        _ = try await f.engine.outbox.enqueueSubmitEmail(payload: payload)
        let engine = f.engine
        let isFirst = Mutex(true)
        await f.backend.setCustomMethodHandler { call, backend in
            guard call.name == "Identity/get", isFirst.withLock({ defer { $0 = false }; return $0 }) else { return nil }
            await backend.putSubmission(EmailSubmission(id: "web-1", identityId: "id-1", emailId: "e-1", undoStatus: .pending))
            await backend.patchElsewhere("e-1", ["mailboxIds/mb-scheduled": .bool(true), "mailboxIds/mb-drafts": .null])
            await backend.setSubmissionState("web")
            await backend.setCannotCalculateChanges(["Email/changes", "EmailSubmission/changes"])
            _ = try await engine.deltaSync.performDeltaSync()
            await backend.setCannotCalculateChanges(["Email/changes"])
            if !isPrepared { throw URLError(.networkConnectionLost) }
            return nil
        }
        try await f.settle()
        #expect(isFirst.withLock { !$0 })
        #expect(await f.standing().map(\.id) == ["web-1"])
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("What is left of the canceled submission is no sign that the mail was sent again", arguments: Loss.allCases, [true, false])
    func rescheduledUnanswered(loss: Loss, isKnown: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        try await f.sync()
        if isKnown { _ = try await f.engine.flushOutbox() }
        let first = try #require(await f.standing().first)
        // Its second step fails, so the canceled submission stays.
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "EmailSubmission/set", call.arguments["destroy"] != nil { throw URLError(.networkConnectionLost) }
            return nil
        }
        let hold = OutcomeHold(on: f.engine.outbox)
        _ = try await f.engine.submissionManager.cancelToReschedule(
            submissionId: first.id, identityId: "id-1", address: "david@example.com", hold: hold
        )
        await f.backend.setCustomMethodHandler(nil)
        #expect(await f.backend.submissions[first.id]?.undoStatus == .canceled)

        await f.lose(loss)
        _ = try await f.engine.submissionManager.send(
            draft: f.draft("draft-2", serverEmailId: first.emailId),
            mode: .scheduled(sendAt: f.clock.now().addingTimeInterval(48 * 3600)), hold: hold
        )
        await f.engine.submissionManager.waitForOwnFlushes()
        await f.reconnect()
        await f.relaunch()
        try await f.settle()
        #expect(await f.standing().count == 1)
        #expect(await f.drafts() == 0)
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("With the email deleted, the recipients tell which send may be meant")
    func emailGone() async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        try await f.sendUnanswered()
        for id in await f.backend.emails.keys { await f.backend.destroyEmail(id) }
        try await f.sync()
        // To someone else, and it never arrived.
        var other = f.draft("draft-2")
        other.toJson = StorageJSON.encode([EmailAddressValue(email: "bob@example.com")])
        await f.lose(.request)
        _ = try await f.engine.submissionManager.send(draft: other, mode: f.later)

        let submission = try #require(await f.standing().first)
        _ = try await f.engine.submissionManager.cancelSubmission(submissionId: submission.id)
        try await f.settle()
        #expect(await f.standing().map { $0.envelope?.rcptTo.map(\.email) } == [["bob@example.com"]])
        #expect(try await f.engine.unreportedFailures().compactMap(\.unconfirmedSubject) == ["Lunch"])
    }

    @Test("A held send that never arrived, or wasn't submitted, still goes out by itself", arguments: [true, false], [true, false])
    func lost(isEmailMade: Bool, isScheduled: Bool) async throws {
        let f = try await Fixture()
        defer { Task { [backend = f.backend] in await backend.teardown() } }
        if isEmailMade {
            await f.backend.setCustomMethodHandler { call, _ in
                if call.name == "EmailSubmission/set" { throw URLError(.networkConnectionLost) }
                return nil
            }
        } else {
            await f.lose(.request)
        }
        _ = try await f.engine.submissionManager.send(
            draft: f.draft(), mode: isScheduled ? f.later : .undoSend(holdForSeconds: 60)
        )
        await f.backend.setCustomMethodHandler(nil)
        if !isEmailMade {
            // Another goes through meanwhile.
            _ = try await f.engine.submissionManager.send(draft: f.draft("draft-2"), mode: .immediate)
        }
        try await f.settle()
        #expect(await f.standing().count == (isEmailMade ? 1 : 2))
        #expect(await f.drafts() == 0)
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }
}

extension MockJMAPBackend {
    /// Another client cancels every held send, which moves its email back to Drafts.
    fileprivate func cancelElsewhere(destroys: Bool) {
        for held in submissions.values where held.undoStatus == .pending {
            if destroys {
                removeSubmission(held.id)
            } else {
                putSubmission(EmailSubmission(
                    id: held.id, identityId: held.identityId, emailId: held.emailId, threadId: held.threadId,
                    envelope: held.envelope, sendAt: held.sendAt, undoStatus: .canceled
                ))
            }
            if let emailId = held.emailId {
                patchElsewhere(emailId, [
                    "mailboxIds/mb-scheduled": .null, "mailboxIds/mb-drafts": .bool(true), "keywords/$draft": .bool(true),
                ])
            }
        }
        setSubmissionState("x-\(submissionState)")
    }
}
