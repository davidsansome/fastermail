import Foundation
import GRDB
import Synchronization
import Testing
@testable import Storage

/// Serialized because suspension tests post `Database.suspendNotification` /
/// `Database.resumeNotification` on `NotificationCenter.default`.
@Suite("Database Lifecycle & Cross-Process Safety", .serialized)
struct AppGroupDatabaseTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastermail-storage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Migrations create all 18 tables and set PRAGMA user_version")
    func migrationsAndSchemaVersion() throws {
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }

        let version = try db.schemaVersion()
        #expect(version == Migrations.currentSchemaVersion)

        let tables = try db.reader.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
            )
        }

        let expectedTables = [
            "accounts",
            "contacts_cache",
            "email_mailboxes",
            "email_submissions",
            "emails",
            "emails_fts",
            "id_mappings",
            "identities",
            "local_drafts",
            "mailbox_history",
            "mailboxes",
            "notification_ledger",
            "pending_mutations",
            "saved_searches",
            "stale_emails",
            "sync_states",
            "thread_completeness",
            "thread_mailbox_summaries",
        ]
        for expected in expectedTables {
            #expect(tables.contains(expected), "Missing table: \(expected)")
        }
    }

    @Test("Migration v7 queues the mail of a v6 database to be checked, pinned first, but not local mail")
    func migrationFromV6() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v6_mailbox_history")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO sync_states (accountId, dataType, stateToken, oldestEagerSyncDate, updatedAt)
                VALUES ('acc', 'Email', 'e1', 1000, 0);
                INSERT INTO emails (accountId, id, threadId, receivedAt, keywordsJson)
                VALUES ('acc', 'a', 't1', 1, '{}'), ('acc', 'b', 't2', 1, '{"$flagged":true}'), ('acc', 'c-x', 't3', 1, '{}'), ('acc', 'C-srv', 't4', 1, '{}');
            """)
        }

        try Migrations.migrator.migrate(queue)

        let queued = try queue.read {
            try String.fetchAll($0, sql: "SELECT emailId FROM stale_emails ORDER BY priority, emailId")
        }
        #expect(queued == ["b", "C-srv", "a"])
    }

    @Test("Migration v6 adds mailbox_history to a v5 database, and owes the older-mail fetch again")
    func migrationFromV5() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v5_thread_completeness")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO sync_states (accountId, dataType, stateToken, oldestEagerSyncDate, updatedAt)
                VALUES ('acc', 'Email', 'e1', 1000, 0), ('acc', 'OlderEmail', 'done', NULL, 0)
            """)
        }

        try Migrations.migrator.migrate(queue)

        let (version, types, backTo) = try queue.read { db in
            (
                try Int.fetchOne(db, sql: "PRAGMA user_version"),
                try String.fetchAll(db, sql: "SELECT dataType FROM sync_states"),
                try MailboxHistory.reach(accountId: "acc", mailboxId: "mb", in: db)
            )
        }
        #expect(version == Migrations.currentSchemaVersion)
        #expect(types == ["Email"])
        // A mailbox nothing was recorded for reaches back to the start of the window.
        #expect(backTo == .since(1000))
    }

    @Test("A whole mailbox is told apart from one stored back to 1970 or before")
    func wholeMailboxIsExplicit() throws {
        let db = try AppGroupDatabase.openInMemory()
        try db.writer.write { db in
            func reach() throws -> MailboxHistory.Reach? {
                try MailboxHistory.reach(accountId: "acc", mailboxId: "mb", in: db)
            }
            func extend(_ to: MailboxHistory.Reach, last: String?) throws {
                try MailboxHistory.extend(accountId: "acc", mailboxId: "mb", to: to, lastEmailId: last, in: db)
            }

            try extend(.since(0), last: "a")
            #expect(try reach() == .since(0))
            try extend(.since(-5), last: "b")
            #expect(try reach() == .since(-5))
            try extend(.everything, last: nil)
            try extend(.since(10), last: "c")
            #expect(try reach() == .everything)

            try MailboxHistory.rewind(accountId: "acc", mailboxIds: ["mb"], to: 0, in: db)
            #expect(try reach() == .since(0))
        }
    }

    @Test("Leaving out an email at the frontier's own second starts that second again")
    func rewindAtTheFrontier() throws {
        let db = try AppGroupDatabase.openInMemory()
        try db.writer.write { db in
            try MailboxHistory.extend(accountId: "acc", mailboxId: "mb", to: .since(100), lastEmailId: "em-5", in: db)

            try MailboxHistory.rewind(accountId: "acc", mailboxIds: ["mb"], to: 100, in: db)

            #expect(try MailboxHistory.reach(accountId: "acc", mailboxId: "mb", in: db) == .since(100))
            #expect(try MailboxHistory.lastEmailId(accountId: "acc", mailboxId: "mb", in: db) == nil)
        }
    }

    @Test("A database left by the version with contact photos gets everything after it")
    func migratesFromContactPhotos() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v5_contact_photos")
        let oldVersion = try queue.write { db in
            try ContactCacheRecord(accountId: "acc", id: "c", email: "a@example.test", photoBlobId: "blob").insert(db)
            return try Int.fetchOne(db, sql: "PRAGMA user_version")
        }
        #expect(oldVersion == 5)
        try Migrations.migrator.migrate(queue)
        let (version, hasNewTables, contact) = try queue.read { db in
            (
                try Int.fetchOne(db, sql: "PRAGMA user_version"),
                try db.tableExists("thread_completeness"),
                try ContactCacheRecord.fetchOne(db)
            )
        }
        #expect(version == Migrations.currentSchemaVersion)
        #expect(hasNewTables)
        #expect(contact?.photoBlobId == "blob")
    }

    @Test("Adding contact photos to a database that has everything else keeps its version")
    func contactPhotosLast() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue)
        try queue.write { db in
            try db.execute(sql: "ALTER TABLE contacts_cache RENAME COLUMN photoBlobId TO avatarUrl")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v5_contact_photos'")
        }
        try Migrations.migrator.migrate(queue)
        let version = try queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }
        #expect(version == Migrations.currentSchemaVersion)
    }

    @Test("Migration v5 adds thread_completeness to a v4 database, keeping its mail")
    func migrationFromV4() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v4_body_cache_bookkeeping")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO sync_states (accountId, dataType, stateToken, updatedAt) VALUES ('acc', 'Thread', 't1', 0)
            """)
        }

        try Migrations.migrator.migrate(queue)

        let (version, token, rows) = try queue.read { db in
            (
                try Int.fetchOne(db, sql: "PRAGMA user_version"),
                try String.fetchOne(db, sql: "SELECT stateToken FROM sync_states"),
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread_completeness")
            )
        }
        #expect(version == Migrations.currentSchemaVersion)
        #expect(token == "t1")
        #expect(rows == 0)
    }

    @Test("Migration v8 owes an upload to each draft the server lacks, once")
    func migrationFromV7OwesDraftUploads() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v7_stale_emails")
        try queue.write { db in
            // Each was last saved at 100.
            for (id, serverId) in [
                ("never", nil), ("edited", "s-edited"), ("unchanged", "s-unchanged"), ("elsewhere", "s-elsewhere"),
                ("queued", nil), ("sending", nil), ("refused", nil), ("in-doubt", nil),
            ] as [(String, String?)] {
                // Not `LocalDraftRecord`, which has columns added since.
                try db.execute(
                    sql: "INSERT INTO local_drafts (accountId, clientId, serverEmailId, updatedAt) VALUES ('acc', ?, ?, 100)",
                    arguments: [id, serverId]
                )
            }
            for (serverId, uploadedAt) in [("s-edited", 50.0), ("s-unchanged", 100.0)] {
                try db.execute(
                    sql: "INSERT INTO id_mappings (accountId, entityType, clientId, serverId, createdAt) VALUES ('acc', 'Email', ?, ?, ?)",
                    arguments: ["c-\(serverId)", serverId, uploadedAt]
                )
            }
            for (target, type, state, at) in [
                ("queued", "draftSync", "queued", 90.0), ("sending", "submitEmail", "queued", 90),
                ("refused", "draftSync", "failed", 110), ("in-doubt", "draftSync", "needsReconcile", 90),
            ] {
                try db.execute(
                    sql: """
                        INSERT INTO pending_mutations
                            (accountId, id, mutationType, targetId, payloadJson, state, createdAt, updatedAt)
                        VALUES ('acc', ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [target, type, target, "{\"localDraftId\":\"\(target)\"}", state, at, at]
                )
            }
        }

        try Migrations.migrator.migrate(queue)

        let (added, inDoubtRevision) = try queue.read { db in
            (
                try String.fetchAll(db, sql: """
                    SELECT targetId FROM pending_mutations
                    WHERE id <> targetId AND mutationType = 'draftSync' AND state = 'queued' ORDER BY targetId
                """),
                try Int.fetchOne(db, sql: "SELECT json_extract(payloadJson, '$.revision') FROM pending_mutations WHERE id = 'in-doubt'")
            )
        }
        #expect(added == ["edited", "never"])
        // Saved since that attempt was made, so it goes again once the attempt is looked up.
        #expect(inDoubtRevision == 1)
    }

    @Test("Migration v11 records the mail announced just before it as announced, and nothing newer")
    func migrationFromV10RecordsAnnouncedMail() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v10_draft_reply_to")
        try queue.write { db in
            try AccountRecord(accountId: "acc", email: "user@example.com", lastNotifiedReceivedAt: 10_000).insert(db)
            for (id, receivedAt) in [("long-ago", 9_000.0), ("recent", 9_900), ("last", 10_000), ("new", 10_001)] {
                try EmailRecord(accountId: "acc", id: id, threadId: id, receivedAt: receivedAt, subject: id)
                    .upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: false)
            }
        }
        try Migrations.migrator.migrate(queue)
        let recorded = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT emailId FROM notification_ledger WHERE isAnnounced = 1 ORDER BY receivedAt")
        }
        #expect(recorded == ["recent", "last"])
    }

    @Test("NSE openForExtension rejects missing database without creating a file")
    func nseRejectsMissingDatabase() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("missing.sqlite")
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))

        #expect(throws: StorageError.schemaVersionMismatch(expected: Migrations.currentSchemaVersion, found: 0)) {
            _ = try AppGroupDatabase.openForExtension(at: dbURL)
        }
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))
    }

    @Test("NSE openForExtension refuses mismatched user_version and never runs migrations")
    func nseRejectsMismatchedSchemaVersion() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Case 1: unmigrated DB with user_version = 0
        let unmigratedURL = dir.appendingPathComponent("unmigrated.sqlite")
        do {
            let rawQueue = try DatabaseQueue(path: unmigratedURL.path)
            try rawQueue.write { db in
                try db.execute(sql: "CREATE TABLE dummy (id INTEGER PRIMARY KEY)")
            }
            try rawQueue.close()
        }

        #expect(throws: StorageError.schemaVersionMismatch(expected: Migrations.currentSchemaVersion, found: 0)) {
            _ = try AppGroupDatabase.openForExtension(at: unmigratedURL)
        }

        // Verify NSE did NOT run migrations on the unmigrated database.
        do {
            let checkQueue = try DatabaseQueue(path: unmigratedURL.path)
            let tables = try checkQueue.read { db in
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            }
            #expect(!tables.contains("emails"))
            #expect(tables.contains("dummy"))
            try checkQueue.close()
        }

        // Case 2: future schema DB with user_version = 99
        let futureURL = dir.appendingPathComponent("future.sqlite")
        let mainDB = try AppGroupDatabase.openMainApp(at: futureURL, observesDarwinChanges: false)
        try mainDB.writer.write { db in
            try db.execute(sql: "PRAGMA user_version = 99")
        }
        try mainDB.close()

        #expect(throws: StorageError.schemaVersionMismatch(expected: Migrations.currentSchemaVersion, found: 99)) {
            _ = try AppGroupDatabase.openForExtension(at: futureURL)
        }
    }

    @Test("NSE openForExtension opens lightweight DatabaseQueue and writes visible to main app")
    func nseAndMainAppCrossProcessSharing() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("shared.sqlite")
        let notifName = "com.davidsansome.fastermail.test.\(UUID().uuidString)"

        let mainDB = try AppGroupDatabase.openMainApp(
            at: dbURL,
            observesDarwinChanges: false,
            darwinNotificationName: notifName
        )
        defer { try? mainDB.close() }
        #expect(mainDB.mode == .mainApp)
        #expect(mainDB.pool != nil)
        #expect(mainDB.queue == nil)

        let nseDB = try AppGroupDatabase.openForExtension(
            at: dbURL,
            darwinNotificationName: notifName
        )
        defer { try? nseDB.close() }
        #expect(nseDB.mode == .extension)
        #expect(nseDB.queue != nil)
        #expect(nseDB.pool == nil)

        try nseDB.withExtensionAccess(postDarwinNotificationOnSuccess: true) { writer in
            try writer.write { db in
                let account = AccountRecord(
                    accountId: "acc-1",
                    displayName: "David",
                    email: "david@fastermail.test",
                    lastSuccessfulNSEWriteAt: 1_700_000_000
                )
                try account.save(db)
            }
        }
        // Resume mainDB after NSE's withExtensionAccess posted suspendNotification on shared NotificationCenter.default.
        mainDB.resume()

        let fetched = try mainDB.reader.read { db in
            try AccountRecord.fetchOne(db, sql: "SELECT * FROM accounts WHERE accountId = ?", arguments: ["acc-1"])
        }
        #expect(fetched?.email == "david@fastermail.test")
        #expect(fetched?.lastSuccessfulNSEWriteAt == 1_700_000_000)
    }

    @Test("DatabasePool suspend blocks access until resume is called")
    func databasePoolSuspendAndResume() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("suspend.sqlite")
        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        defer {
            mainDB.resume()
            try? mainDB.close()
        }

        // Write works before suspend.
        try mainDB.writer.write { db in
            try AccountRecord(accountId: "acc-suspend", email: "test@example.com").save(db)
        }

        // Suspend should cause SQLite access to fail with SQLITE_ABORT or SQLITE_INTERRUPT.
        mainDB.suspend()

        var caughtSuspensionError = false
        do {
            try mainDB.writer.write { db in
                try AccountRecord(accountId: "acc-during-suspend", email: "nope@example.com").save(db)
            }
        } catch let error as DatabaseError {
            caughtSuspensionError = (error.resultCode == .SQLITE_ABORT || error.resultCode == .SQLITE_INTERRUPT)
        }
        #expect(caughtSuspensionError, "Expected SQLITE_ABORT or SQLITE_INTERRUPT while suspended")

        // Resume restores access.
        mainDB.resume()

        try mainDB.writer.write { db in
            try AccountRecord(accountId: "acc-after-resume", email: "ok@example.com").save(db)
        }
        let count = try mainDB.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accounts")
        }
        #expect(count == 2)
    }

    @Test("DarwinNotifier posts and delivers notifications, and cancels cleanly")
    func darwinNotifierDeliveryAndCancellation() async throws {
        let notifName = "com.davidsansome.fastermail.test.darwin.\(UUID().uuidString)"
        let notifier = DarwinNotifier.shared

        let counter = CounterBox()
        let token = notifier.observe(name: notifName) {
            counter.increment()
        }

        notifier.post(name: notifName)

        // Wait briefly for CFNotificationCenter delivery on Darwin.
        let deadline = Date().addingTimeInterval(2.0)
        while counter.value == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(counter.value >= 1)

        let countBeforeCancel = counter.value
        token.cancel()

        notifier.post(name: notifName)
        try await Task.sleep(for: .milliseconds(80))
        #expect(counter.value == countBeforeCancel)
    }

    @Test("Darwin notification from NSE automatically refreshes main-app ValueObservation")
    func darwinNotificationRefreshesMainAppObservation() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("observe.sqlite")
        let notifName = "com.davidsansome.fastermail.test.obs.\(UUID().uuidString)"

        let mainDB = try AppGroupDatabase.openMainApp(
            at: dbURL,
            observesDarwinChanges: true,
            darwinNotificationName: notifName
        )
        defer {
            mainDB.resume()
            try? mainDB.close()
        }

        let observedCounts = ObservedBox<[Int]>([])
        let observation = ValueObservation.tracking { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accounts") ?? 0
        }
        let cancellable = observation.start(
            in: mainDB.reader,
            scheduling: .async(onQueue: .global()),
            onError: { _ in },
            onChange: { count in
                observedCounts.mutate { $0.append(count) }
            }
        )
        defer { cancellable.cancel() }

        // Wait for initial observation emission (0).
        let initDeadline = Date().addingTimeInterval(2.0)
        while observedCounts.value.isEmpty && Date() < initDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(observedCounts.value.first == 0)

        // Write from a separate NSE DatabaseQueue connection and post Darwin notification.
        // As from its own process: its suspensions don't reach the app's database.
        let nseDB = try AppGroupDatabase.openForExtension(
            at: dbURL,
            darwinNotificationName: notifName,
            owner: ExtensionOwner(notificationCenter: NotificationCenter())
        )
        defer { try? nseDB.close() }

        try await nseDB.writer.write { db in
            try AccountRecord(accountId: "acc-nse", email: "nse@fastermail.test").save(db)
        }
        nseDB.postCrossProcessChangeNotification()

        let updateDeadline = Date().addingTimeInterval(2.0)
        while observedCounts.value.last != 1 && Date() < updateDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(observedCounts.value.last == 1)
    }

    @Test("Darwin notifications received while suspended are replayed on resume")
    func darwinNotificationReplayedOnResume() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("replay.sqlite")
        let notifName = "com.davidsansome.fastermail.test.replay.\(UUID().uuidString)"

        let mainDB = try AppGroupDatabase.openMainApp(
            at: dbURL,
            observesDarwinChanges: true,
            darwinNotificationName: notifName
        )
        defer {
            mainDB.resume()
            try? mainDB.close()
        }

        let observedCounts = ObservedBox<[Int]>([])
        let observation = ValueObservation.tracking { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accounts") ?? 0
        }
        let cancellable = observation.start(
            in: mainDB.reader,
            scheduling: .async(onQueue: .global()),
            onError: { _ in },
            onChange: { count in
                observedCounts.mutate { $0.append(count) }
            }
        )
        defer { cancellable.cancel() }

        let initDeadline = Date().addingTimeInterval(2.0)
        while observedCounts.value.isEmpty && Date() < initDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(observedCounts.value.first == 0)

        // Suspend main app before external write + Darwin notification.
        mainDB.suspend()

        // Write from a raw non-suspended queue simulating a separate NSE process.
        let externalQueue = try DatabaseQueue(path: dbURL.path)
        try await externalQueue.write { db in
            try AccountRecord(accountId: "acc-while-suspended", email: "bg@fastermail.test").save(db)
        }
        try externalQueue.close()

        DarwinNotifier.shared.post(name: notifName)
        try await Task.sleep(for: .milliseconds(60))

        // Now resume main app -> queued Darwin refresh should replay and update ValueObservation!
        mainDB.resume()

        let replayDeadline = Date().addingTimeInterval(2.0)
        while observedCounts.value.last != 1 && Date() < replayDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(observedCounts.value.last == 1)
    }

    @Test("An access ending as another begins never leaves that one suspended")
    func concurrentExtensionAccessNeverRunsSuspended() throws {
        // Its own center: what is checked is the order of the posts, and other tests' databases stay up.
        let center = NotificationCenter()
        let db = try AppGroupDatabase.openInMemory(notificationCenter: center)
        defer { try? db.close() }
        let isSuspended = Mutex(false)
        let observers = [
            center.addObserver(forName: Database.suspendNotification, object: nil, queue: nil) { _ in
                // Slow to take effect, which widens the gap an overlapping access could slip into.
                usleep(50)
                isSuspended.withLock { $0 = true }
            },
            center.addObserver(forName: Database.resumeNotification, object: nil, queue: nil) { _ in
                isSuspended.withLock { $0 = false }
            },
        ]
        defer { observers.forEach(center.removeObserver) }
        let ranSuspended = Mutex(0)

        // Few threads with pauses between, so that the count keeps reaching zero.
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            for _ in 0..<200 {
                usleep(UInt32.random(in: 0...400))
                _ = try? db.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in
                    // Longer than a suspension takes to land.
                    usleep(100)
                    if isSuspended.withLock({ $0 }) {
                        ranSuspended.withLock { $0 += 1 }
                    }
                }
            }
        }

        #expect(ranSuspended.withLock { $0 } == 0)
        #expect(isSuspended.withLock { $0 }, "The last access out suspends")
    }

    @Test("Overlapping NSE withExtensionAccess scopes do not prematurely suspend active writes")
    func overlappingExtensionAccessRefCounting() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("overlap.sqlite")
        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        try mainDB.close()

        let nseDB = try AppGroupDatabase.openForExtension(at: dbURL)
        defer {
            nseDB.resume()
            try? nseDB.close()
        }

        try nseDB.withExtensionAccess(postDarwinNotificationOnSuccess: false) { outerWriter in
            // Inner overlapping scope enters and exits while outer scope is still active.
            try nseDB.withExtensionAccess(postDarwinNotificationOnSuccess: false) { innerWriter in
                try innerWriter.write { db in
                    try AccountRecord(accountId: "acc-inner", email: "inner@test").save(db)
                }
            }
            // Outer scope MUST still be able to write (not interrupted by inner scope's defer).
            try outerWriter.write { db in
                try AccountRecord(accountId: "acc-outer", email: "outer@test").save(db)
            }
        }

        nseDB.resume()
        let count = try nseDB.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accounts")
        }
        #expect(count == 2)
    }

    @Test("pending_mutations state CHECK constraint and all records round-trip scoped by accountId")
    func recordsRoundTripAndAccountScoping() throws {
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }

        try db.writer.write { db in
            // Two accounts sharing identical entity IDs must not collide.
            for acc in ["acc-1", "acc-2"] {
                try AccountRecord(accountId: acc, email: "\(acc)@example.com").save(db)
                try SyncStateRecord(accountId: acc, dataType: "Email", stateToken: "st-\(acc)", oldestEagerSyncDate: 1000).save(db)
                try MailboxRecord(accountId: acc, id: "mb-inbox", name: "Inbox", role: "inbox").save(db)
                try IdentityRecord(accountId: acc, id: "id-1", name: "User", email: "\(acc)@example.com").save(db)
                try ContactCacheRecord(accountId: acc, id: "c-1", displayName: "Alice", email: "ALICE@Example.com").save(db)
                try EmailSubmissionRecord(accountId: acc, id: "sub-1", identityId: "id-1", emailId: "e-1", undoStatus: SubmissionUndoStatus.pending.rawValue).save(db)
                try LocalDraftRecord(accountId: acc, clientId: "draft-1", subject: "Draft \(acc)").save(db)
                try IDMappingRecord(accountId: acc, entityType: "email", clientId: "c-e1", serverId: "s-e1").save(db)
                try SavedSearchRecord(accountId: acc, id: "ss-1", name: "Unread", query: "is:unread").save(db)
                try PendingMutationRecord(
                    accountId: acc,
                    id: "mut-1",
                    mutationType: "emailUpdate",
                    targetId: "e-1",
                    payloadJson: "{\"keywords\":{\"$seen\":true}}",
                    messageIdHeader: "<msg-1@fastermail.test>",
                    preRequestState: "s1",
                    ackedNewState: nil,
                    dependsOnClientId: "draft-1",
                    state: .queued
                ).save(db)
            }
        }

        // Verify valid pending_mutations state transitions and rejection of invalid states.
        for validState in [PendingMutationState.queued, .inFlight, .needsReconcile, .acked, .failed] {
            try db.writer.write { db in
                try db.execute(
                    sql: "UPDATE pending_mutations SET state = ? WHERE accountId = 'acc-1' AND id = 'mut-1'",
                    arguments: [validState.rawValue]
                )
            }
        }

        #expect(throws: DatabaseError.self) {
            try db.writer.write { db in
                try db.execute(
                    sql: "UPDATE pending_mutations SET state = 'invalid_state' WHERE accountId = 'acc-1' AND id = 'mut-1'"
                )
            }
        }

        let acc1Draft = try db.reader.read { db in
            try LocalDraftRecord.fetchOne(db, sql: "SELECT * FROM local_drafts WHERE accountId = 'acc-1' AND clientId = 'draft-1'")
        }
        let acc2Draft = try db.reader.read { db in
            try LocalDraftRecord.fetchOne(db, sql: "SELECT * FROM local_drafts WHERE accountId = 'acc-2' AND clientId = 'draft-1'")
        }
        #expect(acc1Draft?.subject == "Draft acc-1")
        #expect(acc2Draft?.subject == "Draft acc-2")
    }

    @Test("An access on one notification centre leaves those on another alone")
    func accessesAreCountedByNotificationCenter() throws {
        let posts = Mutex<[Notification.Name]>([])
        let center = NotificationCenter()
        let observers = [Database.resumeNotification, Database.suspendNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in posts.withLock { $0.append(name) } }
        }
        defer { observers.forEach(center.removeObserver) }
        let db = try AppGroupDatabase.openInMemory(notificationCenter: center)
        let other = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())

        try other.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in
            try db.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in }
        }

        #expect(posts.withLock { $0 } == [Database.resumeNotification, Database.suspendNotification])
    }

    @Test("A push that runs out of time doesn't suspend the database under another")
    func expiryLeavesOtherAccessesRunning() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("expiry.sqlite")
        try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false).close()
        let expiring = try AppGroupDatabase.openForExtension(at: dbURL)
        let running = try AppGroupDatabase.openForExtension(at: dbURL)
        let last = try AppGroupDatabase.openForExtension(at: dbURL)
        defer { [expiring, running, last].forEach { try? $0.close() } }
        func store(_ id: String, in writer: any DatabaseWriter) throws {
            try writer.write { try AccountRecord(accountId: id, email: "\(id)@fastermail.test").save($0) }
        }

        try running.withExtensionAccess(postDarwinNotificationOnSuccess: false) { writer in
            try expiring.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in
                expiring.markTerminallyExpired()
                try store("during", in: writer)
            }
            try store("after", in: writer)

            // One that begins after it.
            try last.withExtensionAccess(postDarwinNotificationOnSuccess: false) { try store("later", in: $0) }

            // With nobody left, it is suspended at once.
            running.markTerminallyExpired()
            #expect(throws: DatabaseError.self) { try store("too late", in: writer) }
        }

        let stored = try DatabaseQueue(path: dbURL.path).read { try String.fetchSet($0, sql: "SELECT accountId FROM accounts") }
        #expect(stored == ["during", "after", "later"])
    }

    @Test("A database opened and not used yet is suspended, but readable")
    func openedDatabaseIsSuspended() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("opened.sqlite")
        try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false).close()
        let db = try AppGroupDatabase.openForExtension(at: dbURL)
        defer { try? db.close() }

        #expect(try db.schemaVersion() == Migrations.currentSchemaVersion)
        #expect(throws: DatabaseError.self) {
            try db.writer.write { try AccountRecord(accountId: "a", email: "a@fastermail.test").save($0) }
        }
        try db.withExtensionAccess(postDarwinNotificationOnSuccess: false) { writer in
            try writer.write { try AccountRecord(accountId: "a", email: "a@fastermail.test").save($0) }
        }
    }

    /// Whether the databases listening to `center` are suspended; `nil` until something is posted.
    private final class Suspension: Sendable {
        let center = NotificationCenter()
        private let state = Mutex<Bool?>(nil)
        var isSuspended: Bool? { state.withLock { $0 } }

        init() {
            for (name, value) in [(Database.suspendNotification, true), (Database.resumeNotification, false)] {
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.state.withLock { $0 = value }
                }
            }
        }
    }

    /// An opening or an access on its own thread, held halfway until told to finish.
    private final class HeldUse: Sendable {
        private let arrived = DispatchSemaphore(value: 0), leave = DispatchSemaphore(value: 0)
        private let done = DispatchSemaphore(value: 0)
        private let state = Mutex<(isInside: Bool, opened: AppGroupDatabase?)>((false, nil))
        var isInside: Bool { state.withLock { $0.isInside } }

        init(_ work: @escaping @Sendable (_ hold: @escaping @Sendable () -> Void) throws -> AppGroupDatabase?) {
            Thread.detachNewThread { [self] in
                let opened = try? work {
                    self.state.withLock { $0.isInside = true }
                    self.arrived.signal()
                    self.leave.wait()
                }
                state.withLock { $0 = (false, opened) }
                arrived.signal()
                done.signal()
            }
            arrived.wait()
        }

        func finish() -> AppGroupDatabase? {
            leave.signal()
            done.wait()
            return state.withLock { $0.opened }
        }
    }

    @Test("The extension's databases are suspended exactly when none is in use, whatever overlaps", arguments: 0..<20)
    func suspendedExactlyWhenUnused(seed: Int) throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("model.sqlite")
        try AppGroupDatabase.openMainApp(at: dbURL, observesSuspensionNotifications: false, observesDarwinChanges: false).close()

        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1
        func random(_ bound: Int) -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state % UInt64(bound))
        }
        let suspension = Suspension()
        // One owner per push. It may open several databases, one after another or at once.
        var owners: [ExtensionOwner] = []
        var expired = Set<Int>()
        var databases: [(database: AppGroupDatabase, owner: Int)] = []
        var uses: [(held: HeldUse, owner: Int)] = []
        var history: [String] = []

        func finish(_ index: Int) {
            let (held, owner) = uses.remove(at: index)
            guard let opened = held.finish() else { return }
            #expect(!expired.contains(owner), "opened though expired, after \(history.joined(separator: ", "))")
            databases.append((opened, owner))
        }
        func check() {
            guard suspension.isSuspended != nil else { return }
            let isInUse = uses.contains { !expired.contains($0.owner) }
            #expect(suspension.isSuspended == !isInUse, "after \(history.joined(separator: ", "))")
        }
        func begin(_ held: HeldUse, by owner: Int) {
            #expect(held.isInside == !expired.contains(owner), "after \(history.joined(separator: ", "))")
            if held.isInside { uses.append((held, owner)) }
        }

        for _ in 0..<60 {
            switch random(8) {
            case 0, 1:
                guard uses.count < 4 else { continue }
                if owners.isEmpty || random(2) == 0 { owners.append(ExtensionOwner(notificationCenter: suspension.center)) }
                let index = max(0, owners.count - 1 - random(3))
                let owner = owners[index]
                // One in three is refused at the end.
                let version = Migrations.currentSchemaVersion + (random(3) == 0 ? 1 : 0)
                history.append("open \(version) by \(index)")
                begin(HeldUse { hold in
                    var configuration = Configuration()
                    configuration.prepareDatabase { _ in hold() }
                    return try AppGroupDatabase.openForExtension(
                        at: dbURL, expectedSchemaVersion: version, configuration: configuration, owner: owner
                    )
                }, by: index)
            case 2, 3, 4:
                guard uses.count < 4, !databases.isEmpty else { continue }
                let (database, owner) = databases[random(databases.count)]
                history.append("use by \(owner)")
                begin(HeldUse { hold in
                    try database.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in hold() }
                    return nil
                }, by: owner)
            case 5, 6:
                guard !uses.isEmpty else { continue }
                let index = random(uses.count)
                history.append("end \(index)")
                finish(index)
            default:
                guard !owners.isEmpty else { continue }
                // Whatever it is doing: nothing yet, opening, or using what it opened.
                let index = max(0, owners.count - 1 - random(3))
                history.append("expire \(index)")
                expired.insert(index)
                if let own = databases.first(where: { $0.owner == index }), random(2) == 0 {
                    own.database.markTerminallyExpired()
                } else {
                    owners[index].expire()
                }
            }
            check()
        }
        while !uses.isEmpty {
            history.append("end 0")
            finish(0)
            check()
        }
    }

    @Test("Once an expiry returns, the database is suspended, though its access was just ending")
    func expiryAsAnAccessEnds() throws {
        for _ in 0..<2000 {
            let suspension = Suspension()
            let db = try AppGroupDatabase.openInMemory(runMigrations: false, notificationCenter: suspension.center)
            let inside = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            let thread = Thread {
                _ = try? db.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in inside.signal() }
                done.signal()
            }
            // Slow, for the expiry to get in between its steps.
            thread.qualityOfService = .background
            thread.start()
            inside.wait()
            // From before the access ends to after.
            for _ in 0..<Int.random(in: 0...600) { _ = db.isTerminallyExpired }
            db.markTerminallyExpired()
            let isSuspended = suspension.isSuspended
            #expect(isSuspended == true)
            done.wait()
            #expect(suspension.isSuspended == true)
        }
    }

    @Test("markTerminallyExpired permanently blocks resume and withExtensionAccess in NSE mode")
    func terminalExpirationBlocksReopeningWAL() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("terminal-expire.sqlite")
        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        try mainDB.close()

        let nseDB = try AppGroupDatabase.openForExtension(at: dbURL)
        defer { try? nseDB.close() }

        #expect(!nseDB.isTerminallyExpired)
        nseDB.markTerminallyExpired()
        #expect(nseDB.isTerminallyExpired)

        // resume() must be a permanent no-op after terminal expiration.
        nseDB.resume()
        #expect(nseDB.isTerminallyExpired)

        // withExtensionAccess must throw databaseTerminallyExpired without executing body or reopening WAL.
        var bodyCalled = false
        #expect(throws: StorageError.databaseTerminallyExpired) {
            try nseDB.withExtensionAccess(postDarwinNotificationOnSuccess: false) { _ in
                bodyCalled = true
            }
        }
        #expect(!bodyCalled)
    }

    @Test("Migration v2 adds symbolName, fromEmail, inReplyToJson, referencesJson, and lastNotifiedReceivedAt cleanly")
    func migrationV2SchemaAndRecordRoundTrip() throws {
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }

        #expect(try db.schemaVersion() == Migrations.currentSchemaVersion)

        try db.writer.write { db in
            let account = AccountRecord(
                accountId: "acc-v2",
                email: "user@example.com",
                lastNotifiedReceivedAt: 1_750_000_123
            )
            try account.save(db)

            let savedSearch = SavedSearchRecord(
                accountId: "acc-v2",
                id: "ss-v2",
                name: "Receipts",
                query: "subject:receipt",
                symbolName: "doc.text.magnifyingglass"
            )
            try savedSearch.save(db)

            let draft = LocalDraftRecord(
                accountId: "acc-v2",
                clientId: "draft-v2",
                subject: "Wildcard draft",
                fromEmail: "alias@example.com"
            )
            try draft.save(db)

            let email = EmailRecord(
                accountId: "acc-v2",
                id: "em-v2",
                threadId: "th-v2",
                messageIdHeader: "msg-2@example.com",
                receivedAt: 1_750_000_000,
                subject: "Re: Hello",
                inReplyToJson: StorageJSON.encode(["msg-1@example.com"]),
                referencesJson: StorageJSON.encode(["msg-0@example.com", "msg-1@example.com"])
            )
            try email.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: false)

            // Upserting metadata with nil threading headers preserves existing inReplyToJson/referencesJson.
            let metadataUpdate = EmailRecord(
                accountId: "acc-v2",
                id: "em-v2",
                threadId: "th-v2",
                receivedAt: 1_750_000_000,
                subject: "Re: Hello",
                keywordsJson: StorageJSON.encode(["$seen": true])
            )
            try metadataUpdate.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: false)
        }

        let (acc, ss, draft, email) = try db.reader.read { db in
            let a = try AccountRecord.fetchOne(db, sql: "SELECT * FROM accounts WHERE accountId = 'acc-v2'")
            let s = try SavedSearchRecord.fetchOne(db, sql: "SELECT * FROM saved_searches WHERE id = 'ss-v2'")
            let d = try LocalDraftRecord.fetchOne(db, sql: "SELECT * FROM local_drafts WHERE clientId = 'draft-v2'")
            let e = try EmailRecord.fetchOne(accountId: "acc-v2", id: "em-v2", in: db)
            return (a, s, d, e)
        }

        #expect(acc?.lastNotifiedReceivedAt == 1_750_000_123)
        #expect(ss?.symbolName == "doc.text.magnifyingglass")
        #expect(draft?.fromEmail == "alias@example.com")
        #expect(email?.parsedInReplyTo == ["msg-1@example.com"])
        #expect(email?.parsedReferences == ["msg-0@example.com", "msg-1@example.com"])
    }

    @Test("Migration v4 keeps cached bodies and dates them from the upgrade")
    func migrationV4KeepsCachedBodies() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v3_mailbox_sidebar_visibility")
        try queue.write { db in
            for (id, fetched) in [("cached", 1), ("missing", 0)] {
                try db.execute(
                    sql: "INSERT INTO emails (accountId, id, threadId, receivedAt, bodyFetched, htmlBody) VALUES ('a', ?, 't', 1, ?, 'x')",
                    arguments: [id, fetched]
                )
            }
        }
        try Migrations.migrator.migrate(queue)

        let dates = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT bodyFetchedAt, htmlBody FROM emails ORDER BY id")
        }
        let cachedAt: Double? = dates[0]["bodyFetchedAt"]
        let missingAt: Double? = dates[1]["bodyFetchedAt"]
        #expect(abs((cachedAt ?? 0) - Date().timeIntervalSince1970) < 60)
        #expect(dates[0]["htmlBody"] == "x")
        #expect(missingAt == nil)
    }

    @Test("Migration v3 adds sidebarVisibility defaulting to alwaysShow and supports update helper")
    func migrationV3SidebarVisibilityRoundTrip() throws {
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }

        #expect(try db.schemaVersion() == Migrations.currentSchemaVersion)

        try db.writer.write { db in
            // Raw SQL insert without specifying sidebarVisibility verifies DEFAULT 'alwaysShow'.
            try db.execute(
                sql: """
                    INSERT INTO mailboxes (accountId, id, name, sortOrder, totalEmails, unreadEmails, totalThreads, unreadThreads, isSubscribed)
                    VALUES ('acc-v3', 'mb-default', 'Projects', 10, 5, 1, 3, 1, 1)
                """
            )
            let fetchedDefault = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = 'acc-v3' AND id = 'mb-default'"
            )
            #expect(fetchedDefault?.sidebarVisibility == .alwaysShow)

            // Round-trip all 4 SidebarVisibility values and verify updateSidebarVisibility helper.
            for (index, visibility) in SidebarVisibility.allCases.enumerated() {
                let mb = MailboxRecord(
                    accountId: "acc-v3",
                    id: "mb-vis-\(index)",
                    name: "Label-\(index)",
                    sidebarVisibility: visibility
                )
                try mb.save(db)

                let roundTripped = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = 'acc-v3' AND id = ?",
                    arguments: ["mb-vis-\(index)"]
                )
                #expect(roundTripped?.sidebarVisibility == visibility)
            }

            try MailboxRecord.updateSidebarVisibility(
                .hideIfNoUnread,
                accountId: "acc-v3",
                mailboxId: "mb-default",
                in: db
            )
            let updated = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = 'acc-v3' AND id = 'mb-default'"
            )
            #expect(updated?.sidebarVisibility == .hideIfNoUnread)

            // Unrelated mailbox remains untouched.
            let untouched = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = 'acc-v3' AND id = 'mb-vis-3'"
            )
            #expect(untouched?.sidebarVisibility == .alwaysHide)
        }
    }

    @Test("EmailRecord.isDraft accurately reflects $draft keyword")
    func emailRecordIsDraft() {
        let draftEmail = EmailRecord(
            accountId: "acc-1",
            id: "em-draft",
            threadId: "th-1",
            receivedAt: 1_750_000_000,
            keywordsJson: StorageJSON.encode(["$draft": true, "$seen": true])
        )
        let sentEmail = EmailRecord(
            accountId: "acc-1",
            id: "em-sent",
            threadId: "th-1",
            receivedAt: 1_750_000_010,
            keywordsJson: StorageJSON.encode(["$seen": true])
        )
        let clearedDraft = EmailRecord(
            accountId: "acc-1",
            id: "em-cleared",
            threadId: "th-1",
            receivedAt: 1_750_000_020,
            keywordsJson: StorageJSON.encode(["$draft": false, "$seen": true])
        )

        #expect(draftEmail.isDraft == true)
        #expect(sentEmail.isDraft == false)
        #expect(clearedDraft.isDraft == false)
    }

    @Test("Scheduled list excludes sends in their Undo Send window")
    func fetchScheduledExcludesUndoSendHolds() throws {
        let db = try AppGroupDatabase.openInMemory()
        let ids = try db.writer.write { db -> [String] in
            let envelopes: [(String, String?)] = [
                ("undo", #"{"mailFrom":{"email":"a@example.com","parameters":{"HOLDFOR":"10"}},"rcptTo":[]}"#),
                ("until", #"{"mailFrom":{"email":"a@example.com","parameters":{"HOLDUNTIL":"2026-12-25T00:00:00Z"}},"rcptTo":[]}"#),
                ("long-hold", #"{"mailFrom":{"email":"a@example.com","parameters":{"HOLDFOR":"86400"}},"rcptTo":[]}"#),
                ("no-params", #"{"mailFrom":{"email":"a@example.com","parameters":null},"rcptTo":[]}"#),
                ("no-envelope", nil),
            ]
            for (index, item) in envelopes.enumerated() {
                try EmailSubmissionRecord(
                    accountId: "acc-1", id: item.0, identityId: "id-1", emailId: "e", envelopeJson: item.1,
                    sendAt: Double(index), undoStatus: SubmissionUndoStatus.pending.rawValue
                ).save(db)
            }
            return try EmailSubmissionRecord.fetchScheduled(accountId: "acc-1", in: db).map(\.id)
        }
        #expect(ids == ["until", "long-hold", "no-params", "no-envelope"])
    }
}

private final class CounterBox: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}

private final class ObservedBox<T: Sendable>: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    var value: T {
        lock.withLock { storage }
    }

    func mutate(_ transform: (inout T) -> Void) {
        lock.withLock { transform(&storage) }
    }
}
