import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// A response that is slow to arrive must not overwrite or bring back newer data.
@Suite("Stale responses")
struct StaleResponseTests {
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private static func email(
        _ id: String,
        daysAgo: Double = 0,
        mailbox: String = "mb-inbox",
        keywords: [String: Bool] = [:]
    ) -> Email {
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        return Email(
            id: id,
            blobId: "blob-\(id)",
            threadId: "th-\(id)",
            mailboxIds: [mailbox: true],
            keywords: keywords,
            size: 2_048,
            receivedAt: date,
            from: [EmailAddress(name: "Alice", email: "alice@example.com")],
            subject: "Subject \(id)",
            sentAt: date,
            preview: "Preview",
            bodyValues: ["t1": EmailBodyValue(value: "Body text")],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")]
        )
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let db: AppGroupDatabase
        let client: JMAPClient
        let engine: SyncEngine

        func record(_ id: String) async throws -> EmailRecord? {
            try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-test", id: id, in: $0) }
        }

        /// While the first `Email/get` for `id` is in flight, runs `during`, then answers with the data from before it.
        func holdFirstGet(of id: String, during: @escaping @Sendable () async throws -> Void) async {
            let held = Mutex(false)
            await backend.setCustomMethodHandler { call, backend in
                guard call.name == "Email/get",
                      call.arguments["ids"]?.arrayValue?.contains(.string(id)) == true,
                      held.withLock({ done in defer { done = true }; return !done })
                else { return nil }
                let state = await backend.emailState
                let old = await backend.emails[id]
                try await during()
                return InvocationResponse(
                    name: "Email/get",
                    arguments: [
                        "accountId": .string("acc-test"),
                        "state": .string(state),
                        "list": try JSONValue.from([old].compactMap { $0 }),
                        "notFound": .array([]),
                    ],
                    callId: call.callId
                )
            }
        }

        /// Destroys `id` on the server and lets a delta sync apply that.
        func destroyAndSync(_ id: String) async throws {
            await backend.destroyEmail(id)
            await backend.setEmailState("e2")
            await backend.scriptChanges(
                method: "Email/changes",
                sinceState: "e1",
                response: ChangesResponse(
                    accountId: "acc-test", oldState: "e1", newState: "e2",
                    hasMoreChanges: false, created: [], updated: [], destroyed: [id]
                )
            )
            _ = try await engine.syncNow()
        }
    }

    private static func makeFixture(_ emails: [Email]) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for email in emails { await backend.putEmail(email) }
        let db = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
        let client = await backend.makeClient()
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // The mock returns bodies whatever is asked for; the server's bootstrap stores metadata only.
        try await db.writer.write { try $0.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL") }
        return Fixture(backend: backend, db: db, client: client, engine: engine)
    }

    @Test("A mark-read acknowledged during a body fetch stays read, and the body is stored")
    func markReadDuringBodyFetch() async throws {
        let fixture = try await Self.makeFixture([Self.email("em-1")])
        await fixture.holdFirstGet(of: "em-1") {
            _ = try await fixture.engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
            _ = try await fixture.engine.flushOutbox()
            // Once a delta sync has caught up, nothing is left to rebase on top of the response.
            try await fixture.db.writer.write { try $0.execute(sql: "DELETE FROM pending_mutations") }
        }

        let record = try await fixture.engine.fetchEmailBody(emailId: "em-1")

        #expect(!record.isUnread)
        #expect(record.textBody == "Body text")
        await fixture.backend.teardown()
    }

    @Test("A normal fetch of an uncached email stores its body and metadata")
    func uncachedFetchStoresEverything() async throws {
        let fixture = try await Self.makeFixture([])
        await fixture.backend.putEmail(Self.email("em-new", keywords: ["$seen": true]))

        let record = try await fixture.engine.fetchEmailBody(emailId: "em-new")

        #expect(record.textBody == "Body text")
        #expect(record.subject == "Subject em-new")
        #expect(!record.isUnread)
        #expect(record.parsedMailboxIds == ["mb-inbox"])
        await fixture.backend.teardown()
    }

    @Test("An email deleted by a sync during a body fetch does not come back", arguments: [true, false])
    func destroyedDuringBodyFetch(cached: Bool) async throws {
        let fixture = try await Self.makeFixture(cached ? [Self.email("em-1")] : [])
        if !cached { await fixture.backend.putEmail(Self.email("em-1")) }
        await fixture.holdFirstGet(of: "em-1") { try await fixture.destroyAndSync("em-1") }

        await #expect(throws: SyncEngineError.emailNotFound("em-1")) {
            _ = try await fixture.engine.fetchEmailBody(emailId: "em-1")
        }
        #expect(try await fixture.record("em-1") == nil)
        await fixture.backend.teardown()
    }

    @Test("A cached email is asked for its body only, once, even if a sync deletes it meanwhile")
    func cachedFetchIsBodyOnlyAndNotRepeated() async throws {
        let fixture = try await Self.makeFixture([Self.email("em-1")])
        await fixture.holdFirstGet(of: "em-1") { try await fixture.destroyAndSync("em-1") }
        await fixture.backend.clearRecordedRequests()

        await #expect(throws: SyncEngineError.emailNotFound("em-1")) {
            _ = try await fixture.engine.fetchEmailBody(emailId: "em-1")
        }
        let gets = await fixture.backend.recordedRequests.flatMap(\.methodCalls)
            .filter { $0.name == "Email/get" && $0.arguments["ids"]?.arrayValue?.isEmpty == false }
        #expect(gets.map { $0.arguments["properties"]?.arrayValue?.compactMap(\.stringValue) } == [SyncEmailProperties.bodyOnly])
        await fixture.backend.teardown()
    }

    @Test("A new mailbox that a sync saw deleted does not come back")
    func createdMailboxDeletedDuringCreate() async throws {
        let fixture = try await Self.makeFixture([])
        await fixture.backend.setCustomMethodHandler { call, backend in
            guard call.name == "Mailbox/set",
                  let clientId = call.arguments["create"]?.objectValue?.keys.first else { return nil }
            // Another device deletes the new mailbox, and a delta sync applies that before we hear back.
            await backend.scriptChanges(
                method: "Mailbox/changes",
                sinceState: "m1",
                response: ChangesResponse(
                    accountId: "acc-test", oldState: "m1", newState: "m3",
                    hasMoreChanges: false, created: [], updated: [], destroyed: ["mb-new"]
                )
            )
            _ = try await fixture.engine.syncNow()
            return InvocationResponse(
                name: "Mailbox/set",
                arguments: [
                    "accountId": .string("acc-test"),
                    "oldState": .string("m1"),
                    "newState": .string("m2"),
                    "created": .object([clientId: try JSONValue.from(Mailbox(id: "mb-new", name: "New"))]),
                ],
                callId: call.callId
            )
        }

        _ = try await fixture.engine.outbox.createMailbox(name: "New")
        _ = try await fixture.engine.flushOutbox()

        let (ids, mapped) = try await fixture.db.reader.read { db in
            (
                try String.fetchAll(db, sql: "SELECT id FROM mailboxes WHERE name = 'New'"),
                try String.fetchOne(db, sql: "SELECT serverId FROM id_mappings WHERE entityType = 'Mailbox'")
            )
        }
        #expect(ids == [])
        #expect(mapped == "mb-new")
        await fixture.backend.teardown()
    }

    @Test("A send does not overwrite what a sync stored about the sent email meanwhile")
    func sendKeepsSyncedMetadata() async throws {
        let fixture = try await Self.makeFixture([])
        let sent = Mutex<String?>(nil)
        await fixture.backend.setCustomMethodHandler { call, backend in
            guard call.name == "EmailSubmission/set", sent.withLock({ $0 }) == nil else { return nil }
            // The email now exists. Another device bins it, and a delta sync applies that before we hear back.
            let created = try #require(await backend.emails.values.first)
            let email = Email(
                id: created.id, threadId: created.threadId, mailboxIds: ["mb-trash": true],
                receivedAt: created.receivedAt, subject: created.subject
            )
            await backend.putEmail(email)
            sent.withLock { [id = email.id] in $0 = id }
            await backend.setEmailState("e9")
            await backend.scriptChanges(
                method: "Email/changes",
                sinceState: "e1",
                response: ChangesResponse(
                    accountId: "acc-test", oldState: "e1", newState: "e9",
                    hasMoreChanges: false, created: [email.id], updated: [], destroyed: []
                )
            )
            _ = try await fixture.engine.syncNow()
            return nil
        }

        _ = try await fixture.engine.submissionManager.send(
            draft: LocalDraftRecord(
                accountId: "acc-test", clientId: "draft-1", identityId: "id-1",
                subject: "Hi",
                toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
                bodyMarkdown: "Hello"
            ),
            mode: .immediate
        )

        let id = try #require(sent.withLock { $0 })
        let record = try #require(try await fixture.record(id))
        #expect(record.parsedMailboxIds == ["mb-trash"])
        #expect(record.textBody != nil)
        await fixture.backend.teardown()
    }

    @Test("A sync applies a `created` email outside the window that is already cached")
    func createdOutOfWindowButCached() async throws {
        let fixture = try await Self.makeFixture([])
        await fixture.backend.putEmail(Self.email("em-old", daysAgo: 200, mailbox: "mb-archive"))
        _ = try await fixture.engine.fetchEmailBody(emailId: "em-old")
        await fixture.backend.putEmail(Self.email("em-old", daysAgo: 200, mailbox: "mb-archive", keywords: ["$seen": true]))
        await fixture.backend.setEmailState("e2")
        await fixture.backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e1", newState: "e2",
                hasMoreChanges: false, created: ["em-old"], updated: [], destroyed: []
            )
        )

        _ = try await fixture.engine.syncNow()

        #expect(try await fixture.record("em-old")?.isUnread == false)
        await fixture.backend.teardown()
    }

    @Test("An email deleted by a sync during fetchAndCacheThread does not come back")
    func destroyedDuringThreadFetch() async throws {
        let fixture = try await Self.makeFixture([])
        await fixture.backend.putEmail(Self.email("em-1"))
        await fixture.holdFirstGet(of: "em-1") { try await fixture.destroyAndSync("em-1") }

        await #expect(throws: (any Error).self) {
            try await fixture.engine.fetchAndCacheThread(threadId: "th-em-1")
        }
        #expect(try await fixture.record("em-1") == nil)
        await fixture.backend.teardown()
    }

    @Test("An email deleted by a sync during loadOlderMail does not come back")
    func destroyedDuringLoadOlder() async throws {
        let fixture = try await Self.makeFixture([
            Self.email("em-old", daysAgo: 200, mailbox: "mb-archive"),
            Self.email("em-older", daysAgo: 201, mailbox: "mb-archive"),
        ])
        #expect(try await fixture.record("em-old") == nil)
        await fixture.holdFirstGet(of: "em-old") { try await fixture.destroyAndSync("em-old") }

        _ = try await fixture.engine.loadOlderMail(inMailbox: "mb-archive")

        #expect(try await fixture.record("em-old") == nil)
        #expect(try await fixture.record("em-older") != nil)
        await fixture.backend.teardown()
    }

    @Test("The notification extension does not bring back an email a sync deleted during its request")
    func destroyedDuringNSESync() async throws {
        let fixture = try await Self.makeFixture([])
        await fixture.backend.putEmail(Self.email("em-1"))
        await fixture.holdFirstGet(of: "em-1") { try await fixture.destroyAndSync("em-1") }
        // The extension asks for the query's ids by back-reference, which the mock resolves before the handler.
        let helper = NSESyncHelper(
            accountId: "acc-test", client: fixture.client,
            configuration: SyncEngineConfiguration(now: { Self.now })
        )

        _ = try await helper.syncNewInboxMessages(using: fixture.db)

        #expect(try await fixture.record("em-1") == nil)
        await fixture.backend.teardown()
    }

    @Test("An update to an email cached while the delta sync was running is not skipped")
    func cachedDuringDeltaSync() async throws {
        let fixture = try await Self.makeFixture([])
        await fixture.backend.putEmail(Self.email("em-new", daysAgo: 200, mailbox: "mb-archive"))
        await fixture.backend.putEmail(Self.email("em-other"))
        await fixture.backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e1", newState: "e2",
                hasMoreChanges: false, created: ["em-other"], updated: ["em-new"], destroyed: []
            )
        )
        // The delta sync has already chosen to ignore the uncached em-new when it asks for em-other.
        await fixture.holdFirstGet(of: "em-other") {
            _ = try await fixture.engine.fetchEmailBody(emailId: "em-new")
            await fixture.backend.putEmail(Self.email("em-new", daysAgo: 200, mailbox: "mb-archive", keywords: ["$seen": true]))
        }

        _ = try await fixture.engine.syncNow()

        #expect(try await fixture.record("em-new")?.isUnread == false)
        await fixture.backend.teardown()
    }
}
