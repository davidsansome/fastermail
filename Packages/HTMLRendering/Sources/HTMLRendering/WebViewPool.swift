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
/// - Compiled `WKContentRuleList` blocking all non-whitelisted network loads (fail-closed)
/// - Dedicated ``CIDSchemeHandler`` for `fastermail-cid://` inline attachments
/// - `webViewWebContentProcessDidTerminate` recovery hook
@MainActor
public final class PooledWebView: Identifiable {
    public let id: UUID
    public let webView: WKWebView
    public let cidSchemeHandler: CIDSchemeHandler

    /// Whether a compiled `WKContentRuleList` is currently installed on this WebView.
    /// Untrusted HTML is NEVER rendered while `hasContentRuleList == false`.
    public private(set) var hasContentRuleList: Bool

    /// Installed instead of the pool's rule list, until this web view is released.
    fileprivate var ruleListOverride: WKContentRuleList?

    /// Pending HTML queued while waiting for a compiled `WKContentRuleList` to be installed.
    public private(set) var pendingHTML: String?

    /// Non-nil if fail-closed rule-list compilation failed and prevented rendering.
    public private(set) var ruleListError: Error?

    /// Invoked if the WebContent process crashes or is jetsammed by the OS so the caller can reload.
    public var onContentProcessDidTerminate: (@MainActor (PooledWebView) -> Void)?

    /// Invoked when the user taps an external link (`<a href="...">`) inside the email body.
    public var onLinkActivated: (@MainActor (URL) -> Void)?

    /// Invoked when the user taps a Fastermail thread-chrome action link (`fastermail-action://...`).
    public var onActionLinkActivated: (@MainActor (URL) -> Void)?

    /// Invoked if fail-closed rule-list compilation fails and rendering cannot proceed safely.
    public var onContentRuleListError: (@MainActor (Error) -> Void)?

    internal let navigationProxy: WebViewNavigationProxy
    internal weak var pool: WebViewPool?

    internal init(
        id: UUID = UUID(),
        webView: WKWebView,
        cidSchemeHandler: CIDSchemeHandler,
        navigationProxy: WebViewNavigationProxy,
        hasContentRuleList: Bool,
        pool: WebViewPool?
    ) {
        self.id = id
        self.webView = webView
        self.cidSchemeHandler = cidSchemeHandler
        self.navigationProxy = navigationProxy
        self.hasContentRuleList = hasContentRuleList
        self.pool = pool
        self.navigationProxy.owner = self
        self.webView.navigationDelegate = navigationProxy
    }

    /// Loads sanitized HTML into this sandboxed WebView with `baseURL: nil`.
    ///
    /// **Fail-closed guarantee:** If no compiled `WKContentRuleList` is installed yet, the HTML is
    /// NOT rendered into `WKWebView`. Instead, it is queued and the owning ``WebViewPool`` compiles
    /// and installs a default-deny rule list first; only after a non-nil rule list is installed does
    /// `webView.loadHTMLString(_:baseURL: nil)` execute.
    public func loadSanitizedHTML(_ html: String) {
        if hasContentRuleList {
            pendingHTML = nil
            ruleListError = nil
            webView.loadHTMLString(html, baseURL: nil)
            return
        }

        // Fail closed: hold HTML until a compiled WKContentRuleList is installed.
        pendingHTML = html
        ruleListError = nil
        pool?.ensureDefaultDenyRuleListCompiled()
    }

    /// Async variant of ``loadSanitizedHTML(_:)`` that awaits rule-list compilation before loading
    /// and throws if rule-list compilation fails (never rendering without a rule list).
    public func loadSanitizedHTMLWhenReady(_ html: String) async throws {
        if !hasContentRuleList {
            guard let pool else {
                throw ContentRuleListError.compilationReturnedNil
            }
            _ = try await pool.awaitContentRuleList()
        }
        guard hasContentRuleList else {
            throw ContentRuleListError.compilationReturnedNil
        }
        pendingHTML = nil
        ruleListError = nil
        webView.loadHTMLString(html, baseURL: nil)
    }

    /// Resets the WebView back to a clean blank state for safe pooling and reuse across messages.
    public func resetForReuse() {
        webView.stopLoading()
        cidSchemeHandler.setProvider(nil)
        onContentProcessDidTerminate = nil
        onLinkActivated = nil
        onActionLinkActivated = nil
        onContentRuleListError = nil
        pendingHTML = nil
        ruleListError = nil
        webView.loadHTMLString("", baseURL: nil)

        #if canImport(UIKit)
        webView.removeFromSuperview()
        webView.overrideUserInterfaceStyle = .unspecified
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.autoresizingMask = []

        let scrollView = webView.scrollView
        scrollView.backgroundColor = .clear
        scrollView.isScrollEnabled = true
        scrollView.bounces = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.contentInsetAdjustmentBehavior = .automatic
        scrollView.setZoomScale(1.0, animated: false)
        scrollView.setContentOffset(.zero, animated: false)
        scrollView.contentInset = .zero
        scrollView.verticalScrollIndicatorInsets = .zero
        scrollView.horizontalScrollIndicatorInsets = .zero
        #elseif canImport(AppKit)
        webView.removeFromSuperview()
        webView.magnification = 1.0
        #endif
    }

    /// Applies (or replaces) the active `WKContentRuleList` on this WebView's user content controller.
    /// When transitioning from `nil` to a compiled rule list, flushes any queued `pendingHTML`.
    public func applyContentRuleList(_ ruleList: WKContentRuleList?) {
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if let ruleList {
            controller.add(ruleListOverride ?? ruleList)
            hasContentRuleList = true
            ruleListError = nil
            if let queued = pendingHTML {
                pendingHTML = nil
                webView.loadHTMLString(queued, baseURL: nil)
            }
        } else {
            hasContentRuleList = false
            webView.stopLoading()
            webView.loadHTMLString("", baseURL: nil)
        }
    }

    internal func notifyRuleListCompilationFailed(_ error: Error) {
        guard !hasContentRuleList else { return }
        ruleListError = error
        webView.stopLoading()
        onContentRuleListError?(error)
    }
}

/// `@MainActor` pool of pre-warmed, sandboxed `WKWebView` instances (up to 4 pooled, 1 per expanded message).
@MainActor
public final class WebViewPool {
    /// Maximum number of idle pre-warmed WebViews retained in the pool (default: 4).
    public let maxPoolSize: Int

    /// Optional pool-wide recovery callback fired whenever any managed WebView's WebContent process terminates.
    public var onContentProcessDidTerminate: (@MainActor (PooledWebView) -> Void)?

    /// Optional pool-wide callback fired if default-deny `WKContentRuleList` compilation fails.
    public var onContentRuleListError: (@MainActor (Error) -> Void)?

    /// Non-nil when the most recent default-deny rule-list compilation attempt failed.
    public private(set) var lastRuleListError: Error?

    /// Whether the pool currently holds a compiled `WKContentRuleList`.
    public var hasContentRuleList: Bool { contentRuleList != nil }

    private var contentRuleList: WKContentRuleList?
    private var idlePool: [PooledWebView] = []
    private var checkedOut: [UUID: PooledWebView] = [:]
    private var defaultRuleCompileTask: Task<WKContentRuleList, Error>?
    private let fallbackRuleListCompiler: @MainActor () async throws -> WKContentRuleList
    private var directImagesRuleList: WKContentRuleList?

    /// Number of idle pre-warmed WebViews currently waiting in the pool.
    public var availableCount: Int { idlePool.count }

    /// Number of WebViews currently checked out for expanded messages.
    public var checkedOutCount: Int { checkedOut.count }

    public init(
        maxPoolSize: Int = 4,
        contentRuleList: WKContentRuleList? = nil,
        fallbackRuleListCompiler: (@MainActor () async throws -> WKContentRuleList)? = nil
    ) {
        self.maxPoolSize = max(1, maxPoolSize)
        self.contentRuleList = contentRuleList
        self.fallbackRuleListCompiler = fallbackRuleListCompiler ?? {
            let builder = ContentRuleListBuilder(proxyHost: nil, allowProxiedImages: false)
            return try await builder.compile()
        }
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
        if contentRuleList == nil {
            ensureDefaultDenyRuleListCompiled()
        }
    }

    /// Updates the compiled `WKContentRuleList` used for future instances and updates all
    /// currently pooled and checked-out WebViews.
    public func updateContentRuleList(_ ruleList: WKContentRuleList?) {
        self.contentRuleList = ruleList
        if ruleList != nil {
            self.lastRuleListError = nil
            self.defaultRuleCompileTask?.cancel()
            self.defaultRuleCompileTask = nil
        }
        for pooled in idlePool {
            pooled.applyContentRuleList(ruleList)
        }
        for pooled in checkedOut.values {
            pooled.applyContentRuleList(ruleList)
        }
    }

    /// Compiles the rule list that ``setLoadsImagesDirectly(_:for:)`` installs.
    public func prepareDirectImages() async throws {
        guard directImagesRuleList == nil else { return }
        directImagesRuleList = try await ContentRuleListBuilder(
            proxyHost: nil,
            allowProxiedImages: false,
            allowDirectHTTPSImages: true
        ).compile()
    }

    /// Lets `pooled` alone load images straight from their senders, for a message the user chose to
    /// load that way. Does nothing unless ``prepareDirectImages()`` has finished, leaving them blocked.
    public func setLoadsImagesDirectly(_ direct: Bool, for pooled: PooledWebView) {
        let override = direct ? directImagesRuleList : nil
        guard pooled.ruleListOverride !== override else { return }
        pooled.ruleListOverride = override
        if let contentRuleList {
            pooled.applyContentRuleList(contentRuleList)
        }
    }

    /// Ensures a compiled `WKContentRuleList` is available on the pool, compiling a strict
    /// default-deny rule list if none has been installed yet. Retries automatically after prior failure.
    @discardableResult
    public func awaitContentRuleList() async throws -> WKContentRuleList {
        if let existing = contentRuleList {
            return existing
        }

        let task: Task<WKContentRuleList, Error>
        if let inFlight = defaultRuleCompileTask {
            task = inFlight
        } else {
            let compiler = fallbackRuleListCompiler
            let created = Task { @MainActor in
                try await compiler()
            }
            defaultRuleCompileTask = created
            task = created
        }

        do {
            let compiled = try await task.value
            // If an explicit updateContentRuleList arrived while we were compiling, prefer that one.
            if let installed = self.contentRuleList {
                return installed
            }
            self.defaultRuleCompileTask = nil
            self.updateContentRuleList(compiled)
            return compiled
        } catch {
            // If an explicit updateContentRuleList succeeded while fallback failed, succeed cleanly.
            if let installed = self.contentRuleList {
                return installed
            }
            self.defaultRuleCompileTask = nil
            self.lastRuleListError = error
            self.onContentRuleListError?(error)
            for pooled in checkedOut.values where !pooled.hasContentRuleList {
                pooled.notifyRuleListCompilationFailed(error)
            }
            throw error
        }
    }

    /// Kicks off fail-closed default-deny rule-list compilation in the background if no rule list
    /// is installed yet.
    internal func ensureDefaultDenyRuleListCompiled() {
        guard contentRuleList == nil, defaultRuleCompileTask == nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.awaitContentRuleList()
        }
    }

    /// Checks out a pre-warmed sandboxed `WKWebView` for rendering a message.
    ///
    /// If the idle pool is empty, creates a new sandboxed instance on demand.
    /// Note: ``PooledWebView/loadSanitizedHTML(_:)`` enforces fail-closed gating so untrusted HTML
    /// never renders until a compiled `WKContentRuleList` is installed.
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

        if let ruleList = contentRuleList, !instance.hasContentRuleList {
            instance.applyContentRuleList(ruleList)
        } else if contentRuleList == nil {
            ensureDefaultDenyRuleListCompiled()
        }

        instance.cidSchemeHandler.setProvider(cidProvider)
        instance.onContentProcessDidTerminate = onProcessTerminated
        checkedOut[instance.id] = instance
        return instance
    }

    /// Async checkout that awaits rule-list compilation before returning a ready `PooledWebView`.
    /// Throws if rule-list compilation fails (fail-closed).
    public func acquireReady(
        cidProvider: (any CIDBlobProvider)? = nil,
        onProcessTerminated: (@MainActor (PooledWebView) -> Void)? = nil
    ) async throws -> PooledWebView {
        _ = try await awaitContentRuleList()
        return acquire(cidProvider: cidProvider, onProcessTerminated: onProcessTerminated)
    }

    /// Cleans and returns a checked-out `PooledWebView` to the idle pool (or discards it if the pool is full).
    /// Calling `release` more than once for the same checkout is safely ignored.
    public func release(_ pooled: PooledWebView) {
        guard checkedOut.removeValue(forKey: pooled.id) != nil else {
            return
        }
        pooled.resetForReuse()
        setLoadsImagesDirectly(false, for: pooled)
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

        let hasRuleList: Bool
        if let contentRuleList {
            configuration.userContentController.add(contentRuleList)
            hasRuleList = true
        } else {
            hasRuleList = false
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
            navigationProxy: proxy,
            hasContentRuleList: hasRuleList,
            pool: self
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
               let scheme = url.scheme?.lowercased() {
                if scheme == "fastermail-action" {
                    owner?.onActionLinkActivated?(url)
                } else if scheme == "https" || scheme == "http" || scheme == "mailto" || scheme == "tel" {
                    owner?.onLinkActivated?(url)
                }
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
