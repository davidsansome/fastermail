import Foundation
import JMAPClient
import Storage
import Testing
@testable import SyncEngine

@Suite("Signing out")
struct SignOutTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let directory: URL
        let database: AppGroupDatabase
        let databaseURL: URL
        let engine: SyncEngine
        let client: JMAPClient
    }

    /// - Parameter onDisk: for the notification extension, which opens the file. Its suspensions reach
    ///   every database that observes them, so the other tests stay in memory.
    private func makeFixture(onDisk: Bool = false) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-1", threadId: "th-1", mailboxIds: ["mb-inbox": true], keywords: [:],
            receivedAt: Date().addingTimeInterval(-60), subject: "First"
        ))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("signout-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("test.sqlite")
        let database = onDisk
            ? try AppGroupDatabase.openMainApp(at: url, observesDarwinChanges: false)
            : try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(accountId: "acc-test", client: client, database: database)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.stopBackgroundFetches()
        return Fixture(
            backend: backend, directory: directory, database: database, databaseURL: url,
            engine: engine, client: client
        )
    }

    private func finish(_ fixture: Fixture) async {
        await fixture.engine.shutDown()
        await fixture.backend.teardown()
        try? fixture.database.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    private func rowCount(_ database: AppGroupDatabase) async throws -> Int {
        try await database.reader.read { db in
            try ["emails", "mailboxes", "pending_mutations", "local_drafts", "sync_states", "accounts"]
                .reduce(0) { try $0 + (Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($1)") ?? 0) }
        }
    }

    private var draft: LocalDraftRecord {
        LocalDraftRecord(
            accountId: "acc-test", clientId: "draft-1", identityId: "id-1", subject: "Unsent",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]), bodyMarkdown: "Hello"
        )
    }

    @Test("A shut down engine stays dead: no sync, listening, sending or downloading")
    func shutDownEngineStaysDead() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.shutDown()
        await fixture.backend.clearRecordedRequests()

        await #expect(throws: CancellationError.self) { try await fixture.engine.syncNow() }
        await #expect(throws: CancellationError.self) { try await fixture.engine.bootstrap() }
        await #expect(throws: CancellationError.self) { try await fixture.engine.flushOutbox() }
        await #expect(throws: (any Error).self) { try await fixture.engine.fetchEmailBody(emailId: "em-1") }
        await fixture.engine.startListening()
        await fixture.engine.stopForBackground(within: .seconds(1))

        #expect(await !fixture.engine.isListening)
        #expect(await fixture.backend.recordedRequests.isEmpty)
        await finish(fixture)
    }

    @Test("Late writes by the old engine leave the erased database empty")
    func lateEngineWrites() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.shutDown()
        try await fixture.database.eraseAccounts(keeping: nil)

        await fixture.engine.draftSync.scheduleAutoSave(draft)
        try? await fixture.engine.draftSync.flushLocalAutoSave(clientId: "draft-1")
        _ = try? await fixture.engine.draftSync.saveLocalDraft(draft)
        _ = try? await fixture.engine.outbox.archive(emailIds: ["em-1"])

        #expect(try await rowCount(fixture.database) == 0)
        await finish(fixture)
    }

    @Test("A notification extension that was already fetching stores nothing after sign-out")
    func lateExtensionWrite() async throws {
        // Other suites' extension tests suspend every extension connection in the process, this one too.
        for _ in 0..<20 {
            do {
                return try await runLateExtensionWrite()
            } catch is CancellationError {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        Issue.record("The extension's sync was interrupted every time")
    }

    private func runLateExtensionWrite() async throws {
        let fixture = try await makeFixture(onDisk: true)
        await fixture.backend.putEmail(Email(
            id: "em-new", threadId: "th-new", mailboxIds: ["mb-inbox": true], keywords: [:],
            receivedAt: Date(), subject: "Late"
        ))
        // The app erasing while the extension waits for the server, over a connection of its own, which
        // other tests' suspensions don't reach.
        let app = try DatabaseQueue(path: fixture.databaseURL.path)
        await fixture.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/query" {
                try await app.write { db in
                    for table in ["emails", "mailboxes", "accounts", "sync_states"] {
                        try db.execute(sql: "DELETE FROM \(table)")
                    }
                }
            }
            return nil
        }

        let helper = NSESyncHelper(accountId: "acc-test", client: fixture.client)
        let result = try await helper.syncNewInboxMessages(databaseURL: fixture.databaseURL)

        #expect(result.fetchedEmails.isEmpty)
        #expect(!result.wroteToDatabase)
        let count = try await app.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails") }
        #expect(count == 0)
        await finish(fixture)
    }

    @Test("Shutting down cuts off a flush someone else started, and waits for it")
    func shutDownWaitsForFlush() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])
        let (requested, request) = AsyncStream.makeStream(of: Void.self)
        await fixture.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set" {
                request.yield()
                try await Task.sleep(for: .seconds(5))
            }
            return nil
        }
        let flush = Task { try await fixture.engine.flushOutbox() }
        for await _ in requested { break }

        let started = ContinuousClock.now
        await fixture.engine.shutDown()

        #expect(await !fixture.engine.outbox.isFlushRunning)
        #expect(ContinuousClock.now - started < .seconds(3))
        _ = try? await flush.value
        await finish(fixture)
    }

    @Test("Unsent messages, drafts and other changes are counted once each")
    func unsentWork() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.setNetworkAvailable(false)
        #expect(try await fixture.engine.unsentWork().isEmpty)
        #expect(try await fixture.engine.unsentWork().warning == nil)

        _ = try await fixture.engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        var other = draft
        other.clientId = "draft-2"
        _ = try await fixture.engine.draftSync.saveLocalDraft(other)
        other.clientId = "draft-3"
        _ = try await fixture.engine.draftSync.saveLocalDraft(other)
        _ = try await fixture.engine.outbox.archive(emailIds: ["em-1"])

        let unsent = try await fixture.engine.unsentWork()
        #expect(unsent == UnsentWork(messages: 1, drafts: 2, otherChanges: 1))
        #expect(unsent.warning == "1 message, 2 drafts and 1 other change haven't been sent or saved.")

        #expect(try await UnsentWork.ofAccounts(otherThan: "acc-test", in: fixture.database).isEmpty)
        #expect(try await UnsentWork.ofAccounts(otherThan: "acc-other", in: fixture.database) == unsent)

        await fixture.engine.setNetworkAvailable(true)
        _ = try await fixture.engine.flushOutbox()
        await fixture.engine.stopForBackground(within: .seconds(10))
        #expect(try await fixture.engine.unsentWork().isEmpty)
        await finish(fixture)
    }
}
