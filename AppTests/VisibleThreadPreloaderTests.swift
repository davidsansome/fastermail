import Foundation
import GRDB
import Storage
import Synchronization
import Testing
import UIKit
@testable import Fastermail

/// Counts what the preloader reads and renders as the rows of the thread list change.
@Suite("Visible Thread Preloader Tests")
@MainActor
struct VisibleThreadPreloaderTests {
    private final class Work: Sendable {
        struct Counts {
            /// The threads read with their bodies, and those rendered, in order.
            var reads: [String] = []
            var renders: [String] = []
            var stampReads = 0
        }

        let counts = Mutex(Counts())
        /// Held up while set, for a render to be under way.
        let heldThread = Mutex<String?>(nil)

        func observe(_ event: Database.TraceEvent) {
            guard case .statement(let statement) = event else { return }
            let sql = statement.sql
            guard sql.hasPrefix("SELECT") else { return }
            counts.withLock { counts in
                if sql.hasPrefix("SELECT * FROM emails WHERE accountId = ? AND threadId = ?") {
                    let parts = statement.expandedSQL.components(separatedBy: "threadId = '")
                    counts.reads.append(String(parts[1].prefix { $0 != "'" }))
                } else if sql.contains("email_body_versions") {
                    counts.stampReads += 1
                }
            }
        }

        func render(_ input: ThreadDocumentRenderInput) -> RenderedThreadDocument {
            while heldThread.withLock({ $0 }) == input.subject {
                Thread.sleep(forTimeInterval: 0.01)
            }
            counts.withLock { $0.renders.append(input.subject) }
            return ThreadHTMLDocumentBuilder.render(input)
        }
    }

    /// Counts what the main thread asks of the Keychain.
    private final class CountingKeychain: KeychainStoring, Sendable {
        let reads = Mutex(0)
        let stored = InMemoryKeychain()

        func data(forKey key: String) throws -> Data? {
            if Thread.isMainThread {
                reads.withLock { $0 += 1 }
            }
            return try stored.data(forKey: key)
        }

        func setData(_ data: Data, forKey key: String) throws { try stored.setData(data, forKey: key) }
        func delete(forKey key: String) throws { try stored.delete(forKey: key) }
        func deleteAll() throws { try stored.deleteAll() }
    }

    private final class Downloads {
        var asked: [[String]] = []
        /// What stands in for the engine: returns the threads that are complete afterwards.
        var answer: @MainActor ([String]) async -> Set<String> = { Set($0) }
    }

    private nonisolated static let account = "acc-visible"
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("visible-\(UUID().uuidString)")
    private let work = Work()
    private let downloads = Downloads()
    private let database: AppGroupDatabase
    private let environment: AppEnvironment
    private let keychain = CountingKeychain()
    private let memoryWarnings = NotificationCenter()

    init() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { [work] db in
            db.trace { work.observe($0) }
        }
        database = try AppGroupDatabase.openMainApp(
            at: directory.appendingPathComponent("db.sqlite"), observesSuspensionNotifications: false,
            observesDarwinChanges: false, configuration: configuration
        )
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString(Self.account, forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache")),
            settings: AppSettings(defaults: UserDefaults(suiteName: "visible-\(UUID().uuidString)")!),
            router: AppRouter(),
            temporaryDirectory: directory
        )
        environment.start()
    }

    /// The list, its preloader and the caches that fills.
    @MainActor
    private final class List {
        let preloader: VisibleThreadPreloader
        let cache: PreparedThreadCache
        let documents: ThreadDocumentRenderCache
        let environment: AppEnvironment
        var isDarkMode = false
        var isCompactWidth = true
        var rows: [String] = []

        init(preloader: VisibleThreadPreloader, cache: PreparedThreadCache, documents: ThreadDocumentRenderCache,
             environment: AppEnvironment) {
            self.preloader = preloader
            self.cache = cache
            self.documents = documents
            self.environment = environment
        }

        /// As the list reports its rows, whether or not they are others than before.
        func report(_ rows: [String]? = nil) {
            self.rows = rows ?? self.rows
            preloader.update(
                threadIds: self.rows, environment: environment, isDarkMode: isDarkMode, isCompactWidth: isCompactWidth
            )
        }

        /// As the list does when a setting changes or the app becomes active.
        func refresh() {
            preloader.refresh(isDarkMode: isDarkMode, isCompactWidth: isCompactWidth)
        }

        /// The document that opening the thread now would show at once.
        func openingDocument(_ threadId: String) throws -> RenderedThreadDocument? {
            guard let thread = cache.current(
                accountId: account, threadId: threadId, reader: environment.database.reader
            ) else { return nil }
            let settings = ThreadRenderSettings(
                environment: environment, isDarkMode: isDarkMode, isCompactWidth: isCompactWidth
            )
            let state = try #require(ThreadRenderState.initial(
                threadId: threadId, content: thread.content, settings: settings
            ))
            return documents.document(for: AnyHashable(state.cacheKey))
        }
    }

    private func makeList(byteLimit: Int = 32 << 20) -> List {
        let cache = PreparedThreadCache(byteLimit: byteLimit, notificationCenter: memoryWarnings)
        let documents = ThreadDocumentRenderCache(
            capacity: 40, byteLimit: 16 << 20, notificationCenter: memoryWarnings
        )
        let preloader = VisibleThreadPreloader(
            cache: cache, documents: documents,
            download: { [downloads] _, threadIds in
                downloads.asked.append(threadIds)
                return await downloads.answer(threadIds)
            },
            render: { [work] in work.render($0) }
        )
        return List(preloader: preloader, cache: cache, documents: documents, environment: environment)
    }

    private func email(_ thread: String, _ message: Int = 0, body: String? = "<p>Hello</p>") -> EmailRecord {
        EmailRecord(
            accountId: Self.account, id: "\(thread)-\(message)", threadId: thread,
            receivedAt: 1_750_000_000 + Double(message), subject: thread,
            fromJson: #"[{"name":"Alice","email":"alice@example.com"}]"#, mailboxIdsJson: #"{"in":true}"#,
            bodyFetched: body != nil, htmlBody: body
        )
    }

    private func write(_ emails: [EmailRecord]) async throws {
        try await database.writer.write { db in
            for email in emails {
                _ = try email.upsert(in: db)
            }
        }
    }

    private func execute(_ sql: String) async throws {
        try await database.writer.write { try $0.execute(sql: sql) }
    }

    private func flag(_ thread: String, _ on: Bool = true) async throws {
        try await execute("""
            UPDATE emails SET keywordsJson = '\(on ? #"{"$flagged":true}"# : "{}")' WHERE id = '\(thread)-0'
            """)
    }

    /// Stores threads t0..<count, newest first in the list, and a mailbox.
    private func seed(_ count: Int, body: String? = "<p>Hello</p>") async throws -> [String] {
        try await execute("INSERT INTO mailboxes (accountId, id, name, role) VALUES ('\(Self.account)', 'in', 'Inbox', 'inbox')")
        let ids = (0..<count).map { "t\($0)" }
        try await write(ids.map { email($0, body: body) })
        return ids
    }

    /// Waits until nothing has been read or rendered for longer than any wait of the preloader's.
    private func settle() async throws {
        var last = (-1, -1, -1)
        while true {
            let now = work.counts.withLock { ($0.reads.count, $0.renders.count, $0.stampReads) }
            if now == last { return }
            last = now
            try await Task.sleep(for: .milliseconds(450))
        }
    }

    /// What `change` made the preloader do, once it has settled.
    private func counting(_ change: () async throws -> Void) async throws -> Work.Counts {
        work.counts.withLock { $0 = Work.Counts() }
        try await change()
        try await settle()
        return work.counts.withLock { $0 }
    }

    // MARK: - What is read and rendered

    @Test("Only what has changed, or come into view, is read and rendered")
    func onlyChanges() async throws {
        let ids = try await seed(40)
        let list = makeList()
        defer { list.preloader.cancel() }
        var rows = Array(ids[0..<18])

        let first = try await counting { list.report(rows) }
        #expect(first.reads == rows)
        #expect(first.renders == rows)

        let flagged = try await counting {
            try await flag("t3")
            list.report()
        }
        #expect(flagged.reads == ["t3"])
        #expect(flagged.renders == ["t3"])

        let outOfView = try await counting {
            try await flag("t30")
            list.report()
        }
        #expect(outOfView.reads == [])
        #expect(outOfView.renders == [])
        #expect(outOfView.stampReads == 1)

        rows = Array(ids[5..<23])
        let scrolled = try await counting { list.report(rows) }
        #expect(scrolled.reads == Array(ids[18..<23]))
        #expect(scrolled.renders == Array(ids[18..<23]))

        let newMail = try await counting {
            try await write([email("new")])
            rows = ["new"] + rows.dropLast()
            list.report(rows)
        }
        #expect(newMail.reads == ["new"])
        #expect(newMail.renders == ["new"])

        let archived = try await counting {
            try await execute(#"UPDATE emails SET mailboxIdsJson = '{"ar":true}' WHERE threadId = 't7'"#)
            rows = rows.filter { $0 != "t7" } + ["t23"]
            list.report(rows)
        }
        // The row that was pushed out by the new mail is held still.
        #expect(archived.reads == ["t23"])
        #expect(archived.renders == ["t23"])
    }

    @Test("A burst of changes makes for one round, after it")
    func burst() async throws {
        let ids = try await seed(12)
        let list = makeList()
        defer { list.preloader.cancel() }
        _ = try await counting { list.report(ids) }
        let burst = try await counting {
            for batch in 0..<20 {
                try await flag("t\(batch % 3)", batch >= 15)
                list.report()
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(burst.reads == ["t0", "t1", "t2"])
        #expect(burst.renders == ["t0", "t1", "t2"])
        #expect(burst.stampReads == 4, "one for the round, and one with each thread read")

        let undone = try await counting {
            for isOn in [false, true] {
                try await flag("t0", isOn)
                list.report()
            }
        }
        #expect(undone.reads == [])
    }

    @Test("Of rows scrolled through quickly, only those it stops at are prepared")
    func quickScrolling() async throws {
        let ids = try await seed(120)
        let list = makeList()
        defer { list.preloader.cancel() }
        let scrolled = try await counting {
            for top in stride(from: 0, through: 100, by: 4) {
                list.report(Array(ids[top..<(top + 18)]))
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        #expect(scrolled.reads == Array(ids[100..<118]))
        #expect(scrolled.renders == Array(ids[100..<118]))
        for id in ids[100..<118] {
            #expect(try list.openingDocument(id) != nil)
        }
    }

    @Test("A thread in view is ready soon even if the rows never stop changing")
    func neverStill() async throws {
        let ids = try await seed(10)
        let list = makeList()
        defer { list.preloader.cancel() }
        let start = ContinuousClock.now
        var isReady = false
        while !isReady, ContinuousClock.now - start < .seconds(5) {
            list.report(ids)
            try await Task.sleep(for: .milliseconds(50))
            isReady = try ids.allSatisfy { try list.openingDocument($0) != nil }
        }
        #expect(isReady)
        #expect(work.counts.withLock { $0.renders } == ids)
    }

    @Test("Rows changing neither restarts work for a thread still in view, nor leaves it going for others")
    func workUnderWay() async throws {
        let ids = try await seed(8)
        let list = makeList()
        defer { list.preloader.cancel() }
        work.heldThread.withLock { $0 = "t0" }
        let counts = try await counting {
            list.report(Array(ids[0..<5]))
            try await Task.sleep(for: .milliseconds(400))
            // t1 and t2 go out of view while t0 is being rendered.
            let rows = ["t0", "t3", "t4", "t5"]
            for _ in 0..<4 {
                list.report(rows)
                try await Task.sleep(for: .milliseconds(100))
            }
            work.heldThread.withLock { $0 = nil }
        }
        #expect(counts.reads == ["t0", "t3", "t4", "t5"])
        #expect(counts.renders == ["t0", "t3", "t4", "t5"])
    }

    @Test("Nothing is read after leaving the list")
    func cancelled() async throws {
        let ids = try await seed(5)
        let list = makeList()
        let counts = try await counting {
            list.report(ids)
            try await Task.sleep(for: .milliseconds(50))
            list.preloader.cancel()
        }
        #expect(counts.reads == [])
        #expect(counts.stampReads == 0)
        // Coming back does it.
        #expect(try await counting { list.report(ids) }.reads == ids)
        list.preloader.cancel()
    }

    /// Makes every read of a stamp fail, or work again.
    private func breakReads(_ broken: Bool) async throws {
        let names = ["email_body_versions", "hidden_versions"]
        try await execute("ALTER TABLE \(names[broken ? 0 : 1]) RENAME TO \(names[broken ? 1 : 0])")
    }

    @Test("A round that couldn't read the database is tried again by itself")
    func passingFailure() async throws {
        let ids = try await seed(3)
        let list = makeList()
        defer { list.preloader.cancel() }
        try await breakReads(true)
        list.report(ids)
        try await Task.sleep(for: .milliseconds(400))
        #expect(work.counts.withLock { $0.reads } == [])
        try await breakReads(false)
        try await Task.sleep(for: .milliseconds(1000))
        try await settle()
        #expect(work.counts.withLock { $0.renders } == ids)
    }

    @Test("A lasting failure is given up on until the app becomes active or the rows change")
    func lastingFailure() async throws {
        let ids = try await seed(3)
        let list = makeList()
        defer { list.preloader.cancel() }
        try await breakReads(true)
        list.report(ids)
        try await Task.sleep(for: .seconds(4))
        try await breakReads(false)
        // Making them work again looks at the table too.
        work.counts.withLock { $0 = Work.Counts() }
        try await Task.sleep(for: .milliseconds(2500))
        #expect(work.counts.withLock { $0.stampReads } == 0)
        #expect(try await counting { list.refresh() }.renders == ids)
    }

    @Test("A round failing doesn't lose the rows that came into view while it ran")
    func failureDuringUpdate() async throws {
        let ids = try await seed(4)
        let list = makeList()
        defer { list.preloader.cancel() }
        work.heldThread.withLock { $0 = "t0" }
        list.report(["t0", "t1"])
        try await Task.sleep(for: .milliseconds(400))
        try await breakReads(true)
        list.report(ids)
        work.heldThread.withLock { $0 = nil }
        // t1's read fails.
        try await Task.sleep(for: .milliseconds(50))
        try await breakReads(false)
        try await Task.sleep(for: .milliseconds(500))
        try await settle()
        #expect(work.counts.withLock { $0.renders } == ids)
    }

    // MARK: - Nothing out of date

    @Test("Each kind of change to a thread in view is noticed, and opening it shows the new state")
    func changesToThread() async throws {
        let ids = try await seed(3)
        try await write([email("t1", 1)])
        let list = makeList()
        defer { list.preloader.cancel() }
        _ = try await counting { list.report(ids) }

        let changes: [(String, String)] = [
            ("read", #"UPDATE emails SET keywordsJson = '{"$seen":true}' WHERE id = 't1-0'"#),
            ("pin", #"UPDATE emails SET keywordsJson = '{"$seen":true,"$flagged":true}' WHERE id = 't1-0'"#),
            // Same size: only the version can tell.
            ("body", "UPDATE emails SET htmlBody = '<p>Jello</p>' WHERE id = 't1-1'"),
            ("attachments", """
                UPDATE emails SET attachmentsJson = '[{"blobId":"b","name":"a.pdf","type":"application/pdf","size":1}]'
                WHERE id = 't1-1'
                """),
            ("removed message", "DELETE FROM emails WHERE id = 't1-0'"),
            ("labels", #"UPDATE emails SET mailboxIdsJson = '{"in":true,"m":true}' WHERE id = 't1-1'"#),
        ]
        try await execute("INSERT INTO mailboxes (accountId, id, name) VALUES ('\(Self.account)', 'm', 'Label')")
        _ = try await counting { list.report() }
        for (name, sql) in changes {
            let before = try #require(try list.openingDocument("t1"), "before \(name)")
            try await execute(sql)
            // What was prepared isn't served, even before the preloader gets to it.
            #expect(try list.openingDocument("t1") == nil, "\(name)")
            let counts = try await counting { list.report() }
            #expect(counts.reads == ["t1"], "\(name)")
            #expect(counts.renders == ["t1"], "\(name)")
            #expect(try list.openingDocument("t1") != before, "\(name)")
            #expect(try list.openingDocument("t1") != nil, "\(name)")
        }
        #expect(try list.openingDocument("t1")?.page.undated.contains("Jello") == true)
        #expect(try list.openingDocument("t1")?.page.undated.contains("Label") == true)

        let newMessage = try await counting {
            try await write([email("t1", 2, body: "<p>Newest</p>")])
            list.report()
        }
        #expect(newMessage.reads == ["t1"])
        #expect(try list.openingDocument("t1")?.page.undated.contains("Newest") == true)

        // The name of a label concerns every thread's stamp, but the document of only those that have it.
        let renamed = try await counting {
            try await execute("UPDATE mailboxes SET name = 'Renamed' WHERE id = 'm'")
            list.report()
        }
        #expect(renamed.renders == ["t1"])
        #expect(try list.openingDocument("t1")?.page.undated.contains("Renamed") == true)

        // Counts change with every sync, and show in no thread.
        let counted = try await counting {
            try await execute("UPDATE mailboxes SET totalEmails = 9, unreadEmails = 3")
            list.report()
        }
        #expect(counted.reads == [])

        let gone = try await counting {
            try await execute("DELETE FROM emails WHERE threadId = 't1'")
            list.report()
        }
        #expect(gone.reads == [])
        #expect(list.cache.current(accountId: Self.account, threadId: "t1", reader: database.reader) == nil)
    }

    @Test("Stamps read together are those read one by one")
    func stampsTogether() async throws {
        let ids = try await seed(3)
        try await write([email("t1", 2), email("t1", 1)])
        try await execute("UPDATE emails SET htmlBody = 'x' WHERE id = 't1-1'")
        let (together, single) = try await database.reader.read { db in
            (
                try ThreadStamp.fetchAll(accountId: Self.account, threadIds: ids + ["none"], in: db),
                try Dictionary(uniqueKeysWithValues: ids.map {
                    ($0, try ThreadStamp(accountId: Self.account, threadId: $0, in: db))
                })
            )
        }
        #expect(together == single)
        #expect(together["t1"]?.emails.map(\.id) == ["t1-0", "t1-1", "t1-2"])
    }

    @Test("A setting that changes the rendering renders again, from what was read before")
    func settings() async throws {
        let ids = try await seed(3)
        try await execute("""
            UPDATE emails SET attachmentsJson = '[{"blobId":"b","name":"a.pdf","type":"application/pdf","size":1}]'
            WHERE id = 't1-0'
            """)
        let list = makeList()
        defer { list.preloader.cancel() }
        _ = try await counting { list.report(ids) }

        let changes: [(String, [String], () throws -> Void)] = [
            ("appearance", ids, { list.isDarkMode = true }),
            ("width", ids, { list.isCompactWidth = false }),
            ("remote images", ids, { environment.settings.loadRemoteImagesAutomatically.toggle() }),
            ("trackers", ids, { environment.settings.trackerBlockingEnabled.toggle() }),
            ("image proxy", ids, { environment.settings.imageProxyEnabled.toggle() }),
            ("downloaded attachment", ["t1"], {
                _ = try environment.attachmentCache.store(blobId: "b", filename: "a.pdf", data: Data([1]))
            }),
        ]
        for (name, rendered, change) in changes {
            let counts = try await counting {
                try change()
                #expect(try list.openingDocument("t1") == nil, "\(name)")
                list.report()
            }
            #expect(counts.reads == [], "\(name)")
            #expect(counts.renders == rendered, "\(name)")
            #expect(try list.openingDocument("t1") != nil, "\(name)")
        }
    }

    @Test("A setting changing renders the same rows again without waiting for them to change")
    func refreshing() async throws {
        let ids = try await seed(3)
        let list = makeList()
        defer { list.preloader.cancel() }
        list.refresh()
        _ = try await counting { list.report(ids) }
        let dark = try await counting {
            list.isDarkMode = true
            list.refresh()
        }
        #expect(dark.reads == [])
        #expect(dark.renders == ids)
        #expect(try list.openingDocument("t1") != nil)

        // Changed and changed back is nothing to do, and nor is becoming active.
        let undone = try await counting {
            for isCompact in [false, true] {
                list.isCompactWidth = isCompact
                list.refresh()
            }
        }
        #expect(undone.renders == [])
        #expect(undone.stampReads == 1)
    }

    @Test("While the image proxy is unavailable, only becoming active or a key arriving looks for one")
    func unavailableProxy() async throws {
        environment.settings.imageProxyEnabled = true
        environment.settings.workerBaseURLString = "https://proxy.example.com"
        let ids = try await seed(3)
        let list = makeList()
        defer { list.preloader.cancel() }
        _ = try await counting { list.report(ids) }

        keychain.reads.withLock { $0 = 0 }
        for _ in 0..<3 {
            _ = try await counting { list.report() }
        }
        #expect(keychain.reads.withLock { $0 } == 0)
        _ = try await counting { list.refresh() }
        #expect(keychain.reads.withLock { $0 } > 0)

        let key = Data(repeating: 7, count: 32).base64EncodedString()
        try WorkerProxyKey(deviceId: "att_device", deviceKey: key).store(in: keychain)
        environment.settings.deviceProxyKey = key
        #expect(try await counting { list.refresh() }.renders == ids)
    }

    // MARK: - Bodies

    @Test("Bodies are asked for only where some are missing, and a thread is prepared when they arrive")
    func missingBodies() async throws {
        let ids = try await seed(4)
        try await write([email("t1", 1, body: nil), email("t2", 1, body: nil)])
        // t1's arrives. t2's fails.
        downloads.answer = { asked in
            try? await Task.sleep(for: .milliseconds(500))
            try? await execute("UPDATE emails SET bodyFetched = 1, htmlBody = '<p>Arrived</p>' WHERE id = 't1-1'")
            return Set(asked).subtracting(["t2"])
        }
        let list = makeList()
        defer { list.preloader.cancel() }
        let first = try await counting {
            list.report(ids)
            try await Task.sleep(for: .milliseconds(700))
        }
        // At once, before anything is known of them.
        #expect(downloads.asked == [ids])
        #expect(first.reads == ids + ["t1"])
        #expect(first.renders == ["t0", "t3", "t1"])
        #expect(try list.openingDocument("t1")?.page.undated.contains("Arrived") == true)

        // Each change of the rows is one more try, for that one alone.
        downloads.asked = []
        downloads.answer = { Set($0).subtracting(["t2"]) }
        _ = try await counting { list.report() }
        #expect(downloads.asked == [["t2"]])

        // A reply without its body, in a thread that had them all. Out of view and back, none is forgotten.
        downloads.asked = []
        list.report(["t0"])
        try await Task.sleep(for: .milliseconds(300))
        #expect(downloads.asked == [])
        try await write([email("t0", 1, body: nil)])
        _ = try await counting { list.report(["t0", "t3"]) }
        #expect(downloads.asked == [["t0"]])
    }

    @Test("Offline, nothing is asked for and what is stored is still prepared")
    func offline() async throws {
        let ids = try await seed(3)
        environment.networkDidChange(isOffline: true)
        let list = makeList()
        defer { list.preloader.cancel() }
        #expect(try await counting { list.report(ids) }.renders == ids)
        #expect(downloads.asked == [])
    }

    // MARK: - Memory

    @Test("After a memory warning nothing is read until the rows change")
    func memoryWarning() async throws {
        let ids = try await seed(5)
        let list = makeList()
        defer { list.preloader.cancel() }
        _ = try await counting { list.report(ids) }
        let warned = try await counting {
            memoryWarnings.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }
        #expect(list.cache.byteCount == 0)
        #expect(warned.reads == [])
        let next = try await counting { list.report() }
        #expect(next.reads == ids)
        #expect(next.renders == ids)
    }

    @Test("More in view than the cache holds isn't read again and again")
    func moreThanFits() async throws {
        let ids = try await seed(6, body: "<p>\(String(repeating: "x", count: 40_000))</p>")
        let list = makeList(byteLimit: 100_000)
        defer { list.preloader.cancel() }
        #expect(try await counting { list.report(ids) }.reads == ids)
        #expect(list.cache.byteCount <= 100_000)
        let next = try await counting {
            try await flag("t0")
            list.report()
        }
        #expect(next.reads == ["t0"])
        #expect(next.renders == ["t0"])
        #expect(list.cache.byteCount <= 100_000)
    }
}
