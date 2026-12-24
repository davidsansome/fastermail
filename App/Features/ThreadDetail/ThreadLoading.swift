import Foundation
import GRDB
import Storage
import UIKit

/// What rendering needs to know about an email that costs a pass over its body to find out, worked out
/// once per load, off the main thread.
struct EmailDigest: Equatable, Sendable {
    let bodyHash: UInt64
    let attachmentsHash: UInt64
    let visibleBlobIds: [String]

    init(_ email: EmailRecord) {
        bodyHash = ThreadContentHash.bodyHash(html: email.htmlBody, text: email.textBody)
        attachmentsHash = ThreadContentHash.fnv1a64(email.attachmentsJson)
        visibleBlobIds = email.visibleAttachments.map(\.blobId)
    }
}

/// A thread's stored content with a digest of each email.
struct LoadedThread: Sendable {
    let content: ThreadContent
    let stamp: ThreadStamp
    let digests: [String: EmailDigest]
    let byteCount: Int

    /// Hashes every body, so call it off the main thread. `stamp` is from the same read as `content`.
    init(_ content: ThreadContent, stamp: ThreadStamp) {
        self.content = content
        self.stamp = stamp
        digests = Dictionary(content.emails.map { ($0.id, EmailDigest($0)) }, uniquingKeysWith: { first, _ in first })
        byteCount = content.emails.reduce(0) { total, email in
            let strings = [
                email.htmlBody, email.textBody, email.plainTextExtracted,
                email.attachmentsJson, email.inlinePartsJson,
            ]
            // The kilobyte stands for the record's other columns.
            return strings.reduce(total + 1024) { $0 + ($1?.utf8.count ?? 0) }
        }
    }
}

/// Tells whether a thread loaded earlier is still what the database holds, without reading its bodies:
/// each email's columns ahead of them, the trigger-kept count of changes to the rest, and the mailboxes.
/// Search indexing's bookkeeping and the mailboxes' counts are left out, as nothing in a thread shows them.
struct ThreadStamp: Equatable, Sendable {
    /// Without bodies or anything stored after them.
    let emails: [EmailRecord]
    let bodyVersions: [Int]
    /// Without counts.
    let mailboxes: [MailboxRecord]

    /// A column of `emails` or `mailboxes` belongs here unless it is behind the version or never shown;
    /// a test goes through the schema.
    private static let emailsSQL = emailsSQL(where: "e.threadId = ?")

    private static func emailsSQL(where threads: String) -> String {
        """
        SELECT e.rowid, e.accountId, e.id, e.threadId, e.blobId, e.messageIdHeader, e.receivedAt, e.sentAt,
               e.subject, e.fromJson, e.toJson, e.ccJson, e.bccJson, e.replyToJson, e.preview, e.size,
               e.hasAttachment, e.keywordsJson, e.mailboxIdsJson, e.listUnsubscribeJson,
               e.listUnsubscribePost, e.dkimPass, e.bodyFetched, 0 AS needsFtsIndex, NULL AS ftsIndexedAt,
               NULL AS plainTextExtracted, NULL AS textBody, NULL AS htmlBody, '[]' AS attachmentsJson,
               '[]' AS inlinePartsJson, NULL AS inReplyToJson, NULL AS referencesJson,
               ifnull(v.version, 0) AS bodyVersion
        FROM emails AS e LEFT JOIN email_body_versions AS v
            ON v.accountId = e.accountId AND v.emailRowid = e.rowid
        WHERE e.accountId = ? AND \(threads) ORDER BY e.receivedAt ASC, e.rowid ASC
        """
    }

    private static let mailboxesSQL = """
        SELECT accountId, id, name, parentId, role, sortOrder, 0 AS totalEmails, 0 AS unreadEmails,
               0 AS totalThreads, 0 AS unreadThreads, localColor, isSubscribed, sidebarVisibility
        FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name ASC, id ASC
        """

    /// What to watch: only writes to the columns read can change a stamp, so indexing mail doesn't
    /// so much as cause one to be read.
    static func regions(accountId: String, threadId: String) -> [any DatabaseRegionConvertible] {
        [
            SQLRequest<Row>(sql: emailsSQL, arguments: [accountId, threadId]),
            SQLRequest<Row>(sql: mailboxesSQL, arguments: [accountId]),
        ]
    }

    init(accountId: String, threadId: String, in db: Database) throws {
        try self.init(
            rows: Row.fetchAll(db, sql: Self.emailsSQL, arguments: [accountId, threadId]),
            mailboxes: MailboxRecord.fetchAll(db, sql: Self.mailboxesSQL, arguments: [accountId])
        )
    }

    private init(rows: [Row], mailboxes: [MailboxRecord]) throws {
        emails = try rows.map { try EmailRecord(row: $0) }
        bodyVersions = rows.map { $0["bodyVersion"] }
        self.mailboxes = mailboxes
    }

    /// The stamps of many threads from one read, without those that hold no email.
    static func fetchAll(accountId: String, threadIds: [String], in db: Database) throws -> [String: ThreadStamp] {
        let ids = String(decoding: try JSONEncoder().encode(threadIds), as: UTF8.self)
        let rows = try Row.fetchAll(
            db,
            sql: emailsSQL(where: "e.threadId IN (SELECT value FROM json_each(?))"),
            arguments: [accountId, ids]
        )
        let mailboxes = try MailboxRecord.fetchAll(db, sql: mailboxesSQL, arguments: [accountId])
        return try Dictionary(grouping: rows) { $0["threadId"] as String }
            .mapValues { try ThreadStamp(rows: $0, mailboxes: mailboxes) }
    }
}

/// Threads loaded ahead of a tap, or opened lately, so opening one needs no read of its bodies on the
/// main thread. Least recently used goes first; bounded by the bytes it holds.
@MainActor
final class PreparedThreadCache {
    static let shared = PreparedThreadCache(byteLimit: 32 * 1024 * 1024)

    private struct Key: Hashable {
        let accountId: String
        let threadId: String
    }

    private let byteLimit: Int
    private(set) var byteCount = 0
    /// How many times everything was dropped, as on a memory warning.
    private(set) var clearings = 0
    private var retiredAccountIds: Set<String> = []
    private var order: [Key] = []
    private var storage: [Key: LoadedThread] = [:]
    private let notificationCenter: NotificationCenter
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    init(byteLimit: Int, notificationCenter: NotificationCenter = .default) {
        self.byteLimit = byteLimit
        self.notificationCenter = notificationCenter
        memoryWarningObserver = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
    }

    deinit {
        if let memoryWarningObserver {
            notificationCenter.removeObserver(memoryWarningObserver)
        }
    }

    func store(_ thread: LoadedThread, accountId: String, threadId: String) {
        let key = Key(accountId: accountId, threadId: threadId)
        remove(key)
        guard !retiredAccountIds.contains(accountId),
              !thread.content.emails.isEmpty, thread.byteCount <= byteLimit else { return }
        storage[key] = thread
        order.append(key)
        byteCount += thread.byteCount
        while byteCount > byteLimit, let oldest = order.first {
            remove(oldest)
        }
    }

    /// The held thread, if the database still matches it. Reads no bodies, so it is safe on the main thread.
    func current(accountId: String, threadId: String, reader: any DatabaseReader) -> LoadedThread? {
        let key = Key(accountId: accountId, threadId: threadId)
        guard storage[key] != nil else { return nil }
        let stored = try? reader.read { db in
            try ThreadStamp(accountId: accountId, threadId: threadId, in: db)
        }
        return held(accountId: accountId, threadId: threadId, stamp: stored)
    }

    /// The held thread, if `stamp`, just read from the database, is still its own.
    func held(accountId: String, threadId: String, stamp: ThreadStamp?) -> LoadedThread? {
        let key = Key(accountId: accountId, threadId: threadId)
        guard let thread = storage[key] else { return nil }
        guard stamp == thread.stamp else {
            remove(key)
            return nil
        }
        order.removeAll { $0 == key }
        order.append(key)
        return thread
    }

    /// Nothing of this account's is taken until it is admitted again.
    func retire(accountId: String) {
        retiredAccountIds.insert(accountId)
        for key in order where key.accountId == accountId {
            remove(key)
        }
    }

    func admit(accountId: String) {
        retiredAccountIds.remove(accountId)
    }

    func removeAll() {
        clearings += 1
        order.removeAll()
        storage.removeAll()
        byteCount = 0
    }

    private func remove(_ key: Key) {
        guard let thread = storage.removeValue(forKey: key) else { return }
        byteCount -= thread.byteCount
        order.removeAll { $0 == key }
    }
}

/// Loads the open thread and follows its changes. Only the latest `open` delivers anything.
@MainActor
final class ThreadLoader {
    typealias Fetch = @Sendable (Database, _ accountId: String, _ threadId: String) throws -> ThreadContent

    /// Waits before each new attempt after a failed read, such as one the app closing the database cut off.
    nonisolated static let retryDelays: [Duration] = [.milliseconds(100), .milliseconds(500), .seconds(2)]

    private let cache: PreparedThreadCache
    private let retryDelays: [Duration]
    private let fetch: Fetch
    private var observation: AnyDatabaseCancellable?
    private var load: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    /// The stamp of what the caller has, and how many reads in a row have failed, since `open`.
    private var shown: ThreadStamp?
    private var failures = 0

    /// Whether changes are still being followed, or about to be.
    var isOpen: Bool { observation != nil || retry != nil }

    init(
        cache: PreparedThreadCache = .shared,
        retryDelays: [Duration] = ThreadLoader.retryDelays,
        fetch: @escaping Fetch = { db, accountId, threadId in
            try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db)
        }
    ) {
        self.cache = cache
        self.retryDelays = retryDelays
        self.fetch = fetch
    }

    /// Returns the thread at once if it was prepared and is current. Otherwise, and on each later change,
    /// it is read and hashed off the main thread and passed to `onLoad`. `showing` is the stamp of what
    /// the caller already displays; bodies are not read again while it, or what was returned, stays current. `onFailure`
    /// means reading has been given up on; `open` may be called again.
    func open(
        accountId: String,
        threadId: String,
        showing: ThreadStamp?,
        reader: any DatabaseReader,
        onFailure: @escaping @MainActor () -> Void = {},
        onLoad: @escaping @MainActor (LoadedThread) -> Void
    ) -> LoadedThread? {
        close()
        let prepared = cache.current(accountId: accountId, threadId: threadId, reader: reader)
        shown = prepared?.stamp ?? showing
        failures = 0
        observe(
            accountId: accountId, threadId: threadId, reader: reader, onFailure: onFailure, onLoad: onLoad
        )
        return prepared
    }

    func close() {
        observation?.cancel()
        observation = nil
        load?.cancel()
        load = nil
        retry?.cancel()
        retry = nil
    }

    /// Watches the stamp alone, and reads the thread when that differs from what the caller has.
    private func observe(
        accountId: String,
        threadId: String,
        reader: any DatabaseReader,
        onFailure: @escaping @MainActor () -> Void,
        onLoad: @escaping @MainActor (LoadedThread) -> Void
    ) {
        // A failed read ends the observation too, so that the retry's first stamp starts over.
        let failed: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.close()
            guard self.failures < self.retryDelays.count else {
                onFailure()
                return
            }
            let delay = self.retryDelays[self.failures]
            self.failures += 1
            self.retry = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                self.retry = nil
                self.observe(
                    accountId: accountId, threadId: threadId, reader: reader,
                    onFailure: onFailure, onLoad: onLoad
                )
            }
        }

        // Stamps are compared and delivered in the order of the commits they were read after.
        observation = ValueObservation
            .tracking(regions: ThreadStamp.regions(accountId: accountId, threadId: threadId)) { db in
                try ThreadStamp(accountId: accountId, threadId: threadId, in: db)
            }
            .removeDuplicates()
            .start(
                in: reader,
                scheduling: .async(onQueue: .main),
                // Delivered on the main queue, where `close` also runs, so nothing follows a `close`.
                // An error ends the observation.
                onError: { _ in MainActor.assumeIsolated { failed() } },
                onChange: { [weak self, cache, fetch] stamp in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // A load still under way is for an older stamp.
                        self.load?.cancel()
                        self.load = nil
                        guard stamp != self.shown else {
                            self.failures = 0
                            return
                        }
                        self.load = Task { [weak self] in
                            do {
                                let thread = try await Self.read(
                                    accountId: accountId, threadId: threadId, reader: reader, fetch: fetch
                                )
                                // A superseded load is cancelled here, on the main actor, so none delivers late.
                                guard !Task.isCancelled, let self else { return }
                                self.load = nil
                                // The limit is on failures in a row.
                                self.failures = 0
                                guard thread.stamp != self.shown else { return }
                                self.shown = thread.stamp
                                cache.store(thread, accountId: accountId, threadId: threadId)
                                onLoad(thread)
                            } catch {
                                guard !Task.isCancelled else { return }
                                failed()
                            }
                        }
                    }
                }
            )
    }

    /// The content and its stamp from one read, hashed off the main thread.
    @concurrent
    nonisolated static func read(
        accountId: String,
        threadId: String,
        reader: any DatabaseReader,
        fetch: @escaping Fetch = { try ThreadContent.fetch(accountId: $1, threadId: $2, in: $0) }
    ) async throws -> LoadedThread {
        let (content, stamp) = try await reader.read { db in
            (try fetch(db, accountId, threadId), try ThreadStamp(accountId: accountId, threadId: threadId, in: db))
        }
        return LoadedThread(content, stamp: stamp)
    }
}
