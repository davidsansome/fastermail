import Foundation
import GRDB
import Storage
import UIKit
import os

/// What rendering needs to know about an email that costs a pass over its body to find out, worked out
/// once per load, off the main thread.
struct EmailDigest: Equatable, Sendable {
    let bodyHash: UInt64
    let attachmentsHash: UInt64
    let visibleBlobIds: [String]
    /// Has a body worth showing: not just whitespace.
    let hasText: Bool

    init(_ email: EmailRecord) {
        bodyHash = ThreadContentHash.bodyHash(html: email.htmlBody, text: email.textBody)
        attachmentsHash = ThreadContentHash.fnv1a64(email.attachmentsJson)
        visibleBlobIds = email.visibleAttachments.map(\.blobId)
        hasText = [email.htmlBody, email.textBody].contains { body in
            body?.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
        }
    }
}

/// A thread's stored content with a digest of each email.
struct LoadedThread: Sendable {
    let content: ThreadContent
    let digests: [String: EmailDigest]
    let byteCount: Int

    /// Hashes every body, so call it off the main thread.
    init(_ content: ThreadContent) {
        self.content = content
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

/// Everything about a stored thread that can be read without reading its bodies, to tell whether content
/// loaded earlier is still what the database holds. `octet_length` takes a body's size from the row's
/// header without loading it.
struct ThreadStamp: Equatable, Sendable {
    struct Email: Equatable, Sendable {
        let id: String
        let subject: String
        let receivedAt: Double
        let fromJson: String
        let toJson: String
        let ccJson: String
        let preview: String
        let keywordsJson: String
        let mailboxIdsJson: String
        let listUnsubscribeJson: String?
        let listUnsubscribePost: String?
        let hasAttachment: Bool
        /// Attachments and inline parts, unless the bodies are large: these columns follow the bodies in
        /// the row, so reading them would walk every page of those.
        let attachmentsJson: String?
        let inlinePartsJson: String?
        let dkimPass: Bool?
        let bodyFetched: Bool
        let textBytes: Int?
        let htmlBytes: Int?
    }

    /// Body bytes up to which the columns after them are worth reading.
    static let smallBodyBytes = 64 * 1024

    let emails: [Email]
    let mailboxes: [MailboxRecord]

    init(_ content: ThreadContent) {
        emails = content.emails.map { email in
            let textBytes = email.textBody?.utf8.count
            let htmlBytes = email.htmlBody?.utf8.count
            let isSmall = (textBytes ?? 0) + (htmlBytes ?? 0) <= Self.smallBodyBytes
            return Email(
                id: email.id,
                subject: email.subject,
                receivedAt: email.receivedAt,
                fromJson: email.fromJson,
                toJson: email.toJson,
                ccJson: email.ccJson,
                preview: email.preview,
                keywordsJson: email.keywordsJson,
                mailboxIdsJson: email.mailboxIdsJson,
                listUnsubscribeJson: email.listUnsubscribeJson,
                listUnsubscribePost: email.listUnsubscribePost,
                hasAttachment: email.hasAttachment,
                attachmentsJson: isSmall ? email.attachmentsJson : nil,
                inlinePartsJson: isSmall ? email.inlinePartsJson : nil,
                dkimPass: email.dkimPass,
                bodyFetched: email.bodyFetched,
                textBytes: textBytes,
                htmlBytes: htmlBytes
            )
        }
        mailboxes = content.mailboxes
    }

    init(accountId: String, threadId: String, in db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id, subject, receivedAt, fromJson, toJson, ccJson, preview, keywordsJson,
                       mailboxIdsJson, listUnsubscribeJson, listUnsubscribePost, hasAttachment, dkimPass,
                       bodyFetched, octet_length(textBody) AS textBytes, octet_length(htmlBody) AS htmlBytes,
                       CASE WHEN ifnull(octet_length(textBody), 0) + ifnull(octet_length(htmlBody), 0) <= ?
                            THEN attachmentsJson END AS attachmentsJson,
                       CASE WHEN ifnull(octet_length(textBody), 0) + ifnull(octet_length(htmlBody), 0) <= ?
                            THEN inlinePartsJson END AS inlinePartsJson
                FROM emails WHERE accountId = ? AND threadId = ? ORDER BY receivedAt ASC
                """,
            arguments: [Self.smallBodyBytes, Self.smallBodyBytes, accountId, threadId]
        )
        emails = rows.map { row in
            Email(
                id: row["id"],
                subject: row["subject"],
                receivedAt: row["receivedAt"],
                fromJson: row["fromJson"],
                toJson: row["toJson"],
                ccJson: row["ccJson"],
                preview: row["preview"],
                keywordsJson: row["keywordsJson"],
                mailboxIdsJson: row["mailboxIdsJson"],
                listUnsubscribeJson: row["listUnsubscribeJson"],
                listUnsubscribePost: row["listUnsubscribePost"],
                hasAttachment: row["hasAttachment"],
                attachmentsJson: row["attachmentsJson"],
                inlinePartsJson: row["inlinePartsJson"],
                dkimPass: row["dkimPass"],
                bodyFetched: row["bodyFetched"],
                textBytes: row["textBytes"],
                htmlBytes: row["htmlBytes"]
            )
        }
        mailboxes = try ThreadContent.fetchMailboxes(accountId: accountId, in: db)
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
    private var retiredAccountIds: Set<String> = []
    private var order: [Key] = []
    private var storage: [Key: LoadedThread] = [:]
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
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
        guard let thread = storage[key] else { return nil }
        let stored = try? reader.read { db in
            try ThreadStamp(accountId: accountId, threadId: threadId, in: db)
        }
        guard stored == ThreadStamp(thread.content) else {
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
    private var retry: Task<Void, Never>?
    /// What the caller has, and how many reads in a row have failed, since `open`.
    private var shown: ThreadContent?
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
    /// it is read and hashed off the main thread and passed to `onLoad`. `showing` is what the caller
    /// already displays; `onLoad` is not called just to repeat that, or what was returned. `onFailure`
    /// means reading has been given up on; `open` may be called again.
    func open(
        accountId: String,
        threadId: String,
        showing: ThreadContent?,
        reader: any DatabaseReader,
        onFailure: @escaping @MainActor () -> Void = {},
        onLoad: @escaping @MainActor (LoadedThread) -> Void
    ) -> LoadedThread? {
        close()
        let prepared = cache.current(accountId: accountId, threadId: threadId, reader: reader)
        shown = prepared?.content ?? showing
        failures = 0
        observe(
            accountId: accountId, threadId: threadId, reader: reader, onFailure: onFailure, onLoad: onLoad
        )
        return prepared
    }

    func close() {
        observation?.cancel()
        observation = nil
        retry?.cancel()
        retry = nil
    }

    private func observe(
        accountId: String,
        threadId: String,
        reader: any DatabaseReader,
        onFailure: @escaping @MainActor () -> Void,
        onLoad: @escaping @MainActor (LoadedThread) -> Void
    ) {
        let firstSeen = OSAllocatedUnfairLock(initialState: shown)

        // Any write to any email reads again, and search indexing makes many.
        observation = ValueObservation
            .tracking { [fetch] db in try fetch(db, accountId, threadId) }
            .removeDuplicates()
            .map { content -> LoadedThread? in
                // Only the first read is compared: a later change back to it is still a change.
                let seen = firstSeen.withLock { seen in
                    defer { seen = nil }
                    return seen
                }
                return content == seen ? nil : LoadedThread(content)
            }
            .start(
                in: reader,
                scheduling: .async(onQueue: .main),
                // Delivered on the main queue, where `close` also runs, so nothing follows a `close`.
                // An error ends the observation.
                onError: { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.observation = nil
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
                },
                onChange: { [weak self, cache] thread in
                    MainActor.assumeIsolated {
                        // The limit is on failures in a row.
                        self?.failures = 0
                        guard let thread else { return }
                        self?.shown = thread.content
                        cache.store(thread, accountId: accountId, threadId: threadId)
                        onLoad(thread)
                    }
                }
            )
    }
}
