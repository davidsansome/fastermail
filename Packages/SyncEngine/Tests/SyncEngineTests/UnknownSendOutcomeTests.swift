import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// What a lookup makes of a send whose answer was lost: sent only on proof, sent again only if it shows the
/// send never happened, and otherwise left to the user.
@Suite("A send whose outcome is unknown")
struct UnknownSendOutcomeTests {
    enum Request: Sendable {
        /// The request never got there.
        case lost
        /// The server did all of it.
        case unanswered
        /// The server created the email, and did not submit it.
        case notSubmitted
    }

    enum Mode: Sendable {
        case immediate, undoSend, scheduled

        var sendMode: ComposeSendMode {
            switch self {
            case .immediate: .immediate
            case .undoSend: .undoSend(holdForSeconds: 60)
            case .scheduled: .scheduled(sendAt: Date(timeIntervalSince1970: 1_750_003_600))
            }
        }
    }

    enum Outcome: Sendable {
        case sent
        case sentAgain
        /// Kept as a draft, saying that it may or may not have gone.
        case unconfirmed
        /// Kept as a draft, saying that the send was canceled.
        case canceled
        /// Canceled and deleted elsewhere: nothing comes back.
        case discarded
    }

    /// What happens on the server, or is known on the phone, before the lookup.
    enum Event: Sendable {
        /// Submissions are deleted and `EmailSubmission/changes` says so.
        case submissionsDestroyed
        /// One that the phone has never heard of is deleted.
        case strangerDestroyed
        /// Another send's, which the phone remembers making, is deleted.
        case otherDestroyed
        /// One for another email, which the phone has too, is deleted.
        case otherEmailsDestroyed
        /// The phone knows of one whose email it has never seen.
        case unplacedDestroyed
        /// `EmailSubmission/changes` lists a new one that is gone before it can be fetched.
        case createdThenGone
        /// The server deletes the submissions and says nothing.
        case submissionsForgotten
        /// A second copy of the draft, newer than the scheduled one.
        case staleDraftCopy
        case emailDeleted
        /// The phone had a record of this send's submission.
        case recorded
        case movedBackToDrafts
        case movedToTrash
        case draftKeywordCleared
        case canceledElsewhere
        case sentCopyDeleted
        case noSubmissionHistory
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let request: Request
        var events: [Event] = []
        var undone = false
        var mode = Mode.immediate
        var hasScheduledMailbox = true
        let outcome: Outcome
    }

    static let cases: [Case] = [
        Case(testDescription: "nothing arrived", request: .lost, outcome: .sentAgain),
        Case(testDescription: "nothing arrived, another email's submission destroyed", request: .lost,
             events: [.otherDestroyed], outcome: .sentAgain),
        Case(testDescription: "nothing arrived, unknown submission destroyed", request: .lost,
             events: [.strangerDestroyed], outcome: .unconfirmed),
        Case(testDescription: "nothing arrived, no submission history", request: .lost,
             events: [.noSubmissionHistory], outcome: .sentAgain),
        Case(testDescription: "left in Drafts", request: .notSubmitted, outcome: .sentAgain),
        Case(testDescription: "left in Drafts, another email's submission destroyed", request: .notSubmitted,
             events: [.otherDestroyed], outcome: .sentAgain),
        Case(testDescription: "left in Drafts, unknown submission destroyed", request: .notSubmitted,
             events: [.strangerDestroyed], outcome: .unconfirmed),
        Case(testDescription: "left in Drafts, no submission history", request: .notSubmitted,
             events: [.noSubmissionHistory], outcome: .unconfirmed),
        Case(testDescription: "$draft cleared by someone else", request: .notSubmitted,
             events: [.draftKeywordCleared], outcome: .unconfirmed),
        Case(testDescription: "draft moved to Trash", request: .notSubmitted,
             events: [.movedToTrash], outcome: .unconfirmed),
        Case(testDescription: "sent", request: .unanswered, outcome: .sent),
        Case(testDescription: "sent, submission deleted", request: .unanswered,
             events: [.submissionsDestroyed], outcome: .sent),
        Case(testDescription: "back in Drafts, its own submission deleted", request: .unanswered,
             events: [.recorded, .movedBackToDrafts, .submissionsDestroyed], outcome: .sent),
        Case(testDescription: "back in Drafts, an unknown submission deleted", request: .unanswered,
             events: [.movedBackToDrafts, .submissionsDestroyed], outcome: .unconfirmed),
        Case(testDescription: "canceled from elsewhere", request: .unanswered,
             events: [.canceledElsewhere, .movedBackToDrafts], outcome: .canceled),
        Case(testDescription: "sent, and the sent copy deleted", request: .unanswered,
             events: [.sentCopyDeleted], outcome: .unconfirmed),
        Case(testDescription: "undone, nothing arrived", request: .lost, undone: true, outcome: .canceled),
        Case(testDescription: "undone, left in Drafts, unknown submission destroyed", request: .notSubmitted,
             events: [.strangerDestroyed], undone: true, outcome: .unconfirmed),
        Case(testDescription: "undone, nothing arrived, unknown submission destroyed", request: .lost,
             events: [.strangerDestroyed], undone: true, outcome: .unconfirmed),
        Case(testDescription: "nothing arrived, another message's submission destroyed", request: .lost,
             events: [.otherEmailsDestroyed], outcome: .sentAgain),
        // A record of a submission says nothing of whose it is while this send's email is unknown.
        Case(testDescription: "sent, record cached, sent copy and submission deleted", request: .unanswered,
             events: [.recorded, .emailDeleted, .submissionsDestroyed], outcome: .unconfirmed),
        Case(testDescription: "sent, record cached, sent copy deleted", request: .unanswered,
             events: [.recorded, .sentCopyDeleted], outcome: .unconfirmed),
        Case(testDescription: "nothing arrived, an unplaced submission destroyed", request: .lost,
             events: [.unplacedDestroyed], outcome: .unconfirmed),
        Case(testDescription: "a submission listed, then not found", request: .lost,
             events: [.createdThenGone], outcome: .unconfirmed),
        Case(testDescription: "scheduled without a Scheduled mailbox, released and forgotten", request: .unanswered,
             events: [.submissionsForgotten], mode: .scheduled, hasScheduledMailbox: false, outcome: .unconfirmed),
        Case(testDescription: "scheduled, with a stale draft copy", request: .unanswered,
             events: [.submissionsForgotten, .staleDraftCopy], mode: .scheduled, outcome: .sent),
        Case(testDescription: "held, canceled and destroyed elsewhere", request: .unanswered,
             events: [.recorded, .movedBackToDrafts, .submissionsDestroyed], mode: .undoSend, outcome: .canceled),
        Case(testDescription: "canceled submission left, but since sent", request: .unanswered,
             events: [.canceledElsewhere, .strangerDestroyed], mode: .undoSend, outcome: .unconfirmed),
        Case(testDescription: "canceled and trashed elsewhere", request: .unanswered,
             events: [.canceledElsewhere, .movedToTrash], mode: .undoSend, outcome: .discarded),
    ]

    private final class Box<Value: Sendable>: Sendable {
        private let value: Mutex<Value>
        init(_ initial: Value) { value = Mutex(initial) }
        var current: Value { value.withLock { $0 } }
        func update(_ change: (inout Value) -> Void) { value.withLock { change(&$0) } }
    }

    private final class Fixture: Sendable {
        let backend = MockJMAPBackend()
        let db: AppGroupDatabase
        let engine: SyncEngine
        let clock = Box(Date(timeIntervalSince1970: 1_750_000_000))
        /// Submissions the server accepted, whatever became of them.
        let accepted = Box(0)

        init(hasScheduledMailbox: Bool = true) async throws {
            await backend.seedDefaultMailboxes()
            if !hasScheduledMailbox { await backend.removeMailbox("mb-scheduled") }
            db = try AppGroupDatabase.openInMemory()
            let clock = self.clock
            engine = SyncEngine(
                accountId: "acc-test",
                client: await backend.makeClient(),
                database: db,
                configuration: SyncEngineConfiguration(now: { clock.current })
            )
            _ = try await engine.bootstrap()
            await engine.waitForOlderMail()
            // Emails are looked up by Message-ID; the mock's `/changes` report nothing.
            await backend.setCannotCalculateChanges(["Email/changes"])
        }

        func send(
            _ request: Request,
            mode: Mode = .immediate,
            clientId: String = "draft-1",
            bcc: [String] = []
        ) async throws -> String {
            switch request {
            case .lost: await backend.setDropNextBeforeCommit(true)
            case .unanswered: await backend.setCommitThenDropNext(true)
            case .notSubmitted: await failSubmissions()
            }
            let accepted = self.accepted
            await backend.setResponseGate { request in
                let creates = request.methodCalls.filter {
                    $0.name == "EmailSubmission/set" && $0.arguments["create"] != nil
                }
                accepted.update { $0 += creates.count }
            }
            let result = try await engine.submissionManager.send(
                draft: LocalDraftRecord(
                    accountId: "acc-test",
                    clientId: clientId,
                    identityId: "id-1",
                    subject: "Lunch",
                    toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
                    bccJson: StorageJSON.encode(bcc.map { EmailAddressValue(email: $0) }),
                    bodyMarkdown: "Hello"
                ),
                mode: mode.sendMode
            )
            guard case .queuedOffline(let mutationId) = result.state else {
                throw SyncEngineError.invalidOperation("Expected an unanswered send")
            }
            await backend.setCustomMethodHandler(nil)
            return mutationId
        }

        func failSubmissions() async {
            await backend.setCustomMethodHandler { call, _ in
                if call.name == "EmailSubmission/set" { throw URLError(.networkConnectionLost) }
                return nil
            }
        }

        func record(_ id: String, emailId: String) async throws {
            try await db.writer.write { db in
                try SyncRecordMapper.submissionRecord(
                    from: EmailSubmission(id: id, identityId: "id-1", emailId: emailId, undoStatus: .pending),
                    accountId: "acc-test",
                    now: Date()
                ).save(db)
            }
        }

        private func patchEmail(mailbox: String, isDraft: Bool) async throws {
            let email = try #require(await backend.emails.values.first)
            await backend.putEmail(Email(
                id: email.id,
                threadId: email.threadId,
                mailboxIds: [mailbox: true],
                keywords: isDraft ? [EmailKeyword.draft: true] : [:],
                messageId: email.messageId,
                subject: email.subject
            ))
        }

        func apply(_ events: [Event]) async throws {
            var created: [String] = []
            var destroyed: [String] = []
            for event in events {
                switch event {
                case .submissionsDestroyed:
                    for id in await backend.submissions.keys {
                        await backend.removeSubmission(id)
                        destroyed.append(id)
                    }
                case .strangerDestroyed:
                    destroyed.append("sub-stranger")
                case .otherDestroyed:
                    try await db.writer.write { db in
                        try MutationOutbox.remember(
                            .emailSubmission, "sub-other", as: "send-other", accountId: "acc-test", now: 0, in: db
                        )
                    }
                    destroyed.append("sub-other")
                case .otherEmailsDestroyed:
                    try await db.writer.write { db in
                        try SyncRecordMapper.emailRecord(
                            from: Email(id: "em-other", threadId: "th-other", messageId: ["other@example.com"]),
                            accountId: "acc-test"
                        ).insert(db)
                    }
                    try await record("sub-other", emailId: "em-other")
                    destroyed.append("sub-other")
                case .unplacedDestroyed:
                    try await record("sub-other", emailId: "em-other")
                    destroyed.append("sub-other")
                case .createdThenGone:
                    created.append("sub-ghost")
                case .submissionsForgotten:
                    for id in await backend.submissions.keys { await backend.removeSubmission(id) }
                case .staleDraftCopy:
                    let email = try #require(await backend.emails.values.first)
                    await backend.putEmail(Email(
                        id: "em-stale", threadId: "th-stale", mailboxIds: ["mb-drafts": true],
                        keywords: [EmailKeyword.draft: true], receivedAt: .distantFuture, messageId: email.messageId
                    ))
                case .emailDeleted:
                    for id in await backend.emails.keys { await backend.destroyEmail(id) }
                case .recorded:
                    let submission = try #require(await backend.submissions.values.first)
                    try await record(submission.id, emailId: try #require(submission.emailId))
                case .movedBackToDrafts: try await patchEmail(mailbox: "mb-drafts", isDraft: true)
                case .movedToTrash: try await patchEmail(mailbox: "mb-trash", isDraft: true)
                case .draftKeywordCleared: try await patchEmail(mailbox: "mb-drafts", isDraft: false)
                case .canceledElsewhere:
                    let held = try #require(await backend.submissions.values.first)
                    await backend.putSubmission(EmailSubmission(
                        id: held.id, identityId: held.identityId, emailId: held.emailId, undoStatus: .canceled
                    ))
                case .sentCopyDeleted:
                    for id in await backend.emails.keys { await backend.destroyEmail(id) }
                    created += await backend.submissions.keys
                case .noSubmissionHistory:
                    await backend.setCannotCalculateChanges(["Email/changes", "EmailSubmission/changes"])
                }
            }
            await backend.scriptChanges(
                method: "EmailSubmission/changes",
                sinceState: "s1",
                response: ChangesResponse(
                    accountId: "acc-test", oldState: "s1", newState: "s9",
                    hasMoreChanges: false, created: created, updated: [], destroyed: destroyed
                )
            )
        }

        /// Flushes until the retries and any owed upload are done.
        func settle() async throws {
            for _ in 0..<3 {
                _ = try await engine.flushOutbox()
                clock.update { $0 = $0.addingTimeInterval(60) }
            }
        }

        func row(_ mutationId: String) async throws -> (state: String, marker: String?) {
            try await db.reader.read { db in
                let row = try #require(try Row.fetchOne(
                    db, sql: "SELECT state, attemptId FROM pending_mutations WHERE id = ?", arguments: [mutationId]
                ))
                return (row["state"], row["attemptId"])
            }
        }

        func draftCount() async throws -> Int {
            try await db.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_drafts") ?? 0 }
        }

        func draftsOnServer() async -> Int {
            await backend.emails.values.filter {
                $0.mailboxIds?["mb-drafts"] == true && $0.keywords?[EmailKeyword.draft] == true
            }.count
        }
    }

    @Test("Lookup", arguments: cases)
    func lookup(_ test: Case) async throws {
        let f = try await Fixture(hasScheduledMailbox: test.hasScheduledMailbox)
        defer { Task { await f.backend.teardown() } }

        let mutationId = try await f.send(test.request, mode: test.mode)
        try await f.apply(test.events)
        if test.undone {
            _ = try await f.engine.outbox.cancelOrMarkSubmissionForCancel(mutationId: mutationId)
        }
        try await f.settle()

        let row = try await f.row(mutationId)
        let failures = try await f.engine.unreportedFailures()
        let accepted = f.accepted.current
        switch test.outcome {
        case .sent, .sentAgain:
            #expect(row.state == PendingMutationState.acked.rawValue)
            #expect(failures.isEmpty)
            #expect(try await f.draftCount() == 0)
            #expect(accepted == 1)
        case .unconfirmed:
            #expect(row.state == PendingMutationState.failed.rawValue)
            #expect(failures.map(\.unconfirmedSubject) == ["Lunch"])
            #expect(failures.map(\.draftId) == ["draft-1"])
            #expect(failures.map(\.isLocalOnly) == [false])
            #expect(try await f.draftCount() == 1)
            #expect(await f.draftsOnServer() >= 1)
            #expect(accepted == (test.request == .unanswered ? 1 : 0))
            // Told once.
            try await f.engine.acknowledgeFailures(ids: failures.flatMap(\.ids))
            #expect(try await f.engine.unreportedFailures().isEmpty)
        case .canceled:
            #expect(row.state == PendingMutationState.failed.rawValue)
            #expect(failures.map(\.undo) == [.canceled])
            #expect(failures.map(\.draftId) == ["draft-1"])
            #expect(try await f.draftCount() == 1)
            #expect(await f.draftsOnServer() == 1)
            #expect(accepted == (test.request == .unanswered ? 1 : 0))
        case .discarded:
            #expect(failures.isEmpty)
            #expect(try await f.draftCount() == 0)
            #expect(await f.draftsOnServer() == 0)
            #expect(accepted == 1)
        }
    }

    @Test("Undo after the lookup could not tell neither cancels nor gives the send back as canceled")
    func undoAfterUnconfirmed() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        let mutationId = try await f.send(.notSubmitted, mode: .undoSend)
        try await f.apply([.strangerDestroyed])
        try await f.settle()

        #expect(try await f.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId) == .unconfirmed)
        // Even once told.
        let failures = try await f.engine.unreportedFailures()
        #expect(failures.map(\.unconfirmedSubject) == ["Lunch"])
        try await f.engine.acknowledgeFailures(ids: failures.flatMap(\.ids))
        #expect(try await f.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId) == .unconfirmed)
        #expect(try await f.engine.unreportedFailures().count == 1)
        #expect(try await f.draftCount() == 1)
    }

    @Test("The kept draft's server copy has the Bcc recipients")
    func keptDraftHasBcc() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        _ = try await f.send(.notSubmitted, bcc: ["hidden@example.com"])
        try await f.apply([.strangerDestroyed])
        try await f.settle()

        let email = try #require(await f.backend.emails.values.first)
        #expect(await f.backend.emails.count == 1)
        #expect(email.bcc?.map(\.email) == ["hidden@example.com"])
    }

    @Test("Keeping the draft leaves alone a copy another client has moved")
    func movedCopySurvives() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        _ = try await f.send(.notSubmitted)
        // The retry records the server copy on the local draft, and gets no answer either.
        await f.failSubmissions()
        try await f.settle()
        await f.backend.setCustomMethodHandler(nil)
        let moved = try #require(await f.backend.emails.values.first)
        try await f.apply([.movedToTrash])
        try await f.settle()

        #expect(await f.backend.emails[moved.id]?.mailboxIds == ["mb-trash": true])
        #expect(await f.draftsOnServer() == 1)
    }

    @Test("A deleted server copy is not claimed to be in Drafts when the upload fails")
    func failedUploadIsLocalOnly() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        _ = try await f.send(.notSubmitted)
        await f.failSubmissions()
        try await f.settle()
        await f.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set", call.arguments["create"] != nil else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("forbidden")], callId: call.callId)
        }
        for id in await f.backend.emails.keys { await f.backend.destroyEmail(id) }
        try await f.settle()

        let unconfirmed = try await f.engine.unreportedFailures().filter { $0.unconfirmedSubject != nil }
        #expect(unconfirmed.map(\.isLocalOnly) == [true])
    }

    @Test("A held send whose submission vanished with the email back in Drafts was canceled, not sent")
    func vanishedAcceptedSubmission() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        let result = try await f.engine.submissionManager.send(
            draft: LocalDraftRecord(
                accountId: "acc-test", clientId: "draft-1", identityId: "id-1", subject: "Lunch",
                toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]), bodyMarkdown: "Hello"
            ),
            mode: Mode.undoSend.sendMode
        )
        let mutationId = try await f.db.reader.read { db in
            try #require(try String.fetchOne(db, sql: "SELECT id FROM pending_mutations"))
        }
        guard case .submittedOnline = result.state else { throw SyncEngineError.invalidOperation("Not sent") }
        // Another client cancels and destroys it.
        try await f.apply([.submissionsForgotten, .movedBackToDrafts])

        let undo = try await f.engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)

        #expect(undo == .canceledOffline)
        #expect(try await f.draftCount() == 1)
    }

    @Test("A second message is still retried after the first one's submission is deleted")
    func ownFinishedSubmissionsAreRemembered() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        _ = try await f.engine.submissionManager.send(
            draft: LocalDraftRecord(
                accountId: "acc-test", clientId: "draft-0", identityId: "id-1", subject: "First",
                toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]), bodyMarkdown: "Hi"
            ),
            mode: .immediate
        )
        let first = try #require(await f.backend.submissions.keys.first)
        let mutationId = try await f.send(.lost)
        // Delivered, deleted by the server, and dropped from the phone by a delta sync.
        await f.backend.removeSubmission(first)
        try await f.db.writer.write { db in try db.execute(sql: "DELETE FROM email_submissions") }
        try await f.db.writer.write { db in
            try db.execute(sql: "DELETE FROM pending_mutations WHERE state = 'acked'")
        }
        await f.backend.scriptChanges(
            method: "EmailSubmission/changes",
            sinceState: "s1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "s1", newState: "s9",
                hasMoreChanges: false, created: [], updated: [], destroyed: [first]
            )
        )
        try await f.settle()

        #expect(try await f.row(mutationId).state == PendingMutationState.acked.rawValue)
        #expect(try await f.engine.unreportedFailures().isEmpty)
    }

    @Test("A draft the server had, and no longer has, is not sent again")
    func existingEmailGone() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }

        let mutationId = try await f.send(.notSubmitted)
        // The retry submits the email already there, and gets no answer either.
        await f.failSubmissions()
        try await f.settle()
        await f.backend.setCustomMethodHandler(nil)
        for id in await f.backend.emails.keys { await f.backend.destroyEmail(id) }
        try await f.settle()

        #expect(try await f.row(mutationId).marker == MutationOutbox.unconfirmedSendMarker)
        #expect(await f.draftsOnServer() == 1)
        #expect(f.accepted.current == 0)
    }
}
