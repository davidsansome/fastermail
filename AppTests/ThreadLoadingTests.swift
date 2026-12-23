import Foundation
import GRDB
import Storage
import Synchronization
import os
import Testing
import UIKit
@testable import Fastermail

private extension ThreadRenderState.CacheKey {
    init(_ key: Self, accountId: String) {
        self.init(
            build: key.build, expanded: key.expanded, quotedOpen: key.quotedOpen,
            recipientsOpen: key.recipientsOpen, forceLight: key.forceLight, loadingBodies: key.loadingBodies,
            loadRemoteImages: key.loadRemoteImages, directImages: key.directImages, accountId: accountId,
            accountEmail: key.accountEmail, emailStates: key.emailStates
        )
    }
}

@Suite("Thread Loading Tests")
@MainActor
struct ThreadLoadingTests {
    /// The statements run on the main thread.
    private final class Trace: Sendable {
        let mainThreadSQL = Mutex<[String]>([])
    }

    private let trace = Trace()
    private let database: AppGroupDatabase

    init() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { [trace] db in
            db.trace { event in
                if Thread.isMainThread {
                    trace.mainThreadSQL.withLock { $0.append("\(event)") }
                }
            }
        }
        database = try AppGroupDatabase.openInMemory(configuration: configuration)
    }

    private func email(_ id: String, thread: String = "t1", body: String = "<p>Hello</p>") -> EmailRecord {
        EmailRecord(
            accountId: "acc", id: id, threadId: thread, receivedAt: 1_750_000_000, subject: "Hi",
            bodyFetched: true, htmlBody: body
        )
    }

    private func write(_ emails: EmailRecord...) async throws {
        try await database.writer.write { db in
            for email in emails {
                try email.upsert(in: db)
            }
        }
    }

    private func load(_ threadId: String = "t1") async throws -> LoadedThread {
        LoadedThread(try await database.reader.read {
            try ThreadContent.fetch(accountId: "acc", threadId: threadId, in: $0)
        })
    }

    private func current(_ cache: PreparedThreadCache, _ threadId: String = "t1") -> LoadedThread? {
        cache.current(accountId: "acc", threadId: threadId, reader: database.reader)
    }

    /// Long enough for an observation to have delivered anything it was going to.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(300))
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A prepared thread is served until anything about it changes")
    func currency() async throws {
        let cache = PreparedThreadCache(byteLimit: 1 << 20)
        try await write(email("e1"))
        #expect(current(cache) == nil)

        let changes: [(String, @Sendable (Database) throws -> Void)] = [
            ("body", { db in
                var record = try #require(try EmailRecord.fetchOne(db, sql: "SELECT * FROM emails WHERE id = 'e1'"))
                record.htmlBody = "<p>Hello, edited</p>"
                try BodyCacheQueries.storeBody(of: record, in: db)
            }),
            ("flag", { db in
                try db.execute(sql: #"UPDATE emails SET keywordsJson = '{"$seen":true}' WHERE id = 'e1'"#)
            }),
            ("eviction", { db in
                try db.execute(sql: "UPDATE emails SET bodyFetched = 0, htmlBody = NULL WHERE id = 'e1'")
            }),
            ("new mail", { db in
                _ = try EmailRecord(accountId: "acc", id: "e2", threadId: "t1", receivedAt: 1_750_000_001).upsert(in: db)
            }),
            ("removal", { db in
                try db.execute(sql: "DELETE FROM emails")
            }),
        ]
        for (name, change) in changes {
            cache.store(try await load(), accountId: "acc", threadId: "t1")
            #expect(current(cache) != nil, "before \(name)")
            try await database.writer.write(change)
            #expect(current(cache) == nil, "after \(name)")
        }
    }

    @Test("A change to the columns after a small body, or to the unsubscribe headers, is seen")
    func currencyOfAttachmentsAndHeaders() async throws {
        let cache = PreparedThreadCache(byteLimit: 1 << 20)
        try await write(email("e1"))
        for sql in [
            #"UPDATE emails SET attachmentsJson = '[{"blobId":"b","type":"application/pdf","size":1}]'"#,
            #"UPDATE emails SET inlinePartsJson = '[{"blobId":"c","type":"image/png","size":1}]'"#,
            "UPDATE emails SET listUnsubscribePost = 'List-Unsubscribe=One-Click'",
            "UPDATE emails SET hasAttachment = 1",
        ] {
            cache.store(try await load(), accountId: "acc", threadId: "t1")
            #expect(current(cache) != nil, "before \(sql)")
            try await database.writer.write { try $0.execute(sql: sql) }
            #expect(current(cache) == nil, "after \(sql)")
        }
    }

    @Test("Another account's prepared thread is never served")
    func otherAccount() async throws {
        let cache = PreparedThreadCache(byteLimit: 1 << 20)
        try await write(email("e1"))
        cache.store(try await load(), accountId: "acc", threadId: "t1")
        #expect(cache.current(accountId: "other", threadId: "t1", reader: database.reader) == nil)
    }

    @Test("Opening reads no bodies on the main thread, prepared or not, and repeats nothing unchanged")
    func openOffMain() async throws {
        let cache = PreparedThreadCache(byteLimit: 1 << 20)
        let loader = ThreadLoader(cache: cache)
        defer { loader.close() }
        try await write(email("e1"))

        var loads: [LoadedThread] = []
        trace.mainThreadSQL.withLock { $0 = [] }
        let cold = loader.open(accountId: "acc", threadId: "t1", showing: nil, reader: database.reader) {
            loads.append($0)
        }
        #expect(cold == nil)
        try await wait { !loads.isEmpty }
        #expect(loads.first?.content.emails.map(\.id) == ["e1"])
        #expect(loads.first?.digests["e1"] == EmailDigest(email("e1")))

        loads = []
        let prepared = loader.open(accountId: "acc", threadId: "t1", showing: nil, reader: database.reader) {
            loads.append($0)
        }
        #expect(prepared?.content.emails.map(\.id) == ["e1"])
        try await settle()
        #expect(loads.isEmpty)

        // The main thread may only take a body's length.
        let statements = trace.mainThreadSQL.withLock { $0 }
        #expect(statements.contains { $0.contains("octet_length(htmlBody)") })
        for sql in statements where sql.contains("emails") {
            #expect(!sql.contains("SELECT *"))
            #expect(!sql.replacingOccurrences(of: "octet_length(htmlBody)", with: "").contains("htmlBody"))
        }

        try await write(email("e2"))
        try await wait { !loads.isEmpty }
        #expect(loads.last?.content.emails.count == 2)
    }

    @Test("A change that arrives before the first read is delivered")
    func changeBetweenPreparedAndObserved() async throws {
        let loader = ThreadLoader(cache: PreparedThreadCache(byteLimit: 1 << 20))
        defer { loader.close() }
        try await write(email("e1"))
        let shown = try await load().content
        try await write(email("e1", body: "<p>Arrived since</p>"))

        var loads: [LoadedThread] = []
        _ = loader.open(accountId: "acc", threadId: "t1", showing: shown, reader: database.reader) { loads.append($0) }
        try await wait { !loads.isEmpty }
        #expect(loads.first?.content.emails.first?.htmlBody == "<p>Arrived since</p>")
    }

    @Test("Only the last thread opened delivers, and nothing does after closing")
    func quickSwitching() async throws {
        let loader = ThreadLoader(cache: PreparedThreadCache(byteLimit: 1 << 20))
        try await write(email("e1"), email("e2", thread: "t2"))

        var loads: [String] = []
        for threadId in ["t1", "t2"] {
            _ = loader.open(accountId: "acc", threadId: threadId, showing: nil, reader: database.reader) { thread in
                loads.append(thread.content.emails.first?.threadId ?? "")
            }
        }
        try await settle()
        #expect(loads == ["t2"])

        loader.close()
        try await write(email("e3", thread: "t2"))
        try await settle()
        #expect(loads == ["t2"])
    }

    @Test("Signing out drops prepared threads")
    func clearedWithTheOtherCaches() async throws {
        try await write(email("e1"))
        PreparedThreadCache.shared.store(try await load(), accountId: "acc", threadId: "t1")
        ThreadDocumentRenderCache.clearAllCaches()
        #expect(current(PreparedThreadCache.shared) == nil)
    }

    @Test("Nothing of a retired account is taken until it is used again")
    func retiredAccount() async throws {
        let cache = PreparedThreadCache(byteLimit: 1 << 20)
        try await write(email("e1"))
        cache.store(try await load(), accountId: "acc", threadId: "t1")
        cache.retire(accountId: "acc")
        #expect(cache.byteCount == 0)
        cache.store(try await load(), accountId: "acc", threadId: "t1")
        #expect(cache.byteCount == 0)
        cache.admit(accountId: "acc")
        cache.store(try await load(), accountId: "acc", threadId: "t1")
        #expect(current(cache) != nil)
    }

    @Test("A load or render finishing after sign-out puts nothing back")
    func lateStoreAfterSignOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let temporary = directory.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: "late-\(UUID().uuidString)")!
        let keychain = InMemoryKeychain()
        // Its own account, as the shared caches remember which were signed out.
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-late", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        let environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache")),
            settings: AppSettings(defaults: defaults),
            router: AppRouter(),
            temporaryDirectory: temporary
        )
        environment.searchHistory = SearchHistoryStore(defaults: defaults)
        environment.start()
        try await write(email("e1"))
        let thread = try await load()
        await environment.signOut()

        PreparedThreadCache.shared.store(thread, accountId: "acc-late", threadId: "t1")
        #expect(PreparedThreadCache.shared.current(accountId: "acc-late", threadId: "t1", reader: database.reader) == nil)
        let settings = ThreadRenderSettings(environment: environment, isDarkMode: false, isCompactWidth: true)
        let state = try #require(ThreadRenderState.initial(threadId: "t1", content: thread.content, settings: settings))
        let key = ThreadRenderState.CacheKey(state.cacheKey, accountId: "acc-late")
        ThreadDocumentRenderCache.shared.store(
            RenderedThreadDocument(html: "late", actionNonce: "n", contentSecurityPolicy: "", messageMeta: [:]),
            for: AnyHashable(key)
        )
        #expect(ThreadDocumentRenderCache.shared.document(for: AnyHashable(key)) == nil)
    }

    /// Fails the first `count` reads as one cut off by the database closing would.
    private func failingFetch(_ count: Int) -> ThreadLoader.Fetch {
        let remaining = OSAllocatedUnfairLock(initialState: count)
        return { db, accountId, threadId in
            let fails = remaining.withLock { remaining in
                defer { remaining -= 1 }
                return remaining > 0
            }
            if fails {
                throw DatabaseError(resultCode: .SQLITE_INTERRUPT)
            }
            return try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db)
        }
    }

    @Test("A failed read is tried again a limited number of times, then given up on until reopened")
    func observationFailure() async throws {
        try await write(email("e1"))
        let delays: [Duration] = [.milliseconds(10), .milliseconds(10)]
        for (failures, recovers) in [(2, true), (3, false)] {
            let loader = ThreadLoader(
                cache: PreparedThreadCache(byteLimit: 1 << 20), retryDelays: delays, fetch: failingFetch(failures)
            )
            defer { loader.close() }
            var loads = 0
            var gaveUp = false
            func open() {
                _ = loader.open(
                    accountId: "acc", threadId: "t1", showing: nil, reader: database.reader,
                    onFailure: { gaveUp = true }
                ) { _ in loads += 1 }
            }
            open()
            try await wait { loads > 0 || gaveUp }
            #expect(loads == (recovers ? 1 : 0))
            #expect(gaveUp != recovers)
            #expect(loader.isOpen == recovers)
            if !recovers {
                open()
                try await wait { loads > 0 }
                #expect(loads == 1)
            }
        }
    }

    @Test("Holds no more bytes than its limit, oldest out first, and nothing after a memory warning")
    func memoryBound() async throws {
        let body = String(repeating: "x", count: 40_000)
        try await write(
            email("e1", thread: "t1", body: body),
            email("e2", thread: "t2", body: body),
            email("e3", thread: "t3", body: body),
            email("huge", thread: "t4", body: String(repeating: "x", count: 200_000))
        )
        let cache = PreparedThreadCache(byteLimit: 100_000)
        for threadId in ["t1", "t2", "t3", "t4"] {
            cache.store(try await load(threadId), accountId: "acc", threadId: threadId)
            #expect(cache.byteCount <= 100_000)
        }
        #expect(current(cache, "t1") == nil)
        #expect(current(cache, "t2") != nil)
        #expect(current(cache, "t3") != nil)
        #expect(current(cache, "t4") == nil)

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await wait { cache.byteCount == 0 }
        #expect(cache.byteCount == 0)
    }
}
