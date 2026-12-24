import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("The request that sends an email")
struct SubmitRequestTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let engine: SyncEngine
        let clock = TestClock()

        init() async throws {
            backend = MockJMAPBackend()
            await backend.seedDefaultMailboxes()
            await backend.setMaxDelayedSend(3600)
            await backend.setCannotCalculateChanges(["Email/changes"])
            database = try AppGroupDatabase.openInMemory()
            engine = SyncEngine(
                accountId: "acc-test", client: await backend.makeClient(), database: database,
                configuration: SyncEngineConfiguration(undoWindowBufferSeconds: 2, now: { [clock] in clock.now() })
            )
            _ = try await engine.bootstrap()
            await engine.waitForOlderMail()
            await engine.stopBackgroundFetches()
        }

        func rows(_ type: MutationType) async throws -> [PendingMutationRecord] {
            try await database.reader.read { db in
                try PendingMutationRecord.fetchAll(
                    db, sql: "SELECT * FROM pending_mutations WHERE mutationType = ? ORDER BY rowid", arguments: [type.rawValue]
                )
            }
        }

        /// What was asked for, with the IDs that are new each time replaced.
        func sends() async throws -> [String] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try await backend.recordedRequests
                .filter(isSend)
                .map { request in
                    String(decoding: try encoder.encode(request.methodCalls), as: UTF8.self)
                        .replacing(/send-[0-9A-Za-z-]+/, with: "SEND")
                        .replacing(/sub-[0-9a-z]+/, with: "SUB")
                        .replacing(/[0-9a-f-]{36}@example.com/, with: "MESSAGE")
                }
        }
    }

    private static let draft = LocalDraftRecord(
        accountId: "acc-test", clientId: "draft-1", identityId: "id-1", subject: "Going out",
        toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
        bodyMarkdown: "Hello"
    )

    private static let start = TestClock().now()
    private static let allModes: [ComposeSendMode] = [
        .immediate, .undoSend(holdForSeconds: 10), .scheduled(sendAt: start + 600), .scheduled(sendAt: start - 60),
    ]

    @Test("Direct and from the outbox, a send asks for the same", arguments: allModes)
    func sameRequest(mode: ComposeSendMode) async throws {
        var asked: [String] = []
        for isOffline in [false, true] {
            let f = try await Fixture()
            defer { Task { await f.backend.teardown() } }
            _ = try await f.engine.submissionManager.send(draft: Self.draft, mode: mode, isOffline: isOffline)
            _ = try await f.engine.flushOutbox()
            #expect(try await f.rows(.submitEmail).map(\.parsedState) == [.acked])
            asked += try await f.sends()
        }
        try #require(asked.count == 2)
        #expect(asked[0] == asked[1])
    }

    @Test("A scheduled time that has come by the time of sending is no reason to wait", arguments: [true, false])
    func pastSchedule(isOffline: Bool) async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        _ = try await f.engine.submissionManager.send(
            draft: Self.draft, mode: .scheduled(sendAt: Self.start - 60), isOffline: isOffline
        )
        _ = try await f.engine.flushOutbox()

        #expect(await f.backend.submissions.values.map(\.undoStatus) == [.final])
        #expect(await f.backend.emails.values.map(\.mailboxIds) == [["mb-sent": true]])
        if !isOffline {
            let stored = try await f.database.reader.read { try EmailRecord.fetchAll($0) }
            #expect(stored.map(\.mailboxIdsJson) == [StorageJSON.encode(["mb-sent": true])])
        }
    }

    private struct Sending: CustomTestStringConvertible {
        let mode: ComposeSendMode
        let isOffline: Bool
        var testDescription: String { "\(mode), \(isOffline ? "outbox" : "direct")" }
    }

    private static let putOffSends = [ComposeSendMode.immediate, .undoSend(holdForSeconds: 10), .scheduled(sendAt: start + 3000)]
        .flatMap { mode in [true, false].map { Sending(mode: mode, isOffline: $0) } }

    /// Puts off the first submission, or all, while others change.
    private func putOff(_ f: Fixture, always: Bool = false) async {
        let wasLimited = Flag()
        await f.backend.setCustomMethodHandler { call, _ in
            // Whether the send went out can't be told from the changes.
            if call.name == "EmailSubmission/changes", wasLimited.isSet {
                return InvocationResponse(name: call.name, arguments: [
                    "accountId": .string("acc-test"), "oldState": call.arguments["sinceState"] ?? .null,
                    "newState": .string("others"), "hasMoreChanges": .bool(false),
                    "created": .array([]), "updated": .array([]), "destroyed": .array([.string("sub-other")]),
                ], callId: call.callId)
            }
            guard call.name == "EmailSubmission/set", always || !wasLimited.isSet,
                  let id = call.arguments["create"]?.objectValue?.keys.first else { return nil }
            wasLimited.set()
            return InvocationResponse(name: call.name, arguments: [
                "accountId": .string("acc-test"), "newState": .string("s"),
                "notCreated": .object([id: .object(["type": .string("rateLimit")])]),
            ], callId: call.callId)
        }
    }

    @Test("Being told to try later is no refusal: it is sent later, once", arguments: putOffSends)
    private func rateLimited(sending: Sending) async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        await putOff(f)

        let sent = try await f.engine.submissionManager.send(
            draft: Self.draft, mode: sending.mode, isOffline: sending.isOffline
        )
        guard case .queuedOffline = sent.state else { return #expect(Bool(false), "\(sent.state)") }
        _ = try await f.engine.flushOutbox()
        let row = try #require(try await f.rows(.submitEmail).first)
        #expect(row.parsedState == .queued)
        #expect(try #require(row.nextAttemptAt) > f.clock.now().timeIntervalSince1970)
        #expect(StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson)?.existingServerEmailId
            == (await f.backend.emails.keys.first))
        #expect(await f.backend.submissions.isEmpty)

        f.clock.advance()
        _ = try await f.engine.flushOutbox()
        #expect(try await f.rows(.submitEmail).map(\.parsedState) == [.acked])
        #expect(await f.backend.submissions.count == 1)
        #expect(await f.backend.emails.count == 1)
    }

    @Test("A send put off again and again is asked for no sooner than the back-off says", arguments: [true, false])
    func putOffBacksOff(isOffline: Bool) async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        await putOff(f, always: true)
        _ = try await f.engine.submissionManager.send(draft: Self.draft, mode: .immediate, isOffline: isOffline)
        _ = try await f.engine.flushOutbox()

        for (retry, delay) in [2.0, 4, 8, 16, 32].enumerated() {
            #expect(try await f.sends().count == retry + 1)
            let row = try #require(try await f.rows(.submitEmail).first)
            #expect(row.parsedState == .queued && row.retryCount == retry + 1 && row.lastError != nil)
            #expect(row.nextAttemptAt == f.clock.now().timeIntervalSince1970 + delay)
            // What the retry timer goes by.
            #expect(try #require(try await f.engine.outbox.delayUntilNextAttempt()) >= delay)

            f.clock.advance(delay - 0.5)
            _ = try await f.engine.flushOutbox()
            #expect(try await f.sends().count == retry + 1)
            f.clock.advance(0.5)
            _ = try await f.engine.flushOutbox()
        }
    }

    @Test("A send that is put off for a day is told of as not sent, with its draft kept", arguments: putOffSends)
    private func putOffForGood(sending: Sending) async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        await putOff(f, always: true)
        _ = try await f.engine.submissionManager.send(
            draft: Self.draft, mode: sending.mode, isOffline: sending.isOffline
        )
        var hours = 0.0
        while try await f.rows(.submitEmail).first?.parsedState != .failed, hours < 30 {
            #expect(try await f.engine.unreportedFailures().isEmpty)
            f.clock.advance(900)
            hours += 0.25
            _ = try await f.engine.flushOutbox()
        }
        #expect(hours >= 24 && hours < 25)
        let failures = try await f.engine.unreportedFailures()
        #expect(failures.map(\.isUnsentEmail) == [true])
        #expect(failures.map(\.draftId) == ["draft-1"])
        #expect(failures.allSatisfy { $0.undo == nil && $0.unconfirmedSubject == nil })
        let drafts = try await f.database.reader.read { try LocalDraftRecord.fetchAll($0) }
        #expect(drafts.map(\.subject) == ["Going out"])
        #expect(await f.backend.emails.values.map(\.mailboxIds) == [["mb-drafts": true]])
        #expect(await f.backend.submissions.isEmpty)
    }

    @Test("Undone while it waits to be tried again, a send doesn't go out", arguments: putOffSends)
    private func undoneWhilePutOff(sending: Sending) async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        await putOff(f)
        let undo = UndoableSend()
        _ = try await f.engine.submissionManager.send(
            draft: Self.draft, mode: sending.mode, isOffline: sending.isOffline, undo: undo
        )
        _ = try await f.engine.flushOutbox()
        #expect(try await f.engine.submissionManager.undoSend(undo, draft: Self.draft) == .canceledOffline)

        f.clock.advance()
        _ = try await f.engine.flushOutbox()
        #expect(await f.backend.submissions.isEmpty)
        #expect(try await f.rows(.submitEmail).isEmpty)
        let drafts = try await f.database.reader.read { try LocalDraftRecord.fetchAll($0) }
        #expect(drafts.map(\.subject) == ["Going out"])
        #expect(await f.backend.emails.values.map(\.mailboxIds) == [["mb-drafts": true]])
    }

    @Test("Undone during the request that is put off, a send doesn't go out")
    func undoneBeforePutOff() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        await putOff(f)
        let asked = Flag(), answer = Flag()
        await f.backend.setResponseGate { request in
            if isSend(request) {
                asked.set()
                try await answer.wait()
            }
        }
        let undo = UndoableSend()
        let send = Task {
            try await f.engine.submissionManager.send(draft: Self.draft, mode: .undoSend(holdForSeconds: 10), undo: undo)
        }
        try await asked.wait()
        #expect(try await f.engine.submissionManager.undoSend(undo, draft: Self.draft) == .cancelPending)
        answer.set()
        _ = try await send.value

        f.clock.advance()
        _ = try await f.engine.flushOutbox()
        #expect(await f.backend.submissions.isEmpty)
        let rows = try await f.rows(.submitEmail)
        #expect(rows.map(\.parsedState) == [.failed])
        #expect(rows.map(\.attemptId) == [OutboxFailure.UndoOutcome.canceled.rawValue])
        #expect(try await f.database.reader.read { try LocalDraftRecord.fetchCount($0) } == 1)
    }

    @Test("A submission is noted even if the answer leaves out its email")
    func emailLeftOut() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        await f.backend.setCustomMethodHandler { call, _ in
            guard ["Email/set", "EmailSubmission/set"].contains(call.name) else {
                // Nothing is found out by a lookup.
                throw URLError(.notConnectedToInternet)
            }
            let id = call.arguments["create"]?.objectValue?.keys.first ?? ""
            return InvocationResponse(name: call.name, arguments: [
                "accountId": .string("acc-test"), "newState": .string("s"),
                "created": .object(call.name == "Email/set" ? [:] : [
                    id: .object(["id": .string("sub-1"), "emailId": .string("em-1")]),
                ]),
            ], callId: call.callId)
        }
        _ = try await f.engine.submissionManager.send(draft: Self.draft, mode: .immediate)
        let row = try #require(try await f.rows(.submitEmail).first)
        #expect(row.parsedState == .needsReconcile)
        let payload = try #require(StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson))
        #expect(payload.serverSubmissionId == "sub-1")
    }

    @Test("Accepted after it was undone, a send is recorded along with the cancel it needs")
    func undoneWhileOut() async throws {
        let f = try await Fixture()
        defer { Task { await f.backend.teardown() } }
        let accepted = Flag(), answer = Flag(), rest = Flag()
        defer { rest.set() }
        await f.backend.setResponseGate { request in
            if isSend(request) {
                accepted.set()
                try await answer.wait()
            }
        }
        // Nothing after the send gets through, so what is in the row by then is what was recorded with it.
        await f.backend.setCustomMethodHandler { _, _ in
            if accepted.isSet { try await rest.wait() }
            return nil
        }
        let undo = UndoableSend()
        let send = Task {
            try await f.engine.submissionManager.send(
                draft: Self.draft, mode: .undoSend(holdForSeconds: 10), undo: undo
            )
        }
        try await accepted.wait()
        #expect(try await f.engine.submissionManager.undoSend(undo, draft: Self.draft) == .cancelPending)
        answer.set()
        _ = try await send.value

        #expect(try await f.rows(.cancelSubmission).count == 1)
        let row = try #require(try await f.rows(.submitEmail).first)
        #expect(row.parsedState == .needsReconcile)
        #expect(StorageJSON.decode(SubmitEmailPayload.self, from: row.payloadJson)?.serverSubmissionId != nil)
        let emailIds = try await f.database.reader.read {
            try String.fetchAll($0, sql: "SELECT serverId FROM id_mappings WHERE entityType = 'Email'")
        }
        #expect(emailIds == Array(await f.backend.emails.keys))

        rest.set()
        #expect(try await waitUntil {
            _ = try await f.engine.flushOutbox()
            return await f.backend.submissions.values.map(\.undoStatus) == [.canceled]
        })
    }

    // MARK: - The answer

    private func request(
        _ hold: SubmitRequest.Hold, existingEmailId: String? = nil
    ) throws -> SubmitRequest {
        try SubmitRequest(
            SubmitEmailPayload(
                emailCreationId: "send-1", existingServerEmailId: existingEmailId, emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true]),
                identityId: "id-1", identityEmail: "david@example.com", rcptTo: ["alice@example.com"],
                messageIdHeader: "m@example.com", sendMode: .immediate, draftsMailboxId: "mb-drafts",
                sentMailboxId: "mb-sent", scheduledMailboxId: "mb-scheduled"
            ),
            hold: hold, accountId: "acc-test"
        )
    }

    /// The answer to `request`, in which everything was created unless `refused`, and says only its ID.
    private func answer(to request: SubmitRequest, refused: String? = nil) -> JMAPResponse {
        JMAPResponse(methodResponses: request.request.methodCalls.map { call in
            let id = call.arguments["create"]!.objectValue!.keys.first!
            let isEmail = call.name == "Email/set"
            return InvocationResponse(name: call.name, arguments: [
                "accountId": .string("acc-test"), "newState": .string(isEmail ? "e-2" : "s-2"),
                call.name == refused ? "notCreated" : "created": .object([
                    id: .object(
                        call.name == refused ? ["type": .string("forbidden")]
                            : isEmail ? ["id": .string("em-1"), "threadId": .string("th-1")] : ["id": .string("sub-1")]
                    ),
                ]),
            ], callId: call.callId)
        }, sessionState: "x")
    }

    @Test("What the server leaves out is filled in from what was asked", arguments: [
        (SubmitRequest.Hold.none, UndoStatus.final, start), (.seconds(10), .pending, start),
        (.until(start + 600), .pending, start + 600),
    ])
    func leftOut(hold: SubmitRequest.Hold, status: UndoStatus, sendAt: Date) throws {
        for existing in [nil, "em-0"] {
            let request = try request(hold, existingEmailId: existing)
            let answer = try request.answer(in: answer(to: request), now: Self.start)
            let submission = try answer.submission.get()
            #expect(submission.undoStatus == status)
            #expect(submission.sendAt == sendAt)
            #expect(submission.identityId == "id-1")
            #expect(submission.emailId == existing ?? "em-1")
            #expect(submission.threadId == (existing == nil ? "th-1" : nil))
            #expect(submission.envelope?.rcptTo.map(\.email) == ["alice@example.com"])
            #expect(answer.emailState == (existing == nil ? "e-2" : nil))
            #expect(answer.submissionState == "s-2")
        }
    }

    @Test("A refused submission leaves the email that was created with it; a refused email leaves nothing")
    func refused() throws {
        let request = try request(.none)
        let answer = try request.answer(in: answer(to: request, refused: "EmailSubmission/set"), now: Self.start)
        #expect(answer.createdEmail?.id == "em-1")
        #expect(throws: JMAPError.self) { try answer.submission.get() }
        #expect(throws: JMAPError.self) {
            try request.answer(in: self.answer(to: request, refused: "Email/set"), now: Self.start)
        }
    }

    @Test("Accepted is accepted, even if what is said of the email can't be read")
    func unreadableEmail() throws {
        let request = try request(.none)
        for refused in [nil, "EmailSubmission/set"] {
            var calls = answer(to: request, refused: refused).methodResponses
            calls[0] = InvocationResponse(name: "Email/set", arguments: ["created": .bool(true)], callId: calls[0].callId)
            let response = JMAPResponse(methodResponses: calls, sessionState: "x")
            if refused == nil {
                #expect(try request.answer(in: response, now: Self.start).submission.get().id == "sub-1")
            } else {
                #expect(throws: (any Error).self) { try request.answer(in: response, now: Self.start) }
            }
        }
    }

    @Test("An address in two spellings gets one copy, under the first")
    func recipientsOnce() {
        let addresses = [
            EmailAddressValue(name: "Shop", email: " shop@münchen.de"), EmailAddressValue(email: "SHOP@xn--mnchen-3ya.de"),
            EmailAddressValue(email: " "), EmailAddressValue(email: "alice@example.com"),
        ]
        #expect(addresses.withoutDuplicates() == [
            EmailAddressValue(name: "Shop", email: "shop@münchen.de"), EmailAddressValue(email: "alice@example.com"),
        ])
    }
}

private func isSend(_ request: JMAPRequest) -> Bool {
    request.methodCalls.contains { $0.name == "EmailSubmission/set" && $0.arguments["create"] != nil }
}
