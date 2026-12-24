import Foundation
import GRDB
import JMAPClient
import Storage
import Testing
@testable import SyncEngine

/// A mail only ever goes out from the address the user chose.
@Suite("The sending address", .serialized)
struct SenderIdentityTests {
    private let backend = MockJMAPBackend()
    private let engine: SyncEngine
    private static let missingIdentity: JSONValue = .object([
        "type": .string("invalidProperties"), "properties": .array([.string("identityId")]),
    ])

    /// The account has "id-1" (david@example.com), first by ID, and "id-2" (shop@example.org), which the mail
    /// is written with. The server refuses identities it doesn't have.
    init() async throws {
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Self.shop("id-2"))
        await backend.setIdentityRefusal(Self.missingIdentity)
        engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: try AppGroupDatabase.openInMemory(),
            configuration: SyncEngineConfiguration(draftRemoteSyncIdleDelay: 60, outboxBaseRetryDelay: 0)
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopListening()
    }

    private static func shop(_ id: String, email: String = "shop@example.org", name: String = "Shop") -> Identity {
        Identity(
            id: id, name: name, email: email,
            replyTo: [EmailAddress(email: "\(name.lowercased())-replies@example.org")]
        )
    }

    private func draft(identityId: String? = "id-2", from: String? = "shop@example.org") -> LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test", clientId: "draft", identityId: identityId, subject: "Hello",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "The text", fromEmail: from
        )
    }

    /// Deleted on the server, and here too if `isSynced`.
    private func delete(_ id: String, isSynced: Bool) async throws {
        await backend.removeIdentity(id)
        if isSynced {
            try await engine.database.writer.write {
                try $0.execute(sql: "DELETE FROM identities WHERE id = ?", arguments: [id])
            }
        }
    }

    private func submission() async throws -> (identityId: String?, mailFrom: String?, from: EmailAddress?, replyTo: String?) {
        let submissions = await backend.submissions.values
        #expect(submissions.count == 1)
        let submission = try #require(submissions.first)
        let email = await backend.emails[submission.emailId ?? ""]
        return (submission.identityId, submission.envelope?.mailFrom.email, email?.from?.first, email?.replyTo?.first?.email)
    }

    private func storedDraft() async throws -> LocalDraftRecord? {
        try await engine.draftSync.fetchLocalDraft(clientId: "draft")
    }

    /// Nothing went out, the user is told which address it is about, and the draft is as it was.
    private func expectUnsent(reported: Bool) async throws {
        #expect(await backend.submissions.isEmpty)
        let kept = try #require(try await storedDraft())
        #expect(kept.fromEmail == "shop@example.org")
        #expect(kept.bodyMarkdown == "The text")
        guard reported else { return }
        // Told once the draft is in Drafts.
        _ = try await engine.flushOutbox()
        let failures = try await engine.unreportedFailures()
        #expect(failures.map(\.unavailableSender) == ["shop@example.org"])
        #expect(failures.first?.isUnsentEmail == true)
        #expect(failures.first?.draftId == "draft")
    }

    private func attempts() async -> Int {
        await backend.recordedRequests.flatMap(\.methodCalls).filter {
            $0.name == "EmailSubmission/set" && $0.arguments["create"]?.objectValue?.isEmpty == false
        }.count
    }

    // MARK: - Sending now

    @Test("Without another for the address, nothing is sent", arguments: [true, false], [
        ComposeSendMode.immediate, .undoSend(holdForSeconds: 10), .scheduled(sendAt: Date().addingTimeInterval(3600)),
    ])
    func goneIsRefused(isSynced: Bool, mode: ComposeSendMode) async throws {
        try await delete("id-2", isSynced: isSynced)

        await #expect(throws: SyncEngineError.senderUnavailable("shop@example.org")) {
            _ = try await engine.submissionManager.send(draft: draft(), mode: mode)
        }

        try await expectUnsent(reported: false)
        _ = try await engine.flushOutbox()
        #expect(await attempts() == (isSynced ? 0 : 1))
        let ids = try await engine.database.reader.read { try String.fetchAll($0, sql: "SELECT id FROM identities") }
        #expect(ids == ["id-1"])
    }

    @Test("One made again takes its place, with the name and Reply-To the user saw", arguments: [true, false])
    func madeAgain(isSynced: Bool) async throws {
        let seen = SyncRecordMapper.identityRecord(from: Self.shop("id-2"), accountId: "acc-test")
        try await delete("id-2", isSynced: isSynced)
        await backend.putIdentity(Self.shop("id-3", email: "Shop@Example.org", name: "Other"))

        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, sender: seen)
        _ = try await engine.flushOutbox()
        await engine.outbox.waitForFlush()

        let sent = try await submission()
        #expect(sent.identityId == "id-3")
        #expect(sent.mailFrom == "shop@example.org")
        #expect(sent.from == EmailAddress(name: "Shop", email: "shop@example.org"))
        #expect(sent.replyTo == "shop-replies@example.org")
        #expect(try await storedDraft() == nil)
        // The refused attempt left no second copy.
        #expect(await backend.emails.count == 1)
    }

    @Test("A wildcard takes its place only if it covers the address", arguments: ["*@example.org", "*@example.net"])
    func wildcard(email: String) async throws {
        try await delete("id-2", isSynced: true)
        await backend.putIdentity(Self.shop("id-0", email: email, name: "Any"))

        if email == "*@example.org" {
            _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate)
            let sent = try await submission()
            #expect(sent.identityId == "id-0")
            #expect(sent.mailFrom == "shop@example.org")
        } else {
            await #expect(throws: SyncEngineError.senderUnavailable("shop@example.org")) {
                _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate)
            }
            try await expectUnsent(reported: false)
        }
    }

    @Test("An address of a wildcard that is gone is refused too")
    func goneWildcard() async throws {
        await #expect(throws: SyncEngineError.senderUnavailable("alias@example.net")) {
            _ = try await engine.submissionManager.send(
                draft: draft(identityId: "id-wild", from: "alias@example.net"), mode: .immediate
            )
        }
        #expect(await backend.submissions.isEmpty)
    }

    @Test("An identity that has another address by now doesn't send")
    func changedAddress() async throws {
        try await delete("id-2", isSynced: true)

        await #expect(throws: SyncEngineError.senderUnavailable("shop@example.org")) {
            _ = try await engine.submissionManager.send(draft: draft(identityId: "id-1"), mode: .immediate)
        }
        #expect(await backend.submissions.isEmpty)
    }

    @Test("One that isn't synced yet is fetched, not refused")
    func notSynced() async throws {
        try await engine.database.writer.write { try $0.execute(sql: "DELETE FROM identities") }

        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate)

        #expect(try await submission().identityId == "id-2")
    }

    @Test("If the server can't be asked, the send waits for it")
    func cannotAsk() async throws {
        try await engine.database.writer.write { try $0.execute(sql: "DELETE FROM identities") }
        await backend.setDropNextBeforeCommit(true)

        let result = try await engine.submissionManager.send(draft: draft(), mode: .immediate)

        guard case .queuedOffline = result.state else { return #expect(Bool(false), "\(result.state)") }
        for _ in 0..<3 { _ = try await engine.flushOutbox() }
        #expect(try await submission().identityId == "id-2")
    }

    @Test("A draft without a sender isn't sent", arguments: [nil, "", "id-gone"], [true, false])
    func noSender(identityId: String?, isOffline: Bool) async throws {
        await #expect(throws: SyncEngineError.noSenderChosen) {
            _ = try await engine.submissionManager.send(
                draft: draft(identityId: identityId, from: nil), mode: .immediate, isOffline: isOffline
            )
        }
        _ = try await engine.flushOutbox()
        #expect(await backend.submissions.isEmpty)
        #expect(try await storedDraft()?.bodyMarkdown == "The text")
    }

    // MARK: - Waiting to be sent

    @Test("Gone while the send was waiting: it ends where the user sees it", arguments: [true, false], [
        ComposeSendMode.immediate, .undoSend(holdForSeconds: 10), .scheduled(sendAt: Date().addingTimeInterval(3600)),
    ])
    func goneWhileQueued(isSynced: Bool, mode: ComposeSendMode) async throws {
        _ = try await engine.submissionManager.send(draft: draft(), mode: mode, isOffline: true)
        try await delete("id-2", isSynced: isSynced)

        _ = try await engine.flushOutbox()

        try await expectUnsent(reported: true)
        #expect(await attempts() == (isSynced ? 0 : 1))
        // From another address, it goes.
        var changed = try #require(try await storedDraft())
        (changed.identityId, changed.fromEmail) = ("id-1", "david@example.com")
        _ = try await engine.submissionManager.send(draft: changed, mode: .immediate)
        #expect(try await submission().mailFrom == "david@example.com")
    }

    @Test("Made again while the send was waiting: it goes out as it was written", arguments: [true, false])
    func madeAgainWhileQueued(isSynced: Bool) async throws {
        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
        try await delete("id-2", isSynced: isSynced)
        await backend.putIdentity(Self.shop("id-3", name: "Other"))

        _ = try await engine.flushOutbox()

        let sent = try await submission()
        #expect(sent.identityId == "id-3")
        #expect(sent.from == EmailAddress(name: "Shop", email: "shop@example.org"))
        #expect(sent.replyTo == "shop-replies@example.org")
        #expect(await backend.emails.count == 1)
    }

    @Test("Offline with an identity that isn't stored, it is decided on sending", arguments: [true, false])
    func unknownWhileOffline(isThere: Bool) async throws {
        try await engine.database.writer.write { try $0.execute(sql: "DELETE FROM identities") }
        if !isThere { await backend.removeIdentity("id-2") }

        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
        _ = try await engine.flushOutbox()

        if isThere {
            #expect(try await submission().identityId == "id-2")
        } else {
            try await expectUnsent(reported: true)
        }
    }

    @Test("Undo gives the draft back with its address", arguments: [true, false])
    func undo(hasFailed: Bool) async throws {
        let sent = try await engine.submissionManager.send(draft: draft(), mode: .undoSend(), isOffline: true)
        guard case .queuedOffline(let mutationId) = sent.state else { return #expect(Bool(false), "\(sent.state)") }
        try await delete("id-2", isSynced: true)
        if hasFailed { _ = try await engine.flushOutbox() }

        let result = try await engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)

        #expect(result == .canceledOffline)
        try await expectUnsent(reported: false)
        #expect(try await storedDraft()?.identityId == "id-2")
        #expect(try await engine.unreportedFailures().isEmpty)
    }

    // MARK: - What the server says

    @Test("A refused sender is final, and named", arguments: [
        "identityNotFound", "forbiddenFrom", "forbiddenMailFrom", "invalidProperties",
    ], [true, false])
    func refusedByServer(type: String, isOffline: Bool) async throws {
        // Even though the server still lists it.
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "EmailSubmission/set", let id = call.arguments["create"]?.objectValue?.keys.first
            else { return nil }
            var refusal: [String: JSONValue] = ["type": .string(type)]
            if type == "invalidProperties" { refusal["properties"] = .array([.string("identityId")]) }
            return InvocationResponse(
                name: call.name,
                arguments: ["accountId": .string("acc-test"), "notCreated": .object([id: .object(refusal)])],
                callId: call.callId
            )
        }

        if isOffline {
            _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
            _ = try await engine.flushOutbox()
        } else {
            await #expect(throws: SyncEngineError.senderUnavailable("shop@example.org")) {
                _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate)
            }
        }

        try await expectUnsent(reported: isOffline)
        _ = try await engine.flushOutbox()
        #expect(await attempts() == 1)
    }

    @Test("Another refusal isn't blamed on the address")
    func otherRefusal() async throws {
        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
        await backend.removeIdentity("id-2")
        await backend.setIdentityRefusal(.object(["type": .string("forbiddenToSend")]))

        _ = try await engine.flushOutbox()
        _ = try await engine.flushOutbox()

        #expect(try await engine.unreportedFailures().map(\.unavailableSender) == [nil])
    }

    /// Answers `Identity/get` with `error`, or nothing at all, the next `count` times.
    private func failIdentities(_ count: Int, error: String?) async {
        let left = Counter(count)
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Identity/get", left.take() else { return nil }
            guard let error else { throw URLError(.networkConnectionLost) }
            return InvocationResponse(name: "error", arguments: ["type": .string(error)], callId: call.callId)
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        init(_ left: Int) { self.left = left }
        func take() -> Bool {
            lock.withLock {
                left -= 1
                return left >= 0
            }
        }
    }

    @Test("Refused, and the identities can't be fetched just then: it waits, and is sent once or not at all", arguments: [
        "serverUnavailable", nil,
    ], [(true, true), (true, false), (false, true), (false, false)])
    func identitiesUnavailable(error: String?, how: (isOffline: Bool, isMadeAgain: Bool)) async throws {
        await backend.removeIdentity("id-2")
        if how.isMadeAgain { await backend.putIdentity(Self.shop("id-3")) }
        await failIdentities(2, error: error)

        // Without a Scheduled mailbox, a look at the server can't tell an email that waits there from one that
        // was never submitted.
        await backend.removeMailbox("mb-scheduled")
        try await engine.database.writer.write { try $0.execute(sql: "DELETE FROM mailboxes WHERE id = 'mb-scheduled'") }
        let result = try await engine.submissionManager.send(
            draft: draft(), mode: .scheduled(sendAt: Date().addingTimeInterval(3600)), isOffline: how.isOffline
        )
        guard case .queuedOffline = result.state else { return #expect(Bool(false), "\(result.state)") }
        if !how.isOffline {
            // An ordinary retry, not one held for Undo.
            let row = try #require(try await engine.database.reader.read { db in
                try PendingMutationRecord.fetchOne(
                    db, sql: "SELECT * FROM pending_mutations WHERE mutationType = ?",
                    arguments: [MutationType.submitEmail.rawValue]
                )
            })
            #expect(row.lastError != nil)
            #expect(error == nil || row.retryCount > 0)
        }
        for _ in 0..<5 {
            // Longer than the least it waits.
            try await Task.sleep(for: .milliseconds(60))
            _ = try await engine.flushOutbox()
            await engine.outbox.waitForFlush()
        }

        if how.isMadeAgain {
            #expect(try await submission().identityId == "id-3")
            #expect(try await storedDraft() == nil)
            #expect(try await engine.unreportedFailures().isEmpty)
        } else {
            try await expectUnsent(reported: true)
        }
        #expect(await attempts() == (how.isMadeAgain ? 2 : 1))
        #expect(await backend.emails.count == 1)
    }

    @Test("If the server won't say which identities there are, the address isn't blamed", arguments: [true, false], [true, false])
    func identitiesRefused(isStored: Bool, isOffline: Bool) async throws {
        try await delete("id-2", isSynced: !isStored)
        await failIdentities(100, error: "forbidden")

        if isOffline {
            _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
            _ = try await engine.flushOutbox()
            #expect(try await engine.unreportedFailures().map(\.unavailableSender) == [nil])
        } else {
            await #expect(throws: JMAPError.self) {
                _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate)
            }
        }
        #expect(await backend.submissions.isEmpty)
        #expect(try await storedDraft()?.fromEmail == "shop@example.org")
    }

    @Test("What was refused is the identity it was sent with, not the one it was queued with", arguments: [true, false])
    func refusedAfterReplacement(isMadeAgain: Bool) async throws {
        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
        try await delete("id-2", isSynced: true)
        await backend.putIdentity(Self.shop("id-3"))
        await backend.setCustomMethodHandler { call, backend in
            guard call.name == "EmailSubmission/set", let create = call.arguments["create"]?.objectValue?.first,
                  create.value.objectValue?["identityId"] == .string("id-3")
            else { return nil }
            if isMadeAgain {
                await backend.removeIdentity("id-3")
                await backend.putIdentity(Self.shop("id-2"))
            }
            return InvocationResponse(
                name: call.name,
                arguments: [
                    "accountId": .string("acc-test"),
                    "notCreated": .object([create.key: .object(["type": .string("forbiddenFrom")])]),
                ],
                callId: call.callId
            )
        }

        for _ in 0..<3 { _ = try await engine.flushOutbox() }

        if isMadeAgain {
            #expect(try await submission().identityId == "id-2")
        } else {
            try await expectUnsent(reported: true)
            #expect(await attempts() == 1)
        }
    }

    @Test("The latest failed send of a draft is the one that is told", arguments: [true, false])
    func latestFailure(isSenderLast: Bool) async throws {
        func fail(isSender: Bool) async throws {
            await backend.setIdentityRefusal(
                isSender ? Self.missingIdentity : .object(["type": .string("forbiddenToSend")])
            )
            _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate, isOffline: true)
            _ = try await engine.flushOutbox()
        }
        await backend.removeIdentity("id-2")
        // Listed but not usable, so that each send gets as far as the server.
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Identity/get" else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("forbidden")], callId: call.callId)
        }
        try await fail(isSender: false)
        #expect(try await engine.unreportedFailures().map(\.unavailableSender) == [nil])
        await backend.setCustomMethodHandler(nil)
        try await fail(isSender: true)
        #expect(try await engine.unreportedFailures().map(\.unavailableSender) == ["shop@example.org"])
        guard !isSenderLast else { return }

        await backend.putIdentity(Self.shop("id-2"))
        _ = try await engine.refreshIdentities()
        await backend.removeIdentity("id-2")
        try await fail(isSender: false)
        #expect(try await engine.unreportedFailures().map(\.unavailableSender) == [nil])
    }

    // MARK: - Scheduled again

    @Test("A scheduled send is canceled for another time only if its address can still be sent from", arguments: [
        "there", "gone", "unknown",
    ])
    func reschedule(identity: String) async throws {
        _ = try await engine.submissionManager.send(
            draft: draft(), mode: .scheduled(sendAt: Date().addingTimeInterval(3600))
        )
        let id = try #require(await backend.submissions.keys.first)
        if identity == "gone" { await backend.removeIdentity("id-2") }
        if identity == "unknown" { await failIdentities(1, error: "serverUnavailable") }

        func cancel() async throws -> CancelSubmissionResult {
            try await engine.submissionManager.cancelToReschedule(
                submissionId: id, identityId: "id-2", address: "shop@example.org"
            )
        }
        switch identity {
        case "there":
            guard case .canceled = try await cancel() else { return #expect(Bool(false)) }
        case "gone":
            await #expect(throws: SyncEngineError.senderUnavailable("shop@example.org")) { _ = try await cancel() }
        default:
            await #expect(throws: JMAPError.self) { _ = try await cancel() }
        }
        if identity != "there" { #expect(await backend.submissions[id]?.undoStatus == .pending) }
    }

    // MARK: - Internationalized domains

    @Test("Both spellings of a domain are the same address, and what is sent is in ASCII", arguments: [
        ("shop@xn--mnchen-3ya.de", "shop@münchen.de"), ("shop@münchen.de", "shop@xn--mnchen-3ya.de"),
        ("shop@MÜNCHEN.de", "shop@münchen.de"), ("*@xn--mnchen-3ya.de", "shop@münchen.de"),
    ], [true, false])
    func internationalDomain(addresses: (identity: String, from: String), isOffline: Bool) async throws {
        await backend.putIdentity(Self.shop("id-2", email: addresses.identity))
        try await engine.refreshIdentities()
        var draft = draft(from: addresses.from)
        draft.toJson = StorageJSON.encode([
            EmailAddressValue(email: "du@bücher.example"), EmailAddressValue(email: "du@xn--bcher-kva.example"),
        ])

        _ = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: isOffline)
        _ = try await engine.flushOutbox()

        let sent = try await submission()
        #expect(sent.mailFrom?.lowercased() == "shop@xn--mnchen-3ya.de")
        #expect(sent.from?.email.lowercased() == "shop@xn--mnchen-3ya.de")
        let envelope = await backend.submissions.values.first?.envelope
        #expect(envelope?.rcptTo.map(\.email) == ["du@xn--bcher-kva.example"])
        // A Message-ID has no other spelling than this.
        let messageIds = await backend.emails.values.flatMap { $0.messageId ?? [] }
        #expect(!messageIds.isEmpty)
        #expect(messageIds.allSatisfy { $0.lowercased().hasSuffix("@xn--mnchen-3ya.de") })
    }

    @Test("Another domain isn't the same for looking like it")
    func lookalike() async throws {
        await #expect(throws: SyncEngineError.senderUnavailable("shop@ехample.org")) {
            _ = try await engine.submissionManager.send(draft: draft(from: "shop@ехample.org"), mode: .immediate)
        }
    }

    // MARK: - Draft uploads

    @Test("An uploaded draft keeps its address and takes on nobody's name", arguments: ["id-2", "", nil])
    func uploadKeepsFrom(identityId: String?) async throws {
        try await delete("id-2", isSynced: true)

        _ = try await engine.draftSync.saveLocalDraft(draft(identityId: identityId))
        let id = try #require(try await engine.draftSync.syncDraftNow(clientId: "draft"))

        let uploaded = try #require(await backend.emails[id])
        #expect(uploaded.from == [EmailAddress(email: "shop@example.org")])
        #expect(uploaded.replyTo == nil)
        #expect(try await storedDraft()?.fromEmail == "shop@example.org")
    }

    @Test("A draft without a sender is uploaded without one", arguments: ["", "id-gone", "id-wild"])
    func uploadWithoutFrom(identityId: String) async throws {
        try await engine.database.writer.write {
            try IdentityRecord(accountId: "acc-test", id: "id-wild", email: "*@example.net").insert($0)
        }

        _ = try await engine.draftSync.saveLocalDraft(draft(identityId: identityId, from: nil))
        let id = try #require(try await engine.draftSync.syncDraftNow(clientId: "draft"))

        #expect(await backend.emails[id]?.from == nil)
    }
}
