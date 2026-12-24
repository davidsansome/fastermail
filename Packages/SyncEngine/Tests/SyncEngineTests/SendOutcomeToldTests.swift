import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// What whoever asked for a send shows themselves is told once, and by the banner if the app ends before that.
@Suite("Telling how a send went")
struct SendOutcomeToldTests {
    private struct Fixture {
        let backend = MockJMAPBackend()
        let db: AppGroupDatabase
        var engine: SyncEngine

        init() async throws {
            await backend.seedDefaultMailboxes()
            db = try AppGroupDatabase.openInMemory()
            engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: db)
            _ = try await engine.bootstrap()
            await engine.stopListening()
        }

        /// As after the app was ended.
        mutating func relaunch() async {
            engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: db)
        }

        var draft: LocalDraftRecord {
            LocalDraftRecord(
                accountId: "acc-test", clientId: "draft-1", identityId: "id-1", subject: "Lunch",
                toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]), bodyMarkdown: "Hello"
            )
        }

        func refuse(_ method: String?) async {
            await backend.setCustomMethodHandler { call, _ in
                guard call.name == method, let create = call.arguments["create"]?.objectValue else { return nil }
                return InvocationResponse(name: call.name, arguments: [
                    "accountId": .string("acc-test"),
                    "notCreated": .object(create.mapValues { _ in .object(["type": .string("forbidden")]) }),
                ], callId: call.callId)
            }
        }

        func hold() -> OutcomeHold { OutcomeHold(on: engine.outbox) }

        @discardableResult
        func send(
            _ mode: ComposeSendMode = .immediate, _ draft: LocalDraftRecord? = nil,
            undo: UndoableSend? = nil, hold: OutcomeHold? = nil
        ) async throws -> SendSubmissionResult {
            try await engine.submissionManager.send(draft: draft ?? self.draft, mode: mode, undo: undo, hold: hold)
        }

        /// A scheduled send, canceled to be scheduled again. Returns the draft to do that with.
        func canceled(_ hold: OutcomeHold?) async throws -> LocalDraftRecord {
            let sent = try await send(.scheduled(sendAt: Date().addingTimeInterval(3600)))
            guard case .submittedOnline(let submissionId, let emailId) = sent.state else {
                throw SyncEngineError.invalidOperation("Expected it to be scheduled")
            }
            let result = try await engine.submissionManager.cancelToReschedule(
                submissionId: submissionId, identityId: "id-1", address: "david@example.com", hold: hold
            )
            #expect(result == .canceled(restoredEmailId: emailId))
            var again = draft
            again.clientId = "draft-2"
            again.serverEmailId = emailId
            return again
        }

        /// The drafts the banner would call not sent.
        func unsent() async throws -> [String?] {
            try await engine.unreportedFailures().filter(\.isUnsentEmail).map(\.draftId)
        }

        func breakWrites(to table: String, _ isBroken: Bool) async throws {
            try await db.writer.write {
                try $0.execute(sql: isBroken ? """
                    CREATE TRIGGER broken BEFORE INSERT ON \(table) BEGIN SELECT RAISE(ABORT, 'broken'); END
                    """ : "DROP TRIGGER broken")
            }
        }
    }

    private static let later = ComposeSendMode.scheduled(sendAt: Date().addingTimeInterval(7200))

    @Test("A refused send is left to Compose, and to the banner of the next launch if Compose didn't get to it",
          arguments: ["Email/set", "EmailSubmission/set"], [true, false])
    func refused(method: String, isTold: Bool) async throws {
        var f = try await Fixture()
        await f.refuse(method)
        let hold = f.hold()
        await #expect(throws: (any Error).self) { try await f.send(hold: hold) }
        #expect(try await f.unsent() == [])
        #expect(try await hold.isAnythingUntold())
        if isTold { try await hold.callerHasTold() }

        await f.relaunch()
        #expect(try await f.unsent() == (isTold ? [] : ["draft-1"]))
        withExtendedLifetime(hold) {}
    }

    @Test("What its caller didn't tell is the banner's as soon as the operation ends, even if saving a copy fails")
    func endsWithOperation() async throws {
        let f = try await Fixture()
        await f.refuse("Email/set")
        let ends = Mutex(0)
        var hold: OutcomeHold? = OutcomeHold(on: f.engine.outbox) { ends.withLock { $0 += 1 } }
        await #expect(throws: (any Error).self) { try await f.send(hold: hold) }
        try await f.breakWrites(to: "local_drafts", true)
        var copy = f.draft
        copy.clientId = "draft-2"
        await #expect(throws: (any Error).self) {
            try await f.engine.draftSync.saveLocalDraft(copy, replacing: "draft-1")
        }
        try await f.breakWrites(to: "local_drafts", false)
        #expect(try await f.unsent() == [])
        #expect(ends.withLock { $0 } == 0)

        hold = nil
        #expect(ends.withLock { $0 } == 1)
        #expect(f.engine.outbox.heldRows.withLock { $0.isEmpty })
        #expect(try await f.unsent() == ["draft-1"])
    }

    @Test("Without anyone to tell it, a refused send is the banner's")
    func nobodyTells() async throws {
        let f = try await Fixture()
        await f.refuse("Email/set")
        await #expect(throws: (any Error).self) { try await f.send() }
        #expect(try await f.unsent() == ["draft-1"])
    }

    @Test("An error while noting that it was told leaves it to be told")
    func errorIsNotTold() async throws {
        let f = try await Fixture()
        await f.refuse("Email/set")
        var hold: OutcomeHold? = f.hold()
        await #expect(throws: (any Error).self) { try await f.send(hold: hold) }
        try await f.db.writer.write {
            try $0.execute(sql: """
                CREATE TRIGGER broken BEFORE UPDATE ON pending_mutations BEGIN SELECT RAISE(ABORT, 'broken'); END
                """)
        }
        await #expect(throws: (any Error).self) { try await hold?.callerHasTold() }
        try await f.breakWrites(to: "pending_mutations", false)
        hold = nil
        #expect(try await f.unsent() == ["draft-1"])
    }

    @Test("The banner offers the copy Compose has made of the draft, if that is as far as it got")
    func refusedAndCopied() async throws {
        let f = try await Fixture()
        await f.refuse("EmailSubmission/set")
        var hold: OutcomeHold? = f.hold()
        await #expect(throws: (any Error).self) { try await f.send(hold: hold) }
        var copy = f.draft
        copy.clientId = "draft-2"
        _ = try await f.engine.draftSync.saveLocalDraft(copy, replacing: "draft-1")
        _ = try await f.engine.draftSync.syncDraftNow(clientId: "draft-2")
        #expect(try await f.unsent() == [])
        hold = nil
        #expect(try await f.unsent() == ["draft-2"])
    }

    @Test("A draft refused twice before the first was told is told of once")
    func refusedTwice() async throws {
        let f = try await Fixture()
        await f.refuse("Email/set")
        await #expect(throws: (any Error).self) { try await f.send() }
        let hold = f.hold()
        await #expect(throws: (any Error).self) { try await f.send(hold: hold) }
        try await hold.callerHasTold()
        #expect(try await f.unsent() == [])
    }

    @Test("A refused send that is undone is not told of")
    func undoneThenRefused() async throws {
        let f = try await Fixture()
        await f.refuse("Email/set")
        let undo = UndoableSend()
        await #expect(throws: (any Error).self) { try await f.send(undo: undo) }
        #expect(try await f.engine.submissionManager.undoSend(undo, draft: f.draft) == .canceledOffline)
        #expect(try await f.unsent() == [])
    }

    enum Next: CaseIterable { case nothing, sent, refused, uploadedAndSent, uploadedWhileSending, uploadedAndDiscarded }

    /// An upload gives the draft another server copy than the one the cancel was recorded for.
    @Test("A send canceled to be scheduled again is told of as not sent, unless it is sent or discarded",
          arguments: Next.allCases, [true, false])
    func rescheduled(next: Next, isBySameOperation: Bool) async throws {
        let f = try await Fixture()
        var hold: OutcomeHold? = f.hold()
        let again = try await f.canceled(hold)
        #expect(try await f.unsent() == [])
        if !isBySameOperation {
            hold = nil
            #expect(try await f.unsent() == [again.serverEmailId])
        }

        if next == .uploadedAndSent || next == .uploadedAndDiscarded {
            _ = try await f.engine.draftSync.saveLocalDraft(again)
            let replacement = try await f.engine.draftSync.syncDraftNow(clientId: "draft-2")
            #expect(replacement != again.serverEmailId)
            #expect(try await f.unsent() == (isBySameOperation ? [] : [replacement]))
        }
        switch next {
        case .nothing: break
        case .sent, .uploadedAndSent: try await f.send(Self.later, again, hold: hold)
        case .refused:
            await f.refuse("Email/set")
            await #expect(throws: (any Error).self) { try await f.send(Self.later, again, hold: hold) }
        case .uploadedWhileSending:
            // The app goes to the background while the identities are being asked for.
            try await f.db.writer.write { try $0.execute(sql: "DELETE FROM identities") }
            let engine = f.engine
            await f.backend.setResponseGate {
                guard $0.methodCalls.contains(where: { $0.name == "Identity/get" }) else { return }
                await engine.draftSync.finishPendingSyncs(until: .now + .seconds(5))
                _ = try? await engine.flushOutbox()
                let copy = try await f.db.reader.read {
                    try String.fetchOne($0, sql: "SELECT serverEmailId FROM local_drafts WHERE clientId = 'draft-2'")
                }
                #expect(copy != again.serverEmailId)
            }
            try await f.send(Self.later, again, hold: hold)
        case .uploadedAndDiscarded: try await f.engine.draftSync.discardDraft(clientId: "draft-2")
        }
        hold = nil

        let expected: [String?] = switch next {
        case .nothing: [again.serverEmailId]
        case .refused: ["draft-2"]
        default: []
        }
        #expect(try await f.unsent() == expected)
        #expect(f.engine.outbox.heldRows.withLock { $0.isEmpty })
    }

    @Test("Canceled to be scheduled again, and then deleted, sent or replaced by another client")
    func rescheduledElsewhere() async throws {
        let f = try await Fixture()
        let emailId = try #require(try await f.canceled(nil).serverEmailId)
        func isTold(_ sql: String) async throws -> Bool {
            try await f.db.writer.write { db in
                try db.execute(sql: sql, arguments: [emailId])
            }
            return try await !f.unsent().isEmpty
        }
        // Not known what became of it.
        #expect(try await !isTold("UPDATE emails SET id = 'x' WHERE id = ?"))
        #expect(try await isTold("UPDATE emails SET id = ? WHERE id = 'x'"))
        #expect(try await !isTold("UPDATE emails SET keywordsJson = '{}' WHERE id = ?"))
    }

    enum Elsewhere: CaseIterable { case scheduled, sentLater, sent, canceledToo, archived }

    @Test("Canceled to be scheduled again, and then scheduled or sent by another client: not called a draft",
          arguments: Elsewhere.allCases, [true, false])
    func scheduledElsewhere(what: Elsewhere, hasLocalCopy: Bool) async throws {
        let f = try await Fixture()
        let again = try await f.canceled(nil)
        let emailId = try #require(again.serverEmailId)
        #expect(try await f.unsent() == [emailId])
        if hasLocalCopy { try await f.db.writer.write { try again.insert($0) } }

        func move(to role: String) async throws {
            try await f.db.writer.write { db in
                try db.execute(
                    sql: """
                        UPDATE emails SET mailboxIdsJson = json_object((SELECT id FROM mailboxes WHERE role = ?), json('true'))
                        WHERE id = ?
                        """,
                    arguments: [role, emailId]
                )
            }
        }
        func submit(_ status: SubmissionUndoStatus) async throws {
            try await f.db.writer.write {
                try EmailSubmissionRecord(
                    accountId: "acc-test", id: "sub-other", identityId: "id-1", emailId: emailId,
                    undoStatus: status.rawValue
                ).save($0)
            }
        }
        // `$draft` stays while it is scheduled.
        switch what {
        case .scheduled:
            try await move(to: "scheduled")
            // Its submission comes later: nothing is said, and it isn't settled either.
            #expect(try await f.unsent() == [])
            try await move(to: "drafts")
            #expect(try await f.unsent() == [emailId])
            try await move(to: "scheduled")
            try await submit(.pending)
        case .sentLater: try await submit(.pending)
        case .sent: try await move(to: "sent")
        case .canceledToo: try await submit(.canceled)
        case .archived: try await move(to: "archive")
        }
        let isStillDraft = what == .canceledToo || what == .archived
        #expect(try await f.unsent() == (isStillDraft ? [emailId] : []))
        // Settled for good.
        try await f.db.writer.write { try $0.execute(sql: "DELETE FROM email_submissions") }
        try await move(to: "drafts")
        #expect(try await f.unsent() == (isStillDraft ? [emailId] : []))
    }

    @Test("Canceled elsewhere before the phone heard of it, and then here to be scheduled again: told of as not sent once",
          arguments: [(ComposeSendMode.undoSend(holdForSeconds: 60), false), (.undoSend(holdForSeconds: 60), true), (later, false)])
    func alreadyCanceledElsewhere(mode: ComposeSendMode, staysInSent: Bool) async throws {
        var f = try await Fixture()
        let sent = try await f.send(mode)
        guard case .submittedOnline(let submissionId, let emailId) = sent.state else {
            Issue.record("Expected it to be held")
            return
        }
        let held = try #require(await f.backend.submissions[submissionId])
        await f.backend.putSubmission(EmailSubmission(
            id: submissionId, identityId: held.identityId, emailId: emailId, threadId: held.threadId,
            envelope: held.envelope, sendAt: held.sendAt, undoStatus: .canceled
        ))
        await f.backend.patchElsewhere(emailId, [
            "mailboxIds/mb-scheduled": .null, "mailboxIds/mb-sent": staysInSent ? .bool(true) : .null,
            "mailboxIds/mb-drafts": .bool(true), "keywords/$draft": .bool(true),
        ])

        let result = try await f.engine.submissionManager.cancelToReschedule(
            submissionId: submissionId, identityId: "id-1", address: "david@example.com", hold: nil
        )
        #expect(result == .canceled(restoredEmailId: emailId))
        if staysInSent {
            let mailboxIds = try await f.db.reader.read {
                try EmailFlags.fetch(accountId: "acc-test", ids: [emailId], in: $0).first?.mailboxIds
            }
            #expect(mailboxIds == ["mb-drafts", "mb-sent"])
        }
        // The app ends before it is sent again, and tells before it syncs.
        await f.relaunch()
        let failures = try await f.engine.unreportedFailures()
        #expect(failures.filter(\.isUnsentEmail).map(\.draftId) == [emailId])
        try await f.engine.acknowledgeFailures(ids: failures.flatMap(\.ids))

        await f.relaunch()
        _ = try await f.engine.deltaSync.performDeltaSync()
        #expect(try await f.unsent() == [])
        let isDraft = try await f.db.reader.read {
            let email = try EmailFlags.fetch(accountId: "acc-test", ids: [emailId], in: $0).first
            return email?.mailboxIds == (staysInSent ? ["mb-drafts", "mb-sent"] : ["mb-drafts"]) && email?.keywords["$draft"] == true
        }
        #expect(isDraft)
    }

    @Test("What can be told changes with an upload or an email's arrival, though the row doesn't")
    func observed() async throws {
        let f = try await Fixture()
        let emailId = try #require(try await f.canceled(nil).serverEmailId)
        func told() async throws -> [String?] {
            try await f.db.reader.read { try MutationOutbox.untoldOutcomes(accountId: "acc-test", in: $0) }
                .failures.map(\.draftId)
        }
        #expect(try await told() == [emailId])
        try await f.db.writer.write { try $0.execute(sql: "UPDATE emails SET id = 'x' WHERE id = ?", arguments: [emailId]) }
        #expect(try await told() == [])
        try await f.db.writer.write { try $0.execute(sql: "UPDATE emails SET id = ? WHERE id = 'x'", arguments: [emailId]) }
        #expect(try await told() == [emailId])
    }

    @Test("A cancel that couldn't be recorded holds nothing back")
    func cancelNotRecorded() async throws {
        let f = try await Fixture()
        let sent = try await f.send(.scheduled(sendAt: Date().addingTimeInterval(3600)))
        guard case .submittedOnline(let submissionId, _) = sent.state else { return }
        try await f.breakWrites(to: "pending_mutations", true)
        var hold: OutcomeHold? = f.hold()
        await #expect(throws: (any Error).self) {
            try await f.engine.submissionManager.cancelToReschedule(
                submissionId: submissionId, identityId: "id-1", address: "david@example.com", hold: hold
            )
        }
        #expect(try await hold?.isAnythingUntold() == false)
        hold = nil
        #expect(f.engine.outbox.heldRows.withLock { $0.isEmpty })
    }

    @Test("A schedule merely canceled leaves nothing to tell")
    func canceled() async throws {
        let f = try await Fixture()
        let sent = try await f.send(.scheduled(sendAt: Date().addingTimeInterval(3600)))
        guard case .submittedOnline(let submissionId, _) = sent.state else { return }
        _ = try await f.engine.submissionManager.cancelSubmission(submissionId: submissionId)
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("How an undo went is told by the banner if its caller didn't", arguments: [true, false])
    func undone(isTold: Bool) async throws {
        let f = try await Fixture()
        // Sent, with Undo knowing only its row.
        let undo = UndoableSend()
        try await f.send(.undoSend(holdForSeconds: 60), undo: undo)
        var hold: OutcomeHold? = f.hold()
        guard case .canceled = try await f.engine.submissionManager.undoSend(undo, draft: f.draft, hold: hold) else {
            Issue.record("Expected it to be canceled")
            return
        }
        #expect(try await f.engine.unreportedFailures().isEmpty)
        if isTold { try await hold?.callerHasTold() }
        hold = nil
        #expect(try await f.engine.unreportedFailures().map(\.undo) == (isTold ? [] : [.canceled]))
    }
}
