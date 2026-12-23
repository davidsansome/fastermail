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
        let (content, stamp) = try await database.reader.read {
            (
                try ThreadContent.fetch(accountId: "acc", threadId: threadId, in: $0),
                try ThreadStamp(accountId: "acc", threadId: threadId, in: $0)
            )
        }
        return LoadedThread(content, stamp: stamp)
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

        // The main thread only checks the stamp, which reads no body.
        let statements = trace.mainThreadSQL.withLock { $0 }
        #expect(statements.contains { $0.contains("email_body_versions") })
        for sql in statements where sql.contains("emails") {
            #expect(!sql.contains("SELECT *"))
            #expect(!sql.replacingOccurrences(of: "NULL AS htmlBody", with: "").contains("htmlBody"))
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
        let shown = try await load().stamp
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

    @Test("Every column that can show is in the stamp or counted by the version")
    func stampCoversTheSchema() async throws {
        try await write(email("e1"))
        try await database.writer.write {
            try $0.execute(sql: "INSERT INTO mailboxes (accountId, id, name) VALUES ('acc', 'm', 'Label')")
        }
        func stamp() async throws -> ThreadStamp {
            try await database.reader.read { try ThreadStamp(accountId: "acc", threadId: "t1", in: $0) }
        }
        // Not shown: indexing's and the body cache's bookkeeping, and the mailboxes' counts.
        let ignored: Set<String> = [
            "needsFtsIndex", "ftsIndexedAt", "bodyFetchedAt", "bodyTruncatedAtBytes",
            "totalEmails", "unreadEmails", "totalThreads", "unreadThreads",
        ]
        // Which rows are stamped, tried elsewhere.
        let keys: Set<String> = ["rowid", "accountId", "threadId"]
        for table in ["emails", "mailboxes"] {
            let columns = try await database.reader.read { try $0.columns(in: table).map(\.name) }
            for column in columns where !keys.contains(column) {
                let value = switch column {
                case "sidebarVisibility": "'alwaysHide'"
                case "receivedAt", "sentAt", "size", "sortOrder": "12345"
                case "hasAttachment", "dkimPass", "isSubscribed": "1 - ifnull(\(column), 0)"
                case "bodyFetched": "0"
                case _ where ignored.contains(column): "7"
                default: "'changed'"
                }
                let before = try await stamp()
                try await database.writer.write { try $0.execute(sql: "UPDATE \(table) SET \(column) = \(value)") }
                let after = try await stamp()
                #expect((before != after) != ignored.contains(column), "\(table).\(column)")
                if column == "id" {
                    try await database.writer.write { try $0.execute(sql: "UPDATE \(table) SET id = '\(table)'") }
                }
            }
        }
    }

    /// Counts the reads of the thread's bodies.
    private func countingFetch(_ count: OSAllocatedUnfairLock<Int>) -> ThreadLoader.Fetch {
        { db, accountId, threadId in
            count.withLock { $0 += 1 }
            return try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db)
        }
    }

    @Test("Other mail changing, being indexed or counted reads no bodies, and nor does reopening")
    func unrelatedWritesReadNothing() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let loader = ThreadLoader(cache: PreparedThreadCache(byteLimit: 1 << 20), fetch: countingFetch(reads))
        defer { loader.close() }
        try await write(email("e1"), email("other", thread: "t2"))
        try await database.writer.write {
            try $0.execute(sql: "INSERT INTO mailboxes (accountId, id, name) VALUES ('acc', 'm', 'Label')")
        }
        var loads: [LoadedThread] = []
        _ = loader.open(accountId: "acc", threadId: "t1", showing: nil, reader: database.reader) { loads.append($0) }
        try await wait { !loads.isEmpty }
        #expect(reads.withLock { $0 } == 1)

        try await write(email("other", thread: "t2", body: "<p>Changed</p>"), email("new", thread: "t3"))
        try await database.writer.write { db in
            var unindexable: Set<Int64> = []
            let indexed = try FTS5Indexer().indexPending(unindexable: &unindexable, in: db)
            #expect(indexed == 3)
            try db.execute(sql: #"UPDATE emails SET keywordsJson = '{"$seen":true}' WHERE id = 'other'"#)
            try db.execute(sql: "UPDATE mailboxes SET unreadEmails = 3, totalEmails = 9")
        }
        try await settle()
        #expect(reads.withLock { $0 } == 1)
        #expect(loads.count == 1)

        _ = loader.open(
            accountId: "acc", threadId: "t1", showing: loads[0].stamp, reader: database.reader
        ) { loads.append($0) }
        try await settle()
        #expect(reads.withLock { $0 } == 1)
    }

    @Test("Each kind of change to the open thread arrives")
    func changesArrive() async throws {
        let loader = ThreadLoader(cache: PreparedThreadCache(byteLimit: 1 << 20))
        defer { loader.close() }
        try await write(email("e1"))
        try await database.writer.write {
            try $0.execute(sql: "INSERT INTO mailboxes (accountId, id, name) VALUES ('acc', 'm', 'Label')")
        }
        var latest: LoadedThread?
        var count = 0
        _ = loader.open(accountId: "acc", threadId: "t1", showing: nil, reader: database.reader) {
            latest = $0
            count += 1
        }
        try await wait { count == 1 }

        let changes: [(String, String)] = [
            // Same sizes throughout: only the version can tell.
            ("body", "UPDATE emails SET htmlBody = '<p>Jello</p>'"),
            ("attachments", "UPDATE emails SET attachmentsJson = '{}'"),
            ("read", #"UPDATE emails SET keywordsJson = '{"$seen":true}'"#),
            ("pin", #"UPDATE emails SET keywordsJson = '{"$seen":true,"$flagged":true}'"#),
            ("label, archive", #"UPDATE emails SET mailboxIdsJson = '{"m":true}'"#),
            ("mailbox renamed", "UPDATE mailboxes SET name = 'Lobel'"),
            ("mailbox recoloured", "UPDATE mailboxes SET localColor = 'red'"),
        ]
        for (index, change) in changes.enumerated() {
            try await database.writer.write { try $0.execute(sql: change.1) }
            try await wait { count == index + 2 }
            #expect(count == index + 2, "\(change.0) count=\(count)")
        }
        #expect(latest?.content.emails.first?.htmlBody == "<p>Jello</p>")
        #expect(latest?.content.mailboxes.first?.name == "Lobel")

        try await write(email("e2"))
        try await wait { latest?.content.emails.count == 2 }
        #expect(latest?.content.emails.count == 2)
        try await database.writer.write { try $0.execute(sql: "DELETE FROM emails WHERE id = 'e2'") }
        try await wait { latest?.content.emails.count == 1 }
        #expect(latest?.content.emails.count == 1)
    }

    /// Counts what is asked of the Keychain.
    private final class CountingKeychain: KeychainStoring, Sendable {
        let reads = Mutex(0)
        let stored = InMemoryKeychain()

        func data(forKey key: String) throws -> Data? {
            reads.withLock { $0 += 1 }
            return try stored.data(forKey: key)
        }

        func setData(_ data: Data, forKey key: String) throws { try stored.setData(data, forKey: key) }
        func delete(forKey key: String) throws { try stored.delete(forKey: key) }
        func deleteAll() throws { try stored.deleteAll() }
    }

    @Test("Render settings are made again only when what they come from changes")
    func settingsCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = CountingKeychain()
        let environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory),
            settings: AppSettings(defaults: UserDefaults(suiteName: "settings-\(UUID().uuidString)")!),
            router: AppRouter(),
            temporaryDirectory: directory
        )
        environment.settings.imageProxyEnabled = true
        environment.settings.workerBaseURLString = "https://proxy.example.com"
        let cache = ThreadRenderSettingsCache()
        func settings(dark: Bool = false) -> ThreadRenderSettings {
            cache.settings(environment: environment, isDarkMode: dark, isCompactWidth: true)
        }
        #expect(settings().imageProxy.mode == .unavailable)
        var reads = keychain.reads.withLock { $0 }
        #expect(reads > 0)
        _ = settings()
        #expect(keychain.reads.withLock { $0 } == reads)

        // Back in the app: a read that found nothing is made again.
        cache.retryIfProxyUnavailable()
        _ = settings()
        #expect(keychain.reads.withLock { $0 } > reads)

        #expect(settings(dark: true).isDarkMode)
        environment.settings.loadRemoteImagesAutomatically.toggle()
        #expect(settings().loadRemoteImagesAutomatically == environment.settings.loadRemoteImagesAutomatically)

        // The key arriving.
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        try WorkerProxyKey(deviceId: "att_device", deviceKey: key).store(in: keychain)
        environment.settings.deviceProxyKey = key
        #expect(settings().imageProxy.mode == .ready)
        reads = keychain.reads.withLock { $0 }
        cache.retryIfProxyUnavailable()
        _ = settings()
        #expect(keychain.reads.withLock { $0 } == reads)
    }

    private static let unread = "{}"
    private static let read = #"{"$seen":true}"#
    private static let pinned = #"{"$seen":true,"$flagged":true}"#

    /// Opens a thread on a `DatabasePool`, as in the app, where reads run beside each other. `write` commits
    /// each state of its message's keywords in turn, `holdNext` holds up the next read of the thread after
    /// it has taken its snapshot, and `shown` is the keywords of each delivery.
    private func onPool(
        _ body: @MainActor (
            _ write: @MainActor (String...) async throws -> Void, _ holdNext: () -> Void, _ shown: () -> [String]
        ) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = try AppGroupDatabase.openMainApp(
            at: directory.appendingPathComponent("db.sqlite"), observesDarwinChanges: false
        )
        let hold = OSAllocatedUnfairLock(initialState: false)
        let loader = ThreadLoader(cache: PreparedThreadCache(byteLimit: 1 << 20)) { db, accountId, threadId in
            let content = try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db)
            let isHeld = hold.withLock { held in
                defer { held = false }
                return held
            }
            if isHeld {
                Thread.sleep(forTimeInterval: 0.6)
            }
            return content
        }
        defer { loader.close() }
        let first = email("e1")
        try await pool.writer.write { db in _ = try first.upsert(in: db) }
        var shown: [String] = []
        _ = loader.open(accountId: "acc", threadId: "t1", showing: nil, reader: pool.reader) { thread in
            shown.append(thread.content.emails.first?.keywordsJson ?? "")
        }
        try await wait { !shown.isEmpty }
        @MainActor func write(_ states: String...) async throws {
            for state in states {
                try await pool.writer.write {
                    try $0.execute(sql: "UPDATE emails SET keywordsJson = ?", arguments: [state])
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await body(write, { hold.withLock { $0 = true } }, { shown })
    }

    @Test("A change undone while it is being read is not left on screen")
    func revertDuringSlowLoad() async throws {
        try await onPool { write, holdNext, shown in
            holdNext()
            try await write(Self.read, Self.unread)
            try await Task.sleep(for: .seconds(1))
            #expect(shown() == [Self.unread])
            try await write(Self.read)
            try await wait { shown().count > 1 }
            #expect(shown() == [Self.unread, Self.read])
        }
    }

    @Test("A slow read of an older change neither follows a newer one nor hides a later return to it")
    func newerChangeDuringSlowLoad() async throws {
        try await onPool { write, holdNext, shown in
            holdNext()
            try await write(Self.read, Self.pinned)
            try await Task.sleep(for: .seconds(1))
            #expect(shown() == [Self.unread, Self.pinned])
            try await write(Self.read)
            try await wait { shown().count > 2 }
            #expect(shown() == [Self.unread, Self.pinned, Self.read])
        }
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
