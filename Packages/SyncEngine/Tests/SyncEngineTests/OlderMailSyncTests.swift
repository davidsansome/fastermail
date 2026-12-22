import Foundation
import GRDB
import JMAPClient
import Storage
import Testing
@testable import SyncEngine

/// Mail older than the rolling window that changes elsewhere, or is already somewhere that should be complete.
@Suite("Older mail sync")
struct OlderMailSyncTests {
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private static func email(
        _ id: String,
        daysAgo: Double = 365,
        mailbox: String = "mb-archive",
        keywords: [String: Bool] = ["$seen": true]
    ) -> Email {
        Email(
            id: id,
            threadId: "th-\(id)",
            mailboxIds: [mailbox: true],
            keywords: keywords,
            receivedAt: now.addingTimeInterval(-daysAgo * 86_400),
            from: [EmailAddress(name: "Alice", email: "alice@example.com")],
            subject: "Subject \(id)",
            preview: "Preview"
        )
    }

    private static func makeEngine(
        _ backend: MockJMAPBackend,
        cap: Int = 1000
    ) async throws -> (SyncEngine, AppGroupDatabase) {
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: db,
            configuration: SyncEngineConfiguration(maxOlderEagerEmails: cap, now: { now })
        )
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await backend.clearRecordedRequests()
        return (engine, db)
    }

    /// Changes emails on the server, as another device would, and syncs.
    private static func change(_ emails: [Email], on backend: MockJMAPBackend, engine: SyncEngine) async throws {
        for email in emails { await backend.putEmail(email) }
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e1", newState: "e2",
                hasMoreChanges: false, created: [], updated: emails.map(\.id), destroyed: []
            )
        )
        _ = try await engine.syncNow()
    }

    private static func storedIds(_ db: AppGroupDatabase) async throws -> [String] {
        try await db.reader.read { try String.fetchAll($0, sql: "SELECT id FROM emails ORDER BY id") }
    }

    /// The number of IDs and the properties of each `Email/get` that asked for any.
    private static func emailGets(_ backend: MockJMAPBackend) async -> [(count: Int, properties: [String])] {
        await backend.recordedRequests.flatMap(\.methodCalls).compactMap { call in
            guard call.name == "Email/get", let ids = call.arguments["ids"]?.arrayValue, !ids.isEmpty else { return nil }
            return (ids.count, call.arguments["properties"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        }
    }

    @Test("An old email moved to the Inbox or pinned elsewhere appears", arguments: [
        (Self.email("em-old", mailbox: "mb-inbox", keywords: [:]), "mb-inbox"),
        (Self.email("em-old", keywords: ["$seen": true, "$flagged": true]), StorageConstants.SmartView.pinned),
    ])
    func changedOldEmailAppears(changed: Email, list: String) async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Self.email("em-old"))
        let (engine, db) = try await Self.makeEngine(backend)
        #expect(try await Self.storedIds(db).isEmpty)

        try await Self.change([changed], on: backend, engine: engine)

        let items = try ThreadSummaryProjector().fetchThreadPage(accountId: "acc-test", mailboxId: list, from: db.reader).items
        #expect(items.map(\.threadId) == ["th-em-old"])
        #expect(items.first?.subject == "Subject em-old")
        #expect(items.first?.isUnread == (changed.keywords?["$seen"] != true))
        #expect(items.first?.isPinned == (changed.keywords?["$flagged"] == true))
        await backend.teardown()
    }

    @Test("Old emails that only change in Archive cost a light, chunked fetch and are not stored")
    func bulkChangeIsLightAndChunked() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let ids = (0..<120).map { "em-\($0)" }
        for id in ids { await backend.putEmail(Self.email(id, keywords: [:])) }
        let (engine, db) = try await Self.makeEngine(backend)

        try await Self.change(ids.map { Self.email($0) }, on: backend, engine: engine)

        let gets = await Self.emailGets(backend)
        #expect(gets.map(\.count) == [50, 50, 20])
        #expect(gets.allSatisfy { $0.properties == SyncEmailProperties.eagerSyncCheck })
        #expect(try await Self.storedIds(db).isEmpty)
        await backend.teardown()
    }

    @Test("A bulk change stores only the newest older mail, and a later single one still appears")
    func bulkOlderMailIsBoundedPerSync() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for id in 1...3 { await backend.putEmail(Self.email("em-inbox-\(id)", daysAgo: 100 + Double(id), mailbox: "mb-inbox")) }
        let archived = (1...4).map { Self.email("em-\($0)", daysAgo: 200 + Double($0)) }
        for email in archived { await backend.putEmail(email) }
        let (engine, db) = try await Self.makeEngine(backend, cap: 2)
        #expect(try await Self.storedIds(db) == ["em-inbox-1", "em-inbox-2"])

        let moved = (1...4).map { Self.email("em-\($0)", daysAgo: 200 + Double($0), mailbox: "mb-inbox") }
        try await Self.change(moved, on: backend, engine: engine)
        #expect(try await Self.storedIds(db) == ["em-1", "em-2", "em-inbox-1", "em-inbox-2"])

        // The cache already holds more than the cap, which must not shut out what changes next.
        await backend.putEmail(Self.email("em-3", daysAgo: 203, mailbox: "mb-inbox"))
        await backend.setEmailState("e3")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e2",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e2", newState: "e3",
                hasMoreChanges: false, created: [], updated: ["em-3"], destroyed: []
            )
        )
        _ = try await engine.syncNow()
        #expect(try await Self.storedIds(db).contains("em-3"))
        await backend.teardown()
    }

    @Test("An account bootstrapped without older mail gets it once, after a sync")
    func upgradeFetchesOlderMailOnce() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Self.email("em-recent", daysAgo: 1))
        let (engine, db) = try await Self.makeEngine(backend)
        // As an earlier version left things: synced, with no record of having fetched older mail.
        try await db.writer.write { try $0.execute(sql: "DELETE FROM sync_states WHERE dataType = 'OlderEmail'") }
        await backend.putEmail(Self.email("em-inbox", mailbox: "mb-inbox"))
        await backend.putEmail(Self.email("em-pinned", keywords: ["$flagged": true]))
        await backend.putEmail(Self.email("em-binned", mailbox: "mb-trash", keywords: ["$flagged": true]))

        _ = try await engine.syncNow()
        await engine.waitForOlderMail()
        #expect(try await Self.storedIds(db) == ["em-inbox", "em-pinned", "em-recent"])

        await backend.clearRecordedRequests()
        _ = try await engine.syncNow()
        await engine.waitForOlderMail()
        let queries = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/query" }
        #expect(queries.isEmpty)
        await backend.teardown()
    }

    @Test("The newest older Inbox mail and pinned mail are stored too, up to the cap, after the window")
    func bootstrapStoresOlderInboxAndPinned() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for email in [
            Self.email("em-recent", daysAgo: 1),
            Self.email("em-inbox-1", daysAgo: 100, mailbox: "mb-inbox"),
            Self.email("em-inbox-2", daysAgo: 200, mailbox: "mb-inbox"),
            Self.email("em-inbox-3", daysAgo: 300, mailbox: "mb-inbox"),
            Self.email("em-pinned", keywords: ["$flagged": true]),
            Self.email("em-archived"),
        ] {
            await backend.putEmail(email)
        }

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: db,
            configuration: SyncEngineConfiguration(maxOlderEagerEmails: 2, now: { Self.now })
        )
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        let result = try await engine.bootstrap()
        // Only the window is waited for.
        #expect(result?.emailCount == 1)
        await engine.waitForOlderMail()

        #expect(try await Self.storedIds(db) == ["em-inbox-1", "em-inbox-2", "em-pinned", "em-recent"])
        await backend.teardown()
    }
}
