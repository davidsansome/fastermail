import Foundation
import HTMLRendering
import Storage
import Testing
import UIKit
@testable import Fastermail

@Suite("Thread Document Render Cache Tests")
@MainActor
struct ThreadDocumentRenderCacheTests {
    private func doc(_ tag: String) -> RenderedThreadDocument {
        RenderedThreadDocument(page: "<p>\(tag)</p>", actionNonce: "nonce-\(tag)", contentSecurityPolicy: "", messageMeta: [:])
    }

    @Test("Hit returns the same document including its action nonce")
    func hitPreservesNonce() {
        let cache = ThreadDocumentRenderCache(capacity: 3)
        cache.store(doc("a"), for: AnyHashable("a"))
        #expect(cache.document(for: AnyHashable("a"))?.actionNonce == "nonce-a")
        #expect(cache.document(for: AnyHashable("missing")) == nil)
    }

    @Test("Evicts least recently used entry beyond capacity")
    func lruEviction() {
        let cache = ThreadDocumentRenderCache(capacity: 2)
        cache.store(doc("a"), for: AnyHashable("a"))
        cache.store(doc("b"), for: AnyHashable("b"))
        _ = cache.document(for: AnyHashable("a"))
        cache.store(doc("c"), for: AnyHashable("c"))
        #expect(cache.document(for: AnyHashable("b")) == nil)
        #expect(cache.document(for: AnyHashable("a")) != nil)
        #expect(cache.document(for: AnyHashable("c")) != nil)
    }

    @Test("Evicts beyond its byte limit, counting a replaced document once")
    func byteEviction() {
        let cache = ThreadDocumentRenderCache(capacity: 10, byteLimit: 20)
        cache.store(doc("aaa"), for: AnyHashable("a"))
        cache.store(doc("aaa"), for: AnyHashable("a"))
        cache.store(doc("bbb"), for: AnyHashable("b"))
        #expect(cache.document(for: AnyHashable("a")) != nil)
        cache.store(doc("ccc"), for: AnyHashable("c"))
        #expect(cache.document(for: AnyHashable("b")) == nil)
        #expect(cache.document(for: AnyHashable("a")) != nil)
        #expect(cache.document(for: AnyHashable("c")) != nil)
    }

    @Test("A document over the limit is not kept, and pushes nothing out")
    func oversizedDocument() {
        let cache = ThreadDocumentRenderCache(capacity: 10, byteLimit: 20)
        cache.store(doc("aaa"), for: AnyHashable("a"))
        cache.store(doc(String(repeating: "x", count: 100)), for: AnyHashable("big"))
        #expect(cache.document(for: AnyHashable("big")) == nil)
        #expect(cache.document(for: AnyHashable("a")) != nil)
    }

    @Test("Different keys (content/theme change) never serve stale documents")
    func keyInvalidation() {
        let cache = ThreadDocumentRenderCache(capacity: 4)
        cache.store(doc("light"), for: AnyHashable(["t1", "light", "body-v1"]))
        #expect(cache.document(for: AnyHashable(["t1", "dark", "body-v1"])) == nil)
        #expect(cache.document(for: AnyHashable(["t1", "light", "body-v2"])) == nil)
    }

    @Test("Memory warning clears the cache")
    func memoryWarningClears() async {
        let cache = ThreadDocumentRenderCache(capacity: 2)
        cache.store(doc("a"), for: AnyHashable("a"))
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        for _ in 0..<100 where cache.document(for: AnyHashable("a")) != nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(cache.document(for: AnyHashable("a")) == nil)
    }

    private func bodyKey(
        emailId: String,
        hash: UInt64 = 1,
        priorBodiesHash: UInt64 = 0,
        isDark: Bool = false
    ) -> RenderedMessageBodyCacheKey {
        RenderedMessageBodyCacheKey(
            accountId: "acc-1",
            emailId: emailId,
            contentHash: hash,
            priorBodiesHash: priorBodiesHash,
            isDarkMode: isDark,
            forceLightMode: false,
            loadRemoteImages: true,
            trackerBlockingEnabled: true,
            isCompactWidth: true,
            imageProxy: .off,
            workerBaseURL: "",
            proxyKeyFingerprint: ""
        )
    }

    private func bodyEntry(_ tag: String) -> RenderedMessageBodyEntry {
        RenderedMessageBodyEntry(
            mainShadowHTML: "<div>\(tag)</div>",
            quotedShadowHTML: nil,
            meta: RenderedThreadMessageMeta(
                emailId: tag,
                hasQuotedText: false,
                hasRemoteImages: false,
                blockedTrackerCount: 0,
                blockedDomains: [],
                supportsNativeDarkMode: false,
                anchorTexts: [:]
            )
        )
    }

    @Test("RenderedMessageBodyCache enforces LRU eviction and clearAllCaches clears both caches")
    func messageBodyCacheAndClearAll() {
        let cache = RenderedMessageBodyCache(capacity: 2)
        let k1 = bodyKey(emailId: "e1")
        let k2 = bodyKey(emailId: "e2")
        let k3 = bodyKey(emailId: "e3")
        cache.store(bodyEntry("e1"), for: k1)
        cache.store(bodyEntry("e2"), for: k2)
        _ = cache.entry(for: k1)
        cache.store(bodyEntry("e3"), for: k3)
        #expect(cache.entry(for: k2) == nil)
        #expect(cache.entry(for: k1)?.mainShadowHTML == "<div>e1</div>")
        #expect(cache.entry(for: k3)?.mainShadowHTML == "<div>e3</div>")

        ThreadDocumentRenderCache.shared.store(doc("x"), for: AnyHashable("shared-test"))
        RenderedMessageBodyCache.shared.store(bodyEntry("x"), for: k1)
        ThreadDocumentRenderCache.clearAllCaches()
        #expect(ThreadDocumentRenderCache.shared.document(for: AnyHashable("shared-test")) == nil)
        #expect(RenderedMessageBodyCache.shared.entry(for: k1) == nil)
    }

    @Test("ThreadContentHash detects same-length edits and ThreadLazyHydrationOrder prioritizes nearest-to-expanded")
    func contentHashAndLazyOrder() {
        let h1 = ThreadContentHash.bodyHash(html: "<p>hello</p>", text: "hello")
        let h2 = ThreadContentHash.bodyHash(html: "<p>world</p>", text: "world")
        #expect(h1 != h2)

        let pUnfetched = [PriorThreadMessage(id: "m0", textBody: "preview", htmlBody: nil)]
        let pFetched = [PriorThreadMessage(id: "m0", textBody: "full body text", htmlBody: "<p>full body text</p>")]
        #expect(ThreadContentHash.priorMessagesHash(pUnfetched) != ThreadContentHash.priorMessagesHash(pFetched))

        let ordered = ThreadLazyHydrationOrder.orderedCollapsedIds(
            emailIds: ["m0", "m1", "m2", "m3", "m4"],
            expandedIds: ["m3"]
        )
        // Distance 1: m4 (idx 4) before m2 (idx 2) via bottom-to-top tie-breaker; then m1 (dist 2), m0 (dist 3)
        #expect(ordered == ["m4", "m2", "m1", "m0"])
    }

    @Test("Preloading a visible thread stores the document that opening it looks up, unless a body is missing")
    func preloadedDocumentMatchesOpeningKey() async throws {
        let database = try AppGroupDatabase.openInMemory()
        defer { try? database.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("preload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = InMemoryKeychain()
        let environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory),
            settings: AppSettings(defaults: UserDefaults(suiteName: "preload-\(UUID().uuidString)")!),
            router: AppRouter()
        )
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-preload", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        environment.start()

        try await database.writer.write { db in
            for (id, isCached) in [("cached", true), ("missing", false)] {
                try EmailRecord(
                    accountId: "acc-preload",
                    id: id,
                    threadId: "t-\(id)",
                    receivedAt: 1_750_000_000,
                    subject: "Hello",
                    bodyFetched: isCached,
                    htmlBody: isCached ? "<p>Preloaded body</p>" : nil
                ).upsert(in: db)
            }
        }

        let preloader = VisibleThreadPreloader()
        preloader.update(
            threadIds: ["t-missing", "t-cached"],
            environment: environment,
            isDarkMode: false,
            isCompactWidth: true
        )
        defer { preloader.cancel() }

        let settings = ThreadRenderSettings(environment: environment, isDarkMode: false, isCompactWidth: true)
        let cachedContent = try await database.reader.read {
            try ThreadContent.fetch(accountId: "acc-preload", threadId: "t-cached", in: $0)
        }
        let state = try #require(ThreadRenderState.initial(threadId: "t-cached", content: cachedContent, settings: settings))
        let key = AnyHashable(state.cacheKey)
        for _ in 0..<100 where ThreadDocumentRenderCache.shared.document(for: key) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ThreadDocumentRenderCache.shared.document(for: key)?.page.undated.contains("Preloaded body") == true)
        // So tapping it reads no bodies either.
        #expect(PreparedThreadCache.shared.current(accountId: "acc-preload", threadId: "t-cached", reader: database.reader) != nil)

        let missingContent = try await database.reader.read {
            try ThreadContent.fetch(accountId: "acc-preload", threadId: "t-missing", in: $0)
        }
        #expect(ThreadRenderState.initial(threadId: "t-missing", content: missingContent, settings: settings) == nil)
    }
}
