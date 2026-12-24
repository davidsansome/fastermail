import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Prefetching, Batching & In-Flight Deduplication")
struct PrefetchAndBatchingTests {
    private func makeEmail(
        id: String,
        threadId: String,
        mailboxId: String = "mb-inbox",
        receivedAt: Date,
        size: Int = 2_048,
        bodyText: String = "Full body text",
        attachments: [EmailBodyPart]? = nil
    ) -> Email {
        Email(
            id: id,
            blobId: "blob-\(id)",
            threadId: threadId,
            mailboxIds: [mailboxId: true],
            keywords: [:],
            size: Int64(size),
            receivedAt: receivedAt,
            from: [EmailAddress(name: "Alice", email: "alice@example.com")],
            to: [EmailAddress(name: "Bob", email: "bob@example.com")],
            subject: "Subject \(id)",
            sentAt: receivedAt,
            hasAttachment: !(attachments ?? []).isEmpty,
            preview: "Preview \(id)",
            bodyValues: [
                "t1": EmailBodyValue(value: bodyText),
                "h1": EmailBodyValue(value: "<p>\(bodyText)</p>"),
            ],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")],
            htmlBody: [EmailBodyPart(partId: "h1", type: "text/html")],
            attachments: attachments
        )
    }

    @Test("fetchEmailBodies chunks 25 uncached IDs into 2 batched Email/get calls (20 + 5) and skips cached IDs")
    func fetchEmailBodiesChunksAndSkipsCached() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        var allIds: [String] = []
        for idx in 0..<25 {
            let id = String(format: "em-batch-%02d", idx)
            allIds.append(id)
            await backend.putEmail(makeEmail(
                id: id,
                threadId: "th-\(idx)",
                receivedAt: now.addingTimeInterval(TimeInterval(-idx * 60)),
                bodyText: "Body content for \(id)"
            ))
        }

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        // Suppress automatic background inbox prefetch so we count only explicit fetchEmailBodies calls.
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // Simulate real metadata-only bootstrap (MockJMAPBackend returns bodyValues unconditionally).
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, htmlBody = NULL WHERE accountId = 'acc-test'")
        }
        await backend.clearRecordedRequests()

        try await engine.fetchEmailBodies(emailIds: allIds)

        let getCalls = await backend.recordedRequests
            .flatMap(\.methodCalls)
            .filter { $0.name == "Email/get" }
        #expect(getCalls.count == 2)
        let chunkSizes = getCalls.compactMap { $0.arguments["ids"]?.arrayValue?.count }.sorted()
        #expect(chunkSizes == [5, 20])

        let fetchedCount = try await db.reader.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM emails WHERE accountId = 'acc-test' AND bodyFetched = 1"
            ) ?? 0
        }
        #expect(fetchedCount == 25)

        // Calling fetchEmailBodies again for the same IDs must perform ZERO network calls.
        await backend.clearRecordedRequests()
        try await engine.fetchEmailBodies(emailIds: allIds)
        let secondCalls = await backend.recordedRequests
            .flatMap(\.methodCalls)
            .filter { $0.name == "Email/get" }
        #expect(secondCalls.isEmpty)
    }

    @Test("Concurrent fetchEmailBodies and fetchEmailBody share one in-flight Email/get per emailId")
    func fetchEmailBodiesDeduplicatesInFlight() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "em-dedup-1", threadId: "th-d1", receivedAt: now, bodyText: "Dedup body 1"))
        await backend.putEmail(makeEmail(id: "em-dedup-2", threadId: "th-d1", receivedAt: now.addingTimeInterval(-60), bodyText: "Dedup body 2"))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // Simulate real metadata-only bootstrap (MockJMAPBackend returns bodyValues unconditionally).
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, htmlBody = NULL WHERE accountId = 'acc-test'")
        }
        await backend.clearRecordedRequests()

        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/get" {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }

        async let batchCall: Void = engine.fetchEmailBodies(emailIds: ["em-dedup-1", "em-dedup-2"])
        try await Task.sleep(for: .milliseconds(10))
        async let singleCall = engine.fetchEmailBody(emailId: "em-dedup-1")

        try await batchCall
        let fetchedSingle = try await singleCall
        #expect(fetchedSingle.bodyFetched == true)
        #expect(fetchedSingle.textBody == "Dedup body 1")

        let getCalls = await backend.recordedRequests
            .flatMap(\.methodCalls)
            .filter { $0.name == "Email/get" }
        #expect(getCalls.count == 1)
    }

    /// An engine whose emails have metadata only, as after a real bootstrap, with automatic backfill held off by
    /// Low Power Mode.
    private func makeEngineWithoutBodies(
        backend: MockJMAPBackend,
        database: AppGroupDatabase,
        now: Date
    ) async throws -> SyncEngine {
        let client = await backend.makeClient()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: database,
            configuration: SyncEngineConfiguration(now: { now })
        )
        await engine.setPrefetchEnvironmentOverride(Self.lowPower)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        try await database.writer.write { db in
            try db.execute(sql: """
                UPDATE emails SET bodyFetched = 0, bodyFetchedAt = NULL, textBody = NULL, htmlBody = NULL
                WHERE accountId = 'acc-test'
            """)
        }
        // The backfill scheduled by bootstrap does nothing, if it is over before the test changes the environment.
        await engine.waitForScheduledBackfill()
        await backend.clearRecordedRequests()
        return engine
    }

    private static let wifi = PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false)
    private static let cellular = PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: true)
    private static let lowPower = PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false)
    private static let lowData = PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: true, isExpensive: false)

    private func cachedIds(_ database: AppGroupDatabase) async throws -> [String] {
        try await database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM emails WHERE bodyFetched = 1 ORDER BY id")
        }
    }

    private func requestedBatches(_ backend: MockJMAPBackend) async -> [[String]] {
        await backend.recordedRequests
            .flatMap(\.methodCalls)
            .filter { $0.name == "Email/get" }
            .compactMap { $0.arguments["ids"]?.arrayValue?.compactMap(\.stringValue) }
    }

    @Test("Backfill downloads Inbox first then other mail, skips Trash and Spam, and ignores attachment size")
    func backfillOrderAndScope() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "archive-new", threadId: "t1", mailboxId: "mb-archive", receivedAt: now))
        await backend.putEmail(makeEmail(id: "inbox-new", threadId: "t2", receivedAt: now.addingTimeInterval(-10), size: 9_000_000))
        await backend.putEmail(makeEmail(id: "inbox-old", threadId: "t3", receivedAt: now.addingTimeInterval(-60 * 86_400)))
        await backend.putEmail(makeEmail(id: "trash", threadId: "t4", mailboxId: "mb-trash", receivedAt: now))
        await backend.putEmail(makeEmail(id: "spam", threadId: "t5", mailboxId: "mb-junk", receivedAt: now))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        await engine.backfillBodies()
        await engine.setPrefetchEnvironmentOverride(Self.lowData)
        await engine.backfillBodies()
        #expect(await requestedBatches(backend).isEmpty)

        await engine.setPrefetchEnvironmentOverride(Self.wifi)
        await engine.backfillBodies()
        #expect(await requestedBatches(backend) == [["inbox-new", "inbox-old", "archive-new"]])
        #expect(try await cachedIds(db) == ["archive-new", "inbox-new", "inbox-old"])
    }

    @Test("Backfill works through more than one batch")
    func backfillAllBatches() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for idx in 0..<45 {
            await backend.putEmail(makeEmail(id: "em-\(idx)", threadId: "t-\(idx)", receivedAt: now.addingTimeInterval(TimeInterval(-idx))))
        }
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        await engine.setPrefetchEnvironmentOverride(Self.wifi)
        await engine.backfillBodies()
        #expect(await requestedBatches(backend).map(\.count) == [20, 20, 5])
        #expect(try await cachedIds(db).count == 45)
    }

    @Test("Cellular backfill covers only the last 14 days of Inbox")
    func cellularBackfillScope() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "inbox-recent", threadId: "t1", receivedAt: now.addingTimeInterval(-13 * 86_400)))
        await backend.putEmail(makeEmail(id: "inbox-old", threadId: "t2", receivedAt: now.addingTimeInterval(-15 * 86_400)))
        await backend.putEmail(makeEmail(id: "archive", threadId: "t3", mailboxId: "mb-archive", receivedAt: now))
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        await engine.setPrefetchEnvironmentOverride(Self.cellular)
        await engine.backfillBodies()
        #expect(try await cachedIds(db) == ["inbox-recent"])
    }

    @Test("Visible threads are fetched even in Low Power Mode, and only fully cached ones are reported")
    func visibleThreadsAlwaysFetched() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "a", threadId: "t-a", mailboxId: "mb-work", receivedAt: now, size: 9_000_000))
        await backend.putEmail(makeEmail(id: "b", threadId: "t-b", mailboxId: "mb-work", receivedAt: now))
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/get" { throw URLError(.networkConnectionLost) }
            return nil
        }
        #expect(await engine.prefetchBodiesForThreads(threadIds: ["t-a"]) == [])

        await backend.setCustomMethodHandler(nil)
        #expect(await engine.prefetchBodiesForThreads(threadIds: ["t-a", "t-unknown"]) == ["t-a"])
        #expect(try await cachedIds(db) == ["a"])
    }

    @Test("A visible-row fetch cancels backfill, which later resumes by itself")
    func visibleThreadsPreemptBackfill() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for idx in 0..<20 {
            await backend.putEmail(makeEmail(id: "inbox-\(idx)", threadId: "t-\(idx)", receivedAt: now))
        }
        await backend.putEmail(makeEmail(id: "work", threadId: "t-work", mailboxId: "mb-work", receivedAt: now))
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        // The first request, which is the backfill's, hangs until it is cancelled.
        let hangFirstRequest = Mutex(true)
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/get" else { return nil }
            let shouldHang = hangFirstRequest.withLock { value in
                defer { value = false }
                return value
            }
            if shouldHang { try await Task.sleep(for: .seconds(20)) }
            return nil
        }
        await engine.setPrefetchEnvironmentOverride(Self.wifi)
        let start = ContinuousClock.now
        let backfill = Task { await engine.backfillBodies() }
        while hangFirstRequest.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }

        #expect(await engine.prefetchBodiesForThreads(threadIds: ["t-work"]) == ["t-work"])
        await backfill.value
        #expect(ContinuousClock.now - start < .seconds(10))

        for _ in 0..<100 where try await cachedIds(db).count < 21 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await cachedIds(db).count == 21)
    }

    @Test("A sync while the backfill is downloading leaves it to finish")
    func syncDuringBackfill() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "a", threadId: "t-a", receivedAt: now))
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        // The download waits until the second sync is over.
        let (requested, request) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil {
                request.yield()
                for await _ in released {}
            }
            return nil
        }
        await engine.setPrefetchEnvironmentOverride(Self.wifi)
        _ = try await engine.syncNow()
        for await _ in requested { break }
        _ = try await engine.syncNow()
        release.finish()

        for _ in 0..<100 where try await cachedIds(db).isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await cachedIds(db) == ["a"])
        await engine.shutDown()
    }

    @Test("A sync that joins a background task's backfill gets all of it, whatever becomes of the task", arguments: [false, true])
    func syncJoinsLimitedBackfill(isCancelled: Bool) async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for idx in 0..<25 {
            await backend.putEmail(makeEmail(id: "em-\(idx)", threadId: "t-\(idx)", receivedAt: now))
        }
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)

        let isRequested = Mutex(false)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil {
                isRequested.withLock { $0 = true }
                for await _ in released {}
            }
            return nil
        }
        await engine.setPrefetchEnvironmentOverride(Self.wifi)
        let limit = Duration.seconds(1)
        // The limit is checked before each request, so on a very slow machine one try may make none.
        let limited = Task {
            while !isRequested.withLock({ $0 }), !Task.isCancelled { await engine.backfillBodies(maxDuration: limit) }
        }
        for _ in 0..<3_000 where !isRequested.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(isRequested.withLock { $0 })
        _ = try await engine.syncNow()
        // By now the sync has asked for its backfill, and the task's time is up.
        try await Task.sleep(for: limit + .milliseconds(200))
        if isCancelled {
            limited.cancel()
            try await Task.sleep(for: .milliseconds(100))
        }
        release.finish()
        await limited.value

        for _ in 0..<100 where try await cachedIds(db).count < 25 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await cachedIds(db).count == 25)
        await engine.shutDown()
    }

    /// An engine with 45 emails without bodies, whose downloads wait until `release` is finished.
    private func makeHeldBackfill(
        _ backend: MockJMAPBackend, _ db: AppGroupDatabase
    ) async throws -> (engine: SyncEngine, requests: BodyRequests, release: AsyncStream<Void>.Continuation) {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        await backend.seedDefaultMailboxes()
        for idx in 0..<45 {
            await backend.putEmail(makeEmail(id: "em-\(idx)", threadId: "t-\(idx)", receivedAt: now))
        }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)
        let requests = BodyRequests()
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil {
                requests.count.withLock { $0 += 1 }
                for await _ in released {}
            }
            return nil
        }
        await engine.setPrefetchEnvironmentOverride(Self.wifi)
        return (engine, requests, release)
    }

    private final class BodyRequests: Sendable {
        let count = Mutex(0)

        func waitForFirst() async throws {
            for _ in 0..<3_000 where count.withLock({ $0 }) == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(count.withLock { $0 } == 1)
        }
    }

    @Test("Backfill callers return when cancelled, and the last one ends the download")
    func backfillCallersCancelled() async throws {
        let backend = MockJMAPBackend()
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let (engine, requests, release) = try await makeHeldBackfill(backend, db)

        let first = Task { await engine.backfillBodies() }
        try await requests.waitForFirst()
        let second = Task { await engine.backfillBodies(maxDuration: .seconds(60)) }
        for _ in 0..<500 where await engine.callerCounts.backfill < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Neither can wait for the download, which is held.
        first.cancel()
        await first.value
        second.cancel()
        await second.value
        release.finish()

        try await Task.sleep(for: .milliseconds(300))
        #expect(requests.count.withLock { $0 } == 1)
        #expect(try await cachedIds(db).isEmpty)
        await engine.shutDown()
    }

    @Test("A backfill whose callers all had a limit ends with the last limit")
    func backfillLimits() async throws {
        let backend = MockJMAPBackend()
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let (engine, requests, release) = try await makeHeldBackfill(backend, db)

        // Again if the limit passed before anything was requested, as it may on a very slow machine.
        let first = Task {
            while requests.count.withLock({ $0 }) == 0, !Task.isCancelled {
                await engine.backfillBodies(maxDuration: .seconds(1))
            }
        }
        try await requests.waitForFirst()
        let second = Task { await engine.backfillBodies(maxDuration: .seconds(1)) }
        for _ in 0..<500 where await engine.callerCounts.backfill < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Past the limit of both, whenever the second got to ask.
        try await Task.sleep(for: .milliseconds(1_100))
        release.finish()
        await first.value
        await second.value

        try await Task.sleep(for: .milliseconds(300))
        // The batch under way is kept.
        #expect(requests.count.withLock { $0 } == 1)
        #expect(try await cachedIds(db).count == 20)
        await engine.shutDown()
    }

    /// Stops in the step on the actor after one that lasts until the scheduled backfill waits for its turn.
    private static func stopAsBackfillStarts(_ engine: isolated SyncEngine) async {
        usleep(500_000)
        await engine.stopBackgroundFetches()
    }

    @Test("A stop doesn't wait for a backfill that was about to start, which doesn't")
    func stopAsBackfillStarts() async throws {
        let backend = MockJMAPBackend()
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let (engine, requests, release) = try await makeHeldBackfill(backend, db)
        _ = try await engine.syncNow()

        let stop = Task { await Self.stopAsBackfillStarts(engine) }
        try await Task.sleep(for: .milliseconds(1_000))
        #expect(requests.count.withLock { $0 } == 0)
        release.finish()
        await stop.value
        await engine.backfillBodies()
        #expect(requests.count.withLock { $0 } == 0)
        await engine.shutDown()
    }

    @Test("Caching a body ahead of time keeps local metadata changes")
    func prefetchKeepsLocalMetadata() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "a", threadId: "t-a", receivedAt: now))
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET keywordsJson = '{\"$seen\":true}'")
        }

        await engine.prefetchBodiesForThreads(threadIds: ["t-a"])
        let email = try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-test", id: "a", in: $0) }
        #expect(email?.htmlBody == "<p>Full body text</p>")
        #expect(email?.isUnread == false)
        #expect(email?.subject == "Subject a")
    }

    @Test("Eviction drops only bodies that are both old mail and long since downloaded")
    func evictsOldBodies() async throws {
        let now = Date()
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)
        let day = 86_400.0
        try await db.writer.write { db in
            for (id, receivedDaysAgo, fetchedDaysAgo, keywords) in [
                ("evicted", 200.0, 40.0, "{}"),
                ("opened-recently", 200.0, 5.0, "{}"),
                ("pinned", 200.0, 40.0, #"{"$flagged":true}"#),
                ("in-window", 50.0, 40.0, "{}"),
            ] {
                let email = EmailRecord(
                    accountId: "acc-test",
                    id: id,
                    threadId: "t-\(id)",
                    receivedAt: now.timeIntervalSince1970 - receivedDaysAgo * day,
                    keywordsJson: keywords,
                    bodyFetched: true,
                    plainTextExtracted: "text",
                    htmlBody: "<p>text</p>"
                )
                try email.upsert(in: db)
                try db.execute(
                    sql: "UPDATE emails SET bodyFetchedAt = ?, needsFtsIndex = 0 WHERE id = ?",
                    arguments: [now.timeIntervalSince1970 - fetchedDaysAgo * day, id]
                )
            }
        }

        await engine.evictOldBodies()
        #expect(try await cachedIds(db) == ["in-window", "opened-recently", "pinned"])
        let evicted = try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-test", id: "evicted", in: $0) }
        #expect(evicted?.htmlBody == nil)
        #expect(evicted?.plainTextExtracted == "text")
    }

    @Test("downloadAttachment deduplicates concurrent blob fetches and prefetchAttachments respects size & network caps")
    func attachmentDedupAndPrefetch() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let smallData = Data(repeating: 0x41, count: 1_024)
        let midData = Data(repeating: 0x42, count: 2 * 1024 * 1024) // 2 MB (> 1 MB cellular cap, <= 5 MB Wi-Fi cap)
        let inlineData = Data(repeating: 0x43, count: 512)
        await backend.putBlob("blob-small", data: smallData)
        await backend.putBlob("blob-mid", data: midData)
        await backend.putBlob("blob-inline", data: inlineData)
        await backend.putBlob("blob-huge", data: Data(repeating: 0x44, count: 64)) // declared size 10 MB

        let email = makeEmail(
            id: "em-att-1",
            threadId: "th-att-1",
            receivedAt: now,
            attachments: [
                EmailBodyPart(partId: "a1", blobId: "blob-small", size: 1_024, name: "small.pdf", type: "application/pdf", disposition: "attachment"),
                EmailBodyPart(partId: "a2", blobId: "blob-mid", size: 2 * 1024 * 1024, name: "mid.pdf", type: "application/pdf", disposition: "attachment"),
                EmailBodyPart(partId: "a3", blobId: "blob-inline", size: 512, name: "logo.png", type: "image/png", disposition: "inline", cid: "logo@example.com"),
                EmailBodyPart(partId: "a4", blobId: "blob-huge", size: 10 * 1024 * 1024, name: "huge.zip", type: "application/zip", disposition: "attachment"),
            ]
        )
        await backend.putEmail(email)

        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-att-prefetch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir)

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, attachmentCache: cache, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        _ = try await engine.fetchEmailBody(emailId: "em-att-1")

        // 1. Concurrent downloadAttachment for same blobId triggers only 1 download.
        async let firstURL = engine.downloadAttachment(blobId: "blob-small", filename: "small.pdf", contentType: "application/pdf")
        async let secondURL = engine.downloadAttachment(blobId: "blob-small", filename: "small.pdf", contentType: "application/pdf")
        let (u1, u2) = try await (firstURL, secondURL)
        #expect(u1 == u2)
        #expect(cache.contains(blobId: "blob-small") == true)

        // 2. Cellular (`isExpensive == true`) caps regular attachments at 1 MB: downloads `blob-inline`, skips `blob-mid` (2 MB) & `blob-huge` (10 MB).
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: true))
        await engine.prefetchAttachments(for: ["em-att-1"])
        #expect(cache.contains(blobId: "blob-inline") == true)
        #expect(cache.contains(blobId: "blob-mid") == false)
        #expect(cache.contains(blobId: "blob-huge") == false)

        // 3. Wi-Fi (`isExpensive == false`) caps regular attachments at 5 MB: now downloads `blob-mid` (2 MB), still skips `blob-huge` (10 MB).
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false))
        await engine.prefetchAttachments(for: ["em-att-1"])
        #expect(cache.contains(blobId: "blob-mid") == true)
        #expect(cache.contains(blobId: "blob-huge") == false)
    }

    @Test("Truncated bodyValues stay bodyFetched = false on prefetch, and foreground fetchEmailBody fetches uncapped")
    func truncatedBodyNotMarkedFetchedAndForegroundUncapped() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let truncatedEmail = Email(
            id: "em-trunc-1",
            blobId: "blob-trunc-1",
            threadId: "th-trunc-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            size: 100_000,
            receivedAt: now,
            from: [EmailAddress(name: "News", email: "news@example.com")],
            to: [EmailAddress(name: "Bob", email: "bob@example.com")],
            subject: "Long Newsletter",
            sentAt: now,
            preview: "Newsletter preview",
            bodyValues: [
                "t1": EmailBodyValue(value: "Full plain text"),
                "h1": EmailBodyValue(value: "<p>Full HTML body</p>"),
            ],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")],
            htmlBody: [EmailBodyPart(partId: "h1", type: "text/html")]
        )
        await backend.putEmail(truncatedEmail)

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, htmlBody = NULL WHERE accountId = 'acc-test'")
        }

        // Simulate server returning `isTruncated: true` whenever `maxBodyValueBytes` is specified (prefetch),
        // and returning full untruncated body when `maxBodyValueBytes` is omitted (foreground uncapped open).
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/get", call.arguments["maxBodyValueBytes"] != nil else {
                return nil
            }
            let partial = Email(
                id: "em-trunc-1",
                blobId: "blob-trunc-1",
                threadId: "th-trunc-1",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                size: 100_000,
                receivedAt: now,
                from: [EmailAddress(name: "News", email: "news@example.com")],
                to: [EmailAddress(name: "Bob", email: "bob@example.com")],
                subject: "Long Newsletter",
                sentAt: now,
                preview: "Newsletter preview",
                bodyValues: [
                    "t1": EmailBodyValue(value: "Cut off...", isTruncated: true),
                    "h1": EmailBodyValue(value: "<p>Cut off...</p>", isTruncated: true),
                ],
                textBody: [EmailBodyPart(partId: "t1", type: "text/plain")],
                htmlBody: [EmailBodyPart(partId: "h1", type: "text/html")]
            )
            return InvocationResponse(
                name: "Email/get",
                arguments: [
                    "accountId": .string("acc-test"),
                    "state": .string("e1"),
                    "list": try JSONValue.from([partial]),
                    "notFound": .array([]),
                ],
                callId: call.callId
            )
        }

        // 1. Capped prefetch gets truncated response -> MUST remain `bodyFetched == false` (never permanently truncated!).
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false))
        await engine.backfillBodies()

        let afterPrefetch = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-trunc-1", in: db)
        }
        #expect(afterPrefetch?.bodyFetched == false)
        #expect(afterPrefetch?.htmlBody == nil)

        // Neither backfill nor a visible-row prefetch downloads the oversized body again.
        await backend.clearRecordedRequests()
        await engine.backfillBodies()
        #expect(await engine.prefetchBodiesForThreads(threadIds: ["th-trunc-1"]) == [])
        #expect(await requestedBatches(backend).isEmpty)

        // 2. Foreground `fetchEmailBody` sends uncapped `Email/get` (no `maxBodyValueBytes`) and persists complete body!
        await backend.clearRecordedRequests()
        let fullRecord = try await engine.fetchEmailBody(emailId: "em-trunc-1")
        #expect(fullRecord.bodyFetched == true)
        #expect(fullRecord.htmlBody == "<p>Full HTML body</p>")

        let fgCalls = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/get" }
        #expect(fgCalls.count == 1)
        #expect(fgCalls.first?.arguments["maxBodyValueBytes"] == nil)
    }

    @Test("fetchEmailBody throws SyncEngineError.emailNotFound when server reports notFound even if local metadata row exists")
    func fetchEmailBodyThrowsOnServerNotFound() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "em-vanished", threadId: "th-vanished", receivedAt: now, bodyText: "Gone"))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, htmlBody = NULL WHERE accountId = 'acc-test'")
        }

        // Simulate server returning `notFound: ["em-vanished"]` while local metadata row still exists in SQLite.
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/get" else { return nil }
            return InvocationResponse(
                name: "Email/get",
                arguments: [
                    "accountId": .string("acc-test"),
                    "state": .string("e2"),
                    "list": .array([]),
                    "notFound": .array([.string("em-vanished")]),
                ],
                callId: call.callId
            )
        }

        await #expect(throws: SyncEngineError.emailNotFound("em-vanished")) {
            _ = try await engine.fetchEmailBody(emailId: "em-vanished")
        }
    }

    @Test("Loading bodies says which are still missing and why, and a later try gets them")
    func loadBodiesReportsMissing() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        // Two requests' worth: the first 20 fail, and the rest succeed.
        let failing = (0..<20).map { String(format: "a-%02d", $0) }
        for id in failing + ["b-fine", "b-gone", "b-cut"] {
            await backend.putEmail(makeEmail(id: id, threadId: "t", receivedAt: now))
        }
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        defer { Task { await backend.teardown() } }
        let engine = try await makeEngineWithoutBodies(backend: backend, database: db, now: now)
        let ids = failing + ["b-fine", "b-gone", "b-cut"]

        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/get" else { return nil }
            let asked = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if asked.contains("a-00") { throw URLError(.networkConnectionLost) }
            let cut = Email(
                id: "b-cut",
                bodyValues: ["t1": EmailBodyValue(value: "Cut off", isTruncated: true)],
                textBody: [EmailBodyPart(partId: "t1", type: "text/plain")]
            )
            let fine = Email(
                id: "b-fine",
                bodyValues: ["t1": EmailBodyValue(value: "Whole")],
                textBody: [EmailBodyPart(partId: "t1", type: "text/plain")]
            )
            return InvocationResponse(
                name: "Email/get",
                arguments: [
                    "accountId": .string("acc-test"), "state": .string("e1"),
                    "list": try JSONValue.from([cut, fine]), "notFound": .array([.string("b-gone")]),
                ],
                callId: call.callId
            )
        }
        var expected = Dictionary(uniqueKeysWithValues: failing.map { ($0, MissingBodyReason.failed) })
        expected["b-gone"] = .notFound
        expected["b-cut"] = .failed
        #expect(await engine.loadBodies(emailIds: ids + ["never-stored"]) == expected)
        let cut = try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-test", id: "b-cut", in: $0) }
        #expect(cut?.textBody == nil)

        await backend.setCustomMethodHandler(nil)
        #expect(await engine.loadBodies(emailIds: ids) == [:])
        #expect(try await cachedIds(db) == ids.sorted())
    }
}
