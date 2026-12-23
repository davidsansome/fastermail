import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Search Indexing")
struct SearchIndexingTests {
    private struct Fixture {
        let backend = MockJMAPBackend()
        let db: AppGroupDatabase
        let engine: SyncEngine

        /// Offline, so that nothing but indexing runs once the engine is listening.
        init(batchSize: Int) async throws {
            db = try AppGroupDatabase.openInMemory()
            engine = SyncEngine(
                accountId: "acc-test",
                client: await backend.makeClient(),
                database: db,
                configuration: SyncEngineConfiguration(ftsBatchSize: batchSize)
            )
            await engine.setNetworkAvailable(false)
        }

        /// Stores `ids` with their position as the date, in an order unrelated to it.
        func store(_ ids: [Int]) async throws {
            try await db.writer.write { db in
                for id in ids.sorted(by: { ($0 * 37) % 101 < ($1 * 37) % 101 }) {
                    try EmailRecord(
                        accountId: "acc-test", id: "e-\(id)", threadId: "t-\(id)",
                        receivedAt: Double(id), subject: "Subject zebra"
                    ).upsert(in: db)
                }
            }
        }

        func pending() async throws -> Int {
            try await db.reader.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails WHERE needsFtsIndex = 1") ?? 0
            }
        }

        func close() async {
            await engine.stopListening()
            await backend.teardown()
            try? db.close()
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test("A backlog of several batches is indexed in full, newest first, as is mail that arrives later")
    func drainsBacklogNewestFirst() async throws {
        let fixture = try await Fixture(batchSize: 4)
        try await fixture.db.writer.write { db in
            try db.execute(sql: """
                CREATE TABLE indexed (id TEXT);
                CREATE TRIGGER log_indexed AFTER UPDATE OF needsFtsIndex ON emails WHEN new.needsFtsIndex = 0
                BEGIN INSERT INTO indexed VALUES (new.id); END
            """)
        }
        try await fixture.store(Array(0..<30))

        await fixture.engine.startListening()
        #expect(try await waitUntil { try await fixture.pending() == 0 })
        let order = try await fixture.db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM indexed ORDER BY rowid")
        }
        #expect(order == (0..<30).reversed().map { "e-\($0)" })

        try await fixture.store(Array(30..<40))
        #expect(try await waitUntil { try await fixture.pending() == 0 })
        await fixture.close()
    }

    @Test("Stopping for the background leaves the rest, which is indexed on return")
    func stopsAndResumes() async throws {
        let fixture = try await Fixture(batchSize: 1)
        try await fixture.store(Array(0..<200))

        await fixture.engine.startListening()
        #expect(try await waitUntil { try await fixture.pending() < 200 })
        await fixture.engine.stopForBackground(within: .seconds(1))
        let left = try await fixture.pending()
        #expect(left > 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await fixture.pending() == left)

        // A maintenance task that is cancelled stops waiting.
        let maintenance = Task { await fixture.engine.indexAllPendingSearchEntries() }
        maintenance.cancel()
        await maintenance.value

        await fixture.engine.startListening()
        await fixture.engine.indexAllPendingSearchEntries()
        #expect(try await fixture.pending() == 0)
        await fixture.close()
    }

    @Test("A loop that was stopped doesn't take what its successor was asked for")
    func replacedLoopLeavesWaiters() async throws {
        let fixture = try await Fixture(batchSize: 4)
        // Holds the writer part way through the first batch.
        let entered = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let isFirst = Mutex(true)
        try await fixture.db.writer.write { db in
            db.add(function: DatabaseFunction("hold_once", argumentCount: 0) { _ in
                if isFirst.withLock({ defer { $0 = false }; return $0 }) {
                    entered.withLock { $0 = true }
                    release.wait()
                }
                return nil
            })
            try db.execute(sql: """
                CREATE TRIGGER hold BEFORE UPDATE OF needsFtsIndex ON emails BEGIN SELECT hold_once(); END
            """)
        }
        try await fixture.store(Array(0..<20))

        await fixture.engine.startListening()
        #expect(try await waitUntil { entered.withLock { $0 } })
        // Leaves a wake-up buffered for the loop about to be stopped.
        await fixture.engine.startListening()
        let stop = Task { await fixture.engine.stopListening() }
        #expect(try await waitUntil { await !fixture.engine.isListening })
        await fixture.engine.startListening()
        let maintenance = Task {
            await fixture.engine.indexAllPendingSearchEntries()
            return try await fixture.pending()
        }
        try await Task.sleep(for: .milliseconds(100))
        release.signal()

        #expect(try await maintenance.value == 0)
        await stop.value
        await fixture.close()
    }

    @Test("Maintenance indexes on an engine that never listened, and not on one that was stopped")
    func maintenanceRespectsStop() async throws {
        let fixture = try await Fixture(batchSize: 4)
        try await fixture.store(Array(0..<10))
        await fixture.engine.indexAllPendingSearchEntries()
        #expect(try await fixture.pending() == 0)

        // As signing out does while a maintenance task is running.
        await fixture.engine.stopListening()
        try await fixture.store(Array(10..<20))
        await fixture.engine.indexAllPendingSearchEntries()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await fixture.pending() == 10)
        await fixture.close()
    }

    @Test("A row that can't be indexed neither blocks the rest nor is tried again and again")
    func skipsBadRow() async throws {
        let fixture = try await Fixture(batchSize: 4)
        let attempts = Mutex(0)
        try await fixture.db.writer.write { db in
            db.add(function: DatabaseFunction("note_attempt", argumentCount: 0) { _ in
                attempts.withLock { $0 += 1 }
                return nil
            })
            // The newest, so it is in the way of everything else.
            try db.execute(sql: """
                CREATE TRIGGER fail_one BEFORE UPDATE OF needsFtsIndex ON emails
                WHEN old.id = 'e-19' AND new.needsFtsIndex = 0
                BEGIN SELECT note_attempt(); SELECT RAISE(ABORT, 'bad row'); END
            """)
        }
        try await fixture.store(Array(0..<20))

        await fixture.engine.startListening()
        #expect(try await waitUntil { try await fixture.pending() == 1 })
        try await fixture.store(Array(20..<30))
        #expect(try await waitUntil { try await fixture.pending() == 1 })
        await fixture.engine.indexAllPendingSearchEntries()
        #expect(attempts.withLock { $0 } == 1)
        // Its half-done entry was undone.
        let hits = try await fixture.db.reader.read { db in
            try FTS5Indexer().search(accountId: "acc-test", query: "zebra", limit: 100, in: db).map(\.email.id)
        }
        #expect(hits.count == 29 && !hits.contains("e-19"))
        await fixture.close()
    }

    @Test("Mail marked while the last batch is being indexed is picked up")
    func marksDuringLastBatch() async throws {
        let fixture = try await Fixture(batchSize: 4)
        try await fixture.db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER mark_again AFTER UPDATE OF needsFtsIndex ON emails
                WHEN new.id = 'e-0' AND new.needsFtsIndex = 0
                BEGIN UPDATE emails SET subject = 'Subject giraffe', needsFtsIndex = 1 WHERE id = 'e-5'; END
            """)
        }
        try await fixture.store(Array(0..<6))

        await fixture.engine.startListening()
        #expect(try await waitUntil {
            try await fixture.db.reader.read { db in
                try FTS5Indexer().search(accountId: "acc-test", query: "giraffe", in: db).map(\.email.id)
            } == ["e-5"]
        })
        await fixture.close()
    }

    @Test("Mail written by another process is indexed once the app is told of the change")
    func indexesExternalWrites() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("test.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let db = try AppGroupDatabase.openMainApp(
            at: url, observesSuspensionNotifications: false, observesDarwinChanges: false
        )
        let backend = MockJMAPBackend()
        let engine = SyncEngine(accountId: "acc-test", client: await backend.makeClient(), database: db)
        await engine.setNetworkAvailable(false)
        await engine.startListening()
        await engine.indexAllPendingSearchEntries()

        // As the Notification Service Extension writes: on a connection of its own.
        let other = try AppGroupDatabase.openForExtension(at: url)
        // Inside an access, so that no other test's extension suspends it.
        try other.withExtensionAccess(postDarwinNotificationOnSuccess: false) { writer in
            try writer.write { db in
                _ = try EmailRecord(
                    accountId: "acc-test", id: "pushed", threadId: "t", receivedAt: 1, subject: "Subject okapi"
                ).upsert(in: db)
            }
        }
        try db.notifyExternalChanges()

        #expect(try await waitUntil {
            try await db.reader.read { db in
                try !FTS5Indexer().search(accountId: "acc-test", query: "okapi", in: db).isEmpty
            }
        })
        await engine.stopListening()
        await backend.teardown()
        try? other.close()
        try? db.close()
    }

    @Test("Text in a backfilled body is found without another sync")
    func indexesBackfilledBodies() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-1",
            blobId: "blob-1",
            threadId: "t-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            size: 100,
            receivedAt: now,
            subject: "Hello",
            preview: "Hello",
            bodyValues: ["t1": EmailBodyValue(value: "The word is pangolin")],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")]
        ))
        let db = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(now: { now })
        )
        // Holds off the backfill that follows the bootstrap.
        await engine.setPrefetchEnvironmentOverride(
            PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false)
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // The mock returns bodies whether asked or not; a real bootstrap stores none.
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, plainTextExtracted = NULL, needsFtsIndex = 1")
        }
        await engine.indexAllPendingSearchEntries()
        try await Task.sleep(for: .milliseconds(400))

        await engine.setPrefetchEnvironmentOverride(
            PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false)
        )
        await engine.backfillBodies()
        #expect(try await waitUntil {
            try await db.reader.read { db in
                try !FTS5Indexer().search(accountId: "acc-test", query: "pangolin", in: db).isEmpty
            }
        })
        await engine.stopListening()
        await backend.teardown()
        try? db.close()
    }
}
