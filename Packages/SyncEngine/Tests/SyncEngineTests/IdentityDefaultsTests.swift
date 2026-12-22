import Foundation
import JMAPClient
import Storage
import Testing
@testable import SyncEngine

@Suite("Identity Reply-To and Bcc", .serialized)
struct IdentityDefaultsTests {
    /// An engine whose only identity has a Reply-To and an automatic Bcc.
    private func makeEngine(_ backend: MockJMAPBackend) async throws -> SyncEngine {
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(
            id: "id-1", name: "David", email: "david@example.com",
            replyTo: [EmailAddress(name: "Replies", email: "replies@example.com")],
            bcc: [EmailAddress(email: "archive@example.com")]
        ))
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: try AppGroupDatabase.openInMemory(),
            configuration: SyncEngineConfiguration(draftRemoteSyncIdleDelay: 60)
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return engine
    }

    private func draft(replyTo: [EmailAddressValue]? = nil, bcc: [String] = []) -> LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft",
            identityId: "id-1",
            subject: "Hello",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bccJson: StorageJSON.encode(bcc.map { EmailAddressValue(email: $0) }),
            bodyMarkdown: "Hi",
            replyToJson: replyTo.map { StorageJSON.encode($0) }
        )
    }

    @Test("A send, direct or queued offline, carries the identity's Reply-To and the draft's Bcc on the envelope", arguments: [false, true])
    func sendCarriesReplyTo(isOffline: Bool) async throws {
        let backend = MockJMAPBackend()
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngine(backend)

        _ = try await engine.submissionManager.send(
            draft: draft(bcc: ["archive@example.com"]), mode: .immediate, isOffline: isOffline
        )
        _ = try await engine.flushOutbox()

        let submission = try #require(await backend.submissions.values.first)
        #expect(submission.envelope?.rcptTo.map(\.email) == ["alice@example.com", "archive@example.com"])
        let sent = try #require(await backend.emails[submission.emailId ?? ""])
        #expect(sent.replyTo?.map(\.email) == ["replies@example.com"])
        #expect(sent.bcc == nil)
    }

    @Test("The email stored on sending keeps the Reply-To, so that rescheduling can't lose it")
    func storedSentEmailKeepsReplyTo() async throws {
        let backend = MockJMAPBackend()
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngine(backend)

        _ = try await engine.submissionManager.send(
            draft: draft(replyTo: [EmailAddressValue(email: "elsewhere@example.com")]),
            mode: .scheduled(sendAt: Date().addingTimeInterval(3600))
        )

        let submission = try #require(await backend.submissions.values.first)
        let stored = try #require(try await engine.database.reader.read {
            try EmailRecord.fetchOne(accountId: "acc-test", id: submission.emailId ?? "", in: $0)
        })
        #expect(StorageJSON.parseAddresses(from: stored.replyToJson).map(\.email) == ["elsewhere@example.com"])
    }

    @Test("A Bcc the user removed is not put back when sending")
    func removedBccStaysRemoved() async throws {
        let backend = MockJMAPBackend()
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngine(backend)

        _ = try await engine.submissionManager.send(draft: draft(), mode: .immediate)

        let submission = try #require(await backend.submissions.values.first)
        #expect(submission.envelope?.rcptTo.map(\.email) == ["alice@example.com"])
    }

    @Test("An uploaded draft carries the identity's Reply-To, or its own if it has one", arguments: [nil, "elsewhere@example.com"])
    func uploadedDraftReplyTo(own: String?) async throws {
        let backend = MockJMAPBackend()
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngine(backend)

        _ = try await engine.draftSync.saveLocalDraft(draft(replyTo: own.map { [EmailAddressValue(email: $0)] }))
        let serverId = try #require(try await engine.draftSync.syncDraftNow(clientId: "draft"))

        let uploaded = try #require(await backend.emails[serverId])
        #expect(uploaded.replyTo?.map(\.email) == [own ?? "replies@example.com"])
    }
}
