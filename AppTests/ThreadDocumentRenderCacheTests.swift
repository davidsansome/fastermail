import Foundation
import HTMLRendering
import Testing
import UIKit
@testable import Fastermail

@Suite("Thread Document Render Cache Tests")
@MainActor
struct ThreadDocumentRenderCacheTests {
    private func doc(_ tag: String) -> RenderedThreadDocument {
        RenderedThreadDocument(html: "<p>\(tag)</p>", actionNonce: "nonce-\(tag)", contentSecurityPolicy: "", messageMeta: [:])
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
}
