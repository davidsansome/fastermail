import Foundation
#if canImport(WebKit)
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// A sandboxed `WKWebView` instance managed by ``WebViewPool``.
///
/// Each instance is configured with:
/// - `WKWebpagePreferences.allowsContentJavaScript = false`
/// - `WKWebsiteDataStore.nonPersistent()`
/// - Compiled `WKContentRuleList` blocking all non-whitelisted network loads
/// - Dedicated ``CIDSchemeHandler`` for `fastermail-cid://` inline attachments
/// - `webViewWebContentProcessDidTerminate` recovery hook
@MainActor
public final class PooledWebView: Identifiable {
    public let id: UUID
    public let webView: WKWebView
    public let cidSchemeHandler: CIDSchemeHandler

    /// Invoked if the WebContent process crashes or is jetsammed by the OS so the caller can reload.
    public var onContentProcessDidTerminate: (@MainActor (PooledWebView) -> Void)?

    /// Invoked when the user taps an external link (`<a href="...">`) inside the email body.
    public var onLinkActivated: (@MainActor (URL) -> Void)?

    internal let navigationProxy: WebViewNavigationProxy

    internal init(
        id: UUID = UUID(),
        webView: WKWebView,
        cidSchemeHandler: CIDSchemeHandler,
        navigationProxy: WebViewNavigationProxy
    ) {
        self.id = id
        self.webView = webView
        self.cidSchemeHandler = cidSchemeHandler
        self.navigationProxy = navigationProxy
        self.navigationProxy.owner = self
        self.webView.navigationDelegate = navigationProxy
    }

    /// Loads sanitized HTML into this sandboxed WebView with `baseURL: nil`.
    public func loadSanitizedHTML(_ html: String) {
        webView.loadHTMLString(html, baseURL: nil)
    }

    /// Resets the WebView back to a clean blank state for safe pooling and reuse across messages.
    public func resetForReuse() {
        webView.stopLoading()
        cidSchemeHandler.setProvider(nil)
        onContentProcessDidTerminate = nil
        onLinkActivated = nil
        webView.loadHTMLString("", baseURL: nil)

        #if canImport(UIKit)
        let scrollView = webView.scrollView
        scrollView.setZoomScale(1.0, animated: false)
        scrollView.setContentOffset(.zero, animated: false)
        scrollView.contentInset = .zero
        scrollView.verticalScrollIndicatorInsets = .zero
        scrollView.horizontalScrollIndicatorInsets = .zero
        #elseif canImport(AppKit)
        webView.magnification = 1.0
        #endif
    }

    /// Applies (or replaces) the active `WKContentRuleList` on this WebView's user content controller.
    public func applyContentRuleList(_ ruleList: WKContentRuleList?) {
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if let ruleList {
            controller.add(ruleList)
        }
    }
}

/// `@MainActor` pool of pre-warmed, sandboxed `WKWebView` instances (up to 4 pooled, 1 per expanded message).
@MainActor
public final class WebViewPool {
    /// Maximum number of idle pre-warmed WebViews retained in the pool (default: 4).
    public let maxPoolSize: Int

    /// Optional pool-wide recovery callback fired whenever any managed WebView's WebContent process terminates.
    public var onContentProcessDidTerminate: (@MainActor (PooledWebView) -> Void)?

    private var contentRuleList: WKContentRuleList?
    private var idlePool: [PooledWebView] = []
    private var checkedOut: [UUID: PooledWebView] = [:]

    /// Number of idle pre-warmed WebViews currently waiting in the pool.
    public var availableCount: Int { idlePool.count }

    /// Number of WebViews currently checked out for expanded messages.
    public var checkedOutCount: Int { checkedOut.count }

    public init(
        maxPoolSize: Int = 4,
        contentRuleList: WKContentRuleList? = nil
    ) {
        self.maxPoolSize = max(1, maxPoolSize)
        self.contentRuleList = contentRuleList
    }

    /// Pre-warms up to `count` sandboxed `WKWebView` instances (capped at `maxPoolSize`)
    /// so opening a thread renders with minimal latency.
    public func prewarm(count: Int = 2) {
        let target = min(max(0, count), maxPoolSize)
        while idlePool.count < target {
            let instance = makeSandboxedWebView()
            instance.webView.loadHTMLString("", baseURL: nil)
            idlePool.append(instance)
        }
    }

    /// Updates the compiled `WKContentRuleList` used for future instances and updates all
    /// currently pooled and checked-out WebViews.
    public func updateContentRuleList(_ ruleList: WKContentRuleList?) {
        self.contentRuleList = ruleList
        for pooled in idlePool {
            pooled.applyContentRuleList(ruleList)
        }
        for pooled in checkedOut.values {
            pooled.applyContentRuleList(ruleList)
        }
    }

    /// Checks out a pre-warmed sandboxed `WKWebView` for rendering a message.
    ///
    /// If the idle pool is empty, creates a new sandboxed instance on demand.
    public func acquire(
        cidProvider: (any CIDBlobProvider)? = nil,
        onProcessTerminated: (@MainActor (PooledWebView) -> Void)? = nil
    ) -> PooledWebView {
        let instance: PooledWebView
        if let recycled = idlePool.popLast() {
            instance = recycled
        } else {
            instance = makeSandboxedWebView()
        }

        instance.cidSchemeHandler.setProvider(cidProvider)
        instance.onContentProcessDidTerminate = onProcessTerminated
        checkedOut[instance.id] = instance
        return instance
    }

    /// Cleans and returns a checked-out `PooledWebView` to the idle pool (or discards it if the pool is full).
    /// Calling `release` more than once for the same checkout is safely ignored.
    public func release(_ pooled: PooledWebView) {
        guard checkedOut.removeValue(forKey: pooled.id) != nil else {
            return
        }
        pooled.resetForReuse()
        if idlePool.count < maxPoolSize && !idlePool.contains(where: { $0.id == pooled.id }) {
            idlePool.append(pooled)
        }
    }

    /// Releases all idle pooled WebViews (e.g. in response to a system memory warning).
    public func drain() {
        for pooled in idlePool {
            pooled.resetForReuse()
        }
        idlePool.removeAll()
    }

    /// Internal hook triggered by `WebViewNavigationProxy.webViewWebContentProcessDidTerminate`.
    internal func handleContentProcessTerminated(for pooled: PooledWebView) {
        pooled.onContentProcessDidTerminate?(pooled)
        onContentProcessDidTerminate?(pooled)
    }

    private func makeSandboxedWebView() -> PooledWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()

        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences = webpagePreferences

        let cidHandler = CIDSchemeHandler()
        configuration.setURLSchemeHandler(cidHandler, forURLScheme: CIDSchemeHandler.scheme)

        if let contentRuleList {
            configuration.userContentController.add(contentRuleList)
        }

        #if canImport(UIKit)
        configuration.allowsInlineMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.dataDetectorTypes = []
        #endif

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false

        #if canImport(UIKit)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        #endif

        let proxy = WebViewNavigationProxy(pool: self)
        return PooledWebView(
            webView: webView,
            cidSchemeHandler: cidHandler,
            navigationProxy: proxy
        )
    }
}

/// Internal `WKNavigationDelegate` enforcing JavaScript-off policy, link interception,
/// and WebContent process termination recovery.
@MainActor
internal final class WebViewNavigationProxy: NSObject, WKNavigationDelegate {
    weak var owner: PooledWebView?
    weak var pool: WebViewPool?

    init(pool: WebViewPool) {
        self.pool = pool
        super.init()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        // Always enforce JavaScript disabled on every navigation.
        preferences.allowsContentJavaScript = false

        if navigationAction.navigationType == .linkActivated {
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" || scheme == "mailto" || scheme == "tel" {
                owner?.onLinkActivated?(url)
            }
            return (.cancel, preferences)
        }

        // Allow `loadHTMLString(_:baseURL: nil)` (`about:blank`) for the main frame only.
        if let targetFrame = navigationAction.targetFrame,
           targetFrame.isMainFrame,
           let url = navigationAction.request.url,
           url.scheme?.lowercased() == "about" {
            return (.allow, preferences)
        }

        return (.cancel, preferences)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let owner else { return }
        pool?.handleContentProcessTerminated(for: owner)
    }
}
#endif
