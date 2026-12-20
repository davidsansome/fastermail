import Foundation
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

    @Test("prefetchInboxBodies respects limit, maxEmailSizeBytes, Inbox scope, and Low Power / Low Data Mode")
    func prefetchInboxBodiesRespectsConstraints() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(makeEmail(id: "em-in-small", threadId: "th-1", mailboxId: "mb-inbox", receivedAt: now, size: 10_000, bodyText: "Small inbox"))
        await backend.putEmail(makeEmail(id: "em-in-huge", threadId: "th-2", mailboxId: "mb-inbox", receivedAt: now.addingTimeInterval(-10), size: 900_000, bodyText: "Huge inbox"))
        await backend.putEmail(makeEmail(id: "em-arch-small", threadId: "th-3", mailboxId: "mb-archive", receivedAt: now.addingTimeInterval(-20), size: 5_000, bodyText: "Archive mail"))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))

        // Start in Low Power Mode -> bootstrap & explicit prefetchInboxBodies must skip body fetching.
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, htmlBody = NULL WHERE accountId = 'acc-test'")
        }
        await engine.prefetchInboxBodies(limit: 40, maxEmailSizeBytes: 512_000)

        let fetchedDuringLowPower = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails WHERE accountId = 'acc-test' AND bodyFetched = 1") ?? 0
        }
        #expect(fetchedDuringLowPower == 0)

        // Low Data Mode (isConstrained == true) also skips prefetch.
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: true, isExpensive: false))
        await engine.prefetchInboxBodies(limit: 40, maxEmailSizeBytes: 512_000)
        let fetchedDuringConstrained = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails WHERE accountId = 'acc-test' AND bodyFetched = 1") ?? 0
        }
        #expect(fetchedDuringConstrained == 0)

        // Normal Wi-Fi -> prefetches ONLY `em-in-small` (skips oversized `em-in-huge` and non-Inbox `em-arch-small`).
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: false))
        await engine.prefetchInboxBodies(limit: 40, maxEmailSizeBytes: 512_000)

        let fetchedIds = try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM emails WHERE accountId = 'acc-test' AND bodyFetched = 1 ORDER BY id")
        }
        #expect(fetchedIds == ["em-in-small"])

        // Viewport prefetch for `th-3` (Archive thread) fetches `em-arch-small` on demand.
        await engine.prefetchBodiesForThreads(threadIds: ["th-3"], maxEmailSizeBytes: 512_000)
        let afterThreadPrefetch = try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM emails WHERE accountId = 'acc-test' AND bodyFetched = 1 ORDER BY id")
        }
        #expect(afterThreadPrefetch == ["em-arch-small", "em-in-small"])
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
        await engine.prefetchInboxBodies(limit: 40, maxEmailSizeBytes: 512_000)

        let afterPrefetch = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-trunc-1", in: db)
        }
        #expect(afterPrefetch?.bodyFetched == false)
        #expect(afterPrefetch?.htmlBody == nil)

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

    @Test("Cellular network caps prefetchInboxBodies to 10 emails / 128 KB and prefetchBodiesForThreads to 128 KB")
    func cellularPrefetchCaps() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        for idx in 0..<12 {
            await backend.putEmail(makeEmail(
                id: String(format: "em-cell-%02d", idx),
                threadId: "th-cell-\(idx)",
                mailboxId: "mb-inbox",
                receivedAt: now.addingTimeInterval(TimeInterval(-idx * 60)),
                size: 10_000,
                bodyText: "Small cellular \(idx)"
            ))
        }
        await backend.putEmail(makeEmail(
            id: "em-cell-big",
            threadId: "th-cell-big",
            mailboxId: "mb-archive",
            receivedAt: now,
            size: 200_000, // > 128 KB cellular cap
            bodyText: "Too big for cellular"
        ))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: true))
        _ = try await engine.bootstrap()
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 0, textBody = NULL, htmlBody = NULL WHERE accountId = 'acc-test'")
        }

        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: false, isConstrained: false, isExpensive: true))
        await engine.prefetchInboxBodies(limit: 40, maxEmailSizeBytes: 512_000)
        await engine.prefetchBodiesForThreads(threadIds: ["th-cell-big"], maxEmailSizeBytes: 512_000)

        let fetchedIds = try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM emails WHERE accountId = 'acc-test' AND bodyFetched = 1 ORDER BY id")
        }
        #expect(fetchedIds.count == 10)
        #expect(!fetchedIds.contains("em-cell-big"))
    }
}
