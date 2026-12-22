import Foundation
import GRDB
import JMAPClient
import Storage
import Testing
@testable import SyncEngine

/// Cached mail after `cannotCalculateChanges`: changes to it are never reported, so it has to be asked about.
@Suite("Stale mail after a resync")
struct StaleMailTests {
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private static func email(
        _ id: String,
        daysAgo: Double = 365,
        mailbox: String = "mb-inbox",
        keywords: [String: Bool] = [:]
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

    /// A synced engine holding `emails`, with the server unable to say what changes from now on.
    private static func makeEngine(
        _ backend: MockJMAPBackend,
        holding emails: [Email],
        isLowPowerMode: Bool = false
    ) async throws -> (SyncEngine, AppGroupDatabase) {
        await backend.seedDefaultMailboxes()
        for email in emails { await backend.putEmail(email) }
        let db = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(now: { now })
        )
        await setLowPower(isLowPowerMode, engine)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await backend.setEmailState("e2")
        await backend.setCannotCalculateChanges(["Email/changes"])
        await backend.clearRecordedRequests()
        return (engine, db)
    }

    private static func setLowPower(_ isOn: Bool, _ engine: SyncEngine) async {
        await engine.setPrefetchEnvironmentOverride(
            PrefetchEnvironmentSnapshot(isLowPowerMode: isOn, isConstrained: false, isExpensive: false)
        )
    }

    /// Stores emails without the sync asking for them, as search does.
    private static func store(_ emails: [Email], in db: AppGroupDatabase) async throws {
        try await db.writer.write { db in
            for email in emails {
                try SyncRecordMapper.emailRecord(from: email, accountId: "acc-test", bodyFetched: false).upsert(in: db)
            }
        }
    }

    private static func resync(_ engine: SyncEngine) async throws {
        _ = try await engine.syncNow()
        await engine.waitForOlderMail()
    }

    private static func storedIds(_ db: AppGroupDatabase, table: String = "emails", column: String = "id") async throws -> [String] {
        try await db.reader.read { try String.fetchAll($0, sql: "SELECT \(column) FROM \(table) ORDER BY \(column)") }
    }

    private static func queued(_ db: AppGroupDatabase) async throws -> [String] {
        try await storedIds(db, table: "stale_emails", column: "emailId")
    }

    private static func threads(_ db: AppGroupDatabase, in mailbox: String) throws -> [String] {
        try ThreadSummaryProjector().fetchThreadPage(accountId: "acc-test", mailboxId: mailbox, from: db.reader)
            .items.map(\.threadId).sorted()
    }

    /// The IDs and properties of the `Email/get` requests that check stored mail.
    private static func checks(_ backend: MockJMAPBackend) async -> [[String]] {
        await backend.recordedRequests.flatMap(\.methodCalls).compactMap { call in
            guard call.name == "Email/get",
                  call.arguments["properties"]?.arrayValue?.compactMap(\.stringValue) == SyncEmailProperties.mutable
            else { return nil }
            return call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue)
        }
    }

    @Test("Old cached mail deleted, archived, read or unpinned elsewhere is corrected")
    func oldMailIsCorrected() async throws {
        let backend = MockJMAPBackend()
        let pinned: [String: Bool] = ["$seen": true, "$flagged": true]
        let (engine, db) = try await Self.makeEngine(backend, holding: [
            Self.email("em-deleted"),
            Self.email("em-archived"),
            Self.email("em-read"),
            Self.email("em-unpinned", mailbox: "mb-archive", keywords: pinned),
            Self.email("em-recent", daysAgo: 1),
        ])
        #expect(try await Self.storedIds(db).count == 5)
        try await db.writer.write {
            try $0.execute(sql: """
                UPDATE emails SET bodyFetched = 1, textBody = 'Body', bodyFetchedAt = 5
                WHERE id IN ('em-read', 'em-archived')
                """)
        }

        await backend.destroyEmail("em-deleted")
        await backend.putEmail(Self.email("em-archived", mailbox: "mb-archive"))
        await backend.putEmail(Self.email("em-read", keywords: ["$seen": true]))
        await backend.putEmail(Self.email("em-unpinned", mailbox: "mb-archive", keywords: ["$seen": true]))
        try await Self.resync(engine)

        #expect(try await Self.storedIds(db) == ["em-archived", "em-read", "em-recent", "em-unpinned"])
        #expect(try Self.threads(db, in: "mb-inbox") == ["th-em-read", "th-em-recent"])
        #expect(try Self.threads(db, in: "mb-archive") == ["th-em-archived", "th-em-unpinned"])
        #expect(try Self.threads(db, in: StorageConstants.SmartView.pinned).isEmpty)
        #expect(try Self.threads(db, in: StorageConstants.SmartView.unread) == ["th-em-archived", "th-em-recent"])
        let read = try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-test", id: "em-read", in: $0) }
        #expect(read?.textBody == "Body")
        #expect(read?.subject == "Subject em-read")
        // Checking mail doesn't count as fetching its body again, which would put off its eviction.
        let fetchedAt = try await db.reader.read {
            try Double.fetchAll($0, sql: "SELECT bodyFetchedAt FROM emails WHERE id IN ('em-read', 'em-archived')")
        }
        #expect(fetchedAt == [5, 5])
        #expect(try await Self.queued(db).isEmpty)
        await backend.teardown()
    }

    @Test("A pending change to old mail survives, and local-only mail is left alone")
    func pendingAndLocalMailSurvive() async throws {
        let backend = MockJMAPBackend()
        // Archived and old, so the resync doesn't fetch it: only the check does.
        let (engine, db) = try await Self.makeEngine(backend, holding: [Self.email("em-old", mailbox: "mb-inbox")])
        await backend.putEmail(Self.email("em-old", mailbox: "mb-archive"))
        try await db.writer.write { db in
            var local = try #require(try EmailRecord.fetchOne(accountId: "acc-test", id: "em-old", in: db))
            local.id = "c-email-local"
            local.threadId = "c-thread-local"
            try local.upsert(in: db)
        }
        _ = try await engine.draftSync.saveLocalDraft(
            LocalDraftRecord(accountId: "acc-test", clientId: "c-draft", subject: "Unsent", bodyMarkdown: "Text")
        )
        _ = try await engine.outbox.markRead(emailIds: ["em-old"], isRead: true)

        // Without a flush, so the change is still queued.
        _ = try await engine.deltaSync.performDeltaSync()
        try await engine.deltaSync.refreshStaleEmails()

        let old = try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-test", id: "em-old", in: $0) }
        #expect(old?.isUnread == false)
        #expect(old?.parsedMailboxIds == ["mb-archive"])
        #expect(try await Self.storedIds(db) == ["c-email-local", "em-old"])
        #expect(try await Self.storedIds(db, table: "local_drafts", column: "clientId") == ["c-draft"])
        #expect(await Self.checks(backend) == [["em-old"]])
        await backend.teardown()
    }

    @Test("Checking is chunked, shows the Inbox first, and finishes after being interrupted")
    func interruptedCheckResumes() async throws {
        let backend = MockJMAPBackend()
        await backend.setMaxObjectsInGet(2)
        let archived = ["em-a1", "em-a2", "em-a3"].map { Self.email($0, mailbox: "mb-archive") }
        let (engine, db) = try await Self.makeEngine(backend, holding: [Self.email("em-z-inbox")])
        // Old mail that got there by search, say.
        try await Self.store(archived, in: db)
        await backend.destroyEmail("em-z-inbox")

        // The connection goes before the last batch.
        await backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/get",
                  call.arguments["ids"]?.arrayValue?.contains(.string("em-a3")) == true
            else { return nil }
            throw URLError(.networkConnectionLost)
        }
        try await Self.resync(engine)
        #expect(await Self.checks(backend).prefix(2) == [["em-z-inbox"], ["em-a1", "em-a2"]])
        #expect(try await Self.queued(db) == ["em-a3"])

        // A new launch.
        await backend.setCustomMethodHandler(nil)
        await backend.setCannotCalculateChanges([])
        let relaunched = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(now: { Self.now })
        )
        await Self.setLowPower(false, relaunched)
        try await Self.resync(relaunched)

        #expect(try await Self.queued(db).isEmpty)
        // The server never had the archived ones.
        #expect(try await Self.storedIds(db).isEmpty)
        await backend.teardown()
    }

    @Test("In Low Power Mode, mail on show is checked and the rest waits")
    func restWaitsInLowPowerMode() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeEngine(backend, holding: [Self.email("em-inbox")], isLowPowerMode: true)
        try await Self.store([Self.email("em-archived", mailbox: "mb-archive")], in: db)
        await backend.destroyEmail("em-inbox")
        try await Self.resync(engine)

        #expect(try await Self.storedIds(db) == ["em-archived"])
        #expect(try await Self.queued(db) == ["em-archived"])

        await backend.setCannotCalculateChanges([])
        await Self.setLowPower(false, engine)
        try await Self.resync(engine)
        #expect(try await Self.storedIds(db).isEmpty)
        #expect(try await Self.queued(db).isEmpty)
        await backend.teardown()
    }

    @Test("Mail stored while a resync runs is not deleted for missing from its query")
    func mailArrivingDuringResyncStays() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeEngine(backend, holding: [Self.email("em-old")])
        let arrived = Self.email("em-new", daysAgo: 0)
        // As the notification extension would, after the window has been listed.
        await backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/get", call.arguments["ids"]?.arrayValue?.isEmpty == false {
                await backend.putEmail(arrived)
                try await db.writer.write {
                    try SyncRecordMapper.emailRecord(from: arrived, accountId: "acc-test", bodyFetched: false).upsert(in: $0)
                }
            }
            return nil
        }
        try await Self.resync(engine)

        #expect(try await Self.storedIds(db) == ["em-new", "em-old"])
        await backend.teardown()
    }

    @Test("A bootstrap over an interrupted one drops mail and mailboxes gone since")
    func bootstrapOverCache() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeEngine(backend, holding: [Self.email("em-old"), Self.email("em-recent", daysAgo: 1)])
        // As if it had stopped before saving the state.
        try await db.writer.write { try $0.execute(sql: "DELETE FROM sync_states WHERE dataType = 'Email'") }
        await backend.destroyEmail("em-old")
        await backend.destroyEmail("em-recent")
        await backend.removeMailbox("mb-work")
        await backend.setCannotCalculateChanges([])

        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        #expect(try await Self.storedIds(db).isEmpty)
        #expect(try await !Self.storedIds(db, table: "mailboxes").contains("mb-work"))
        await backend.teardown()
    }
}
