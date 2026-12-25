import DesignSystem
import HTMLRendering
import ImageIO
import os
import Storage
import SwiftUI
import SyncEngine
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Command bridge allowing `ThreadDetailView` to run synchronous `.defaultClient` DOM updates
/// (expand/collapse messages, toggle quoted text, toggle recipients, hydrate bodies in-place,
/// scroll to message, and re-sync native `UIMenu` anchor buttons) without reloading `WKWebView`.
@MainActor
final class ThreadWebViewController {
    fileprivate weak var coordinator: ThreadWebView.Coordinator?
    /// Whether the user has dragged the conversation, after which it must not be moved for them.
    var hasUserScrolled = false

    fileprivate struct Update {
        let js: String
        /// How long the page's layout takes to settle, if the native menu buttons have to follow it.
        let menuSyncDelayMs: Int?
    }

    /// The nonce of the document that updates are for.
    private var documentNonce: String?
    /// Updates that the page can't take yet, as it isn't there or hasn't loaded the document.
    private var waitingUpdates: [Update] = []

    /// From now on updates are for this document, which already shows what earlier ones did.
    func showDocument(nonce: String?) {
        documentNonce = nonce
        waitingUpdates = []
    }

    private func send(_ js: String, menuSyncDelayMs: Int?) {
        // Without a document there is nothing to update: the next one is made from the current state.
        guard documentNonce != nil else { return }
        waitingUpdates.append(Update(js: js, menuSyncDelayMs: menuSyncDelayMs))
        deliverUpdates()
    }

    /// Also called by the page once it has loaded a document.
    fileprivate func deliverUpdates() {
        guard !waitingUpdates.isEmpty, let coordinator, let documentNonce,
              coordinator.hasLoadedDocument(nonce: documentNonce) else { return }
        let updates = waitingUpdates
        waitingUpdates = []
        coordinator.evaluate(updates)
    }

    /// Returns once the page is on screen, which is some frames after it reports being loaded.
    func waitForPaint() async {
        await coordinator?.waitForPaint()
    }

    func toggleMessageExpanded(emailId: String, expanded: Bool, isBodyLoading: Bool? = nil) {
        send(
            ThreadHTMLDocumentBuilder.toggleMessageExpandedJS(
                emailId: emailId,
                expanded: expanded,
                isBodyLoading: isBodyLoading
            ),
            menuSyncDelayMs: 320
        )
    }

    func toggleQuoted(emailId: String, expanded: Bool) {
        send(
            ThreadHTMLDocumentBuilder.toggleQuotedJS(emailId: emailId, expanded: expanded),
            menuSyncDelayMs: 320
        )
    }

    func toggleRecipients(emailId: String, expanded: Bool) {
        send(
            ThreadHTMLDocumentBuilder.toggleRecipientsJS(emailId: emailId, expanded: expanded),
            menuSyncDelayMs: 320
        )
    }

    func updateMessageBody(
        emailId: String,
        mainBodyShadowHTML: String,
        quotedBodyShadowHTML: String?,
        hasQuotedText: Bool,
        showQuotedText: Bool,
        isForceLightCard: Bool,
        bannersInnerHTML: String? = nil,
        trackerChipInnerHTML: String? = nil,
        attachmentsInnerHTML: String? = nil,
        isBodyLoading: Bool = false,
        setExpanded: Bool? = nil
    ) {
        let js = ThreadHTMLDocumentBuilder.updateMessageBodyJS(
            emailId: emailId,
            mainBodyShadowHTML: mainBodyShadowHTML,
            quotedBodyShadowHTML: quotedBodyShadowHTML,
            hasQuotedText: hasQuotedText,
            showQuotedText: showQuotedText,
            isForceLightCard: isForceLightCard,
            bannersInnerHTML: bannersInnerHTML,
            trackerChipInnerHTML: trackerChipInnerHTML,
            attachmentsInnerHTML: attachmentsInnerHTML,
            isBodyLoading: isBodyLoading,
            setExpanded: setExpanded
        )
        send(js, menuSyncDelayMs: setExpanded != nil ? 320 : 120)
    }

    func scrollToMessage(emailId: String, animated: Bool = false) {
        send(
            ThreadHTMLDocumentBuilder.scrollToMessageJS(emailId: emailId, animated: animated),
            menuSyncDelayMs: nil
        )
    }

    func showAvatar(emailId: String, pngData: Data) {
        send(ThreadHTMLDocumentBuilder.showAvatarJS(emailId: emailId, pngData: pngData), menuSyncDelayMs: nil)
    }

    func presentFallbackActionSheet(for emailId: String, title: String?, actions: [UIAlertAction]) {
        coordinator?.presentFallbackActionSheet(for: emailId, title: title, actions: actions)
    }
}

/// Single-WebView thread container backed by `AppEnvironment.webViewPool`.
///
/// Key guarantees:
/// - Acquires ONE `PooledWebView` for the entire thread and releases it cleanly on dismantle.
/// - Never overwrites `PooledWebView`'s internal `WebViewNavigationProxy` so
///   `WKWebpagePreferences.allowsContentJavaScript = false` is strictly enforced on every navigation.
/// - Uses `WKWebView.scrollView` as the thread's primary native scroll view (zero nested scroll traps
///   and zero SwiftUI/WebKit height-measurement jumps).
/// - Serves `fastermail-cid://` inline images across all messages in the thread via `CIDSchemeHandler`.
/// - Intercepts `fastermail-action://` chrome links via `PooledWebView.onActionLinkActivated` and
///   mounts transparent native `UIButton`s (`showsMenuAsPrimaryAction = true`) inside `webView.scrollView`
///   directly over each expanded message's `"⋯"` button for 100% native iOS `UIMenu` presentation.
struct ThreadWebView: UIViewRepresentable {
    let threadId: String
    let documentKey: AnyHashable
    let actionNonce: String
    let page: DatedHTML
    let dates: DateDisplay
    let inlineParts: [EmailAttachmentValue]
    let webViewPool: WebViewPool
    /// The document holds a message the user chose to load without the proxy.
    var loadsImagesDirectly = false
    let attachmentCache: AttachmentDiskCache
    let syncEngine: SyncEngine?
    let controller: ThreadWebViewController
    /// A reload is going back to where the thread opens, not staying where it is, until the user scrolls.
    var retargetsOpeningPosition = false
    let onAction: @MainActor (ThreadWebAction) -> Void
    let onExternalLink: @MainActor (URL) -> Void
    let onBuildMessageMenu: @MainActor (String) -> UIMenu?
    var onDocumentLoaded: (@MainActor () -> Void)? = nil
    var onNeedsRebuild: (@MainActor () -> Void)? = nil
    var onRenderFailed: (@MainActor (String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ContainerView {
        let container = ContainerView()
        container.backgroundColor = .clear
        container.isOpaque = false
        context.coordinator.attach(to: container)
        return container
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        context.coordinator.parent = self
        controller.coordinator = context.coordinator
        context.coordinator.syncIfNeeded()
    }

    static func dismantleUIView(_ uiView: ContainerView, coordinator: Coordinator) {
        coordinator.releaseWebView()
    }

    // MARK: - Container View

    final class ContainerView: UIView {
        weak var hostedWebView: WKWebView?
        var onBoundsWidthChanged: (() -> Void)?
        private var lastReportedWidth: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            hostedWebView?.frame = bounds
            let width = bounds.width.rounded()
            if width > 1 && abs(width - lastReportedWidth) > 1 {
                lastReportedWidth = width
                onBoundsWidthChanged?()
            }
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private static let maxTerminationRetries: Int = 2
        private static let maxInlineCIDBytes: Int64 = 25 * 1024 * 1024

        private static let allowedInlineImageMIMETypes: Set<String> = [
            "image/png",
            "image/jpeg",
            "image/jpg",
            "image/gif",
            "image/webp",
            "image/avif",
            "image/bmp",
            "image/x-icon",
            "image/vnd.microsoft.icon",
            "image/heic",
            "image/heif",
            "image/tiff",
        ]

        var parent: ThreadWebView

        private var pooled: PooledWebView?
        private weak var container: ContainerView?
        private var lastLoadedThreadId: String?
        private var lastLoadedKey: AnyHashable?
        private var lastLoadedPage: DatedHTML?
        /// What the page's dates are known to be written with.
        private var pageDates: DateDisplay?
        private var activeObserver: (any NSObjectProtocol)?
        private var lastLoadedNonce: String?
        private var lastInlineParts: [EmailAttachmentValue] = []
        private var loadingObservation: NSKeyValueObservation?
        private var progressObservation: NSKeyValueObservation?
        private var contentSizeObservation: NSKeyValueObservation?
        private var lastObservedContentHeight: CGFloat = 0
        private var activeLoadStartNs: UInt64 = 0
        private var didLogCommitForActiveLoad: Bool = false
        private var activeLoadNumber: Int = 0
        private var reloadRetryTask: Task<Void, Never>?
        private var scrollCaptureTask: Task<Void, Never>?
        private var menuSyncTask: Task<Void, Never>?
        private var isReloadPending: Bool = false
        private var terminationRetryCount: Int = 0
        private var tapRecognizer: UITapGestureRecognizer?
        private var lastTapPointInWebView: CGPoint?
        private var menuButtonsByEmailId: [String: UIButton] = [:]
        /// Centre and size of each menu button in the page's own coordinates, before zooming.
        private var menuButtonPageFrames: [String: CGRect] = [:]
        private var imageRetryTask: Task<Void, Never>?
        private let inlinePartLookup = InlinePartLookup()
        private var pendingScrollAnchor: (emailId: String, topOffset: Double)?

        init(parent: ThreadWebView) {
            self.parent = parent
            super.init()
        }

        func attach(to container: ContainerView) {
            self.container = container
            parent.controller.coordinator = self

            container.onBoundsWidthChanged = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.container != nil else { return }
                    self.syncIfNeeded()
                    self.scheduleMenuButtonSync(delayMs: 80)
                }
            }

            inlinePartLookup.update(parent.inlineParts)
            let provider = makeCIDProvider()
            let acquireStart = ThreadPerfLogger.nowNs()
            let instance = parent.webViewPool.acquire(
                cidProvider: provider,
                onProcessTerminated: { [weak self] terminated in
                    self?.handleWebContentTermination(for: terminated)
                }
            )
            let acquireMs = ThreadPerfLogger.elapsedMs(since: acquireStart)
            ThreadPerfLogger.log(
                threadId: parent.threadId,
                stage: "webview_acquire",
                durationMs: acquireMs,
                details: "hasRuleList=\(instance.hasContentRuleList) inlineCIDParts=\(parent.inlineParts.count)"
            )
            wireCallbacks(on: instance)

            let webView = instance.webView
            webView.scrollView.isScrollEnabled = true
            webView.scrollView.bounces = true
            webView.scrollView.alwaysBounceVertical = true
            webView.scrollView.showsVerticalScrollIndicator = true
            webView.scrollView.showsHorizontalScrollIndicator = false
            webView.scrollView.contentInsetAdjustmentBehavior = .automatic
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear

            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleWebViewTap(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            webView.addGestureRecognizer(recognizer)
            self.tapRecognizer = recognizer
            webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleUserPan))

            webView.removeFromSuperview()
            let initialBounds = container.bounds.width > 1
                ? container.bounds
                : (container.window?.bounds ?? UIScreen.main.bounds)
            webView.frame = initialBounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(webView)
            container.hostedWebView = webView

            self.pooled = instance
            self.lastInlineParts = parent.inlineParts

            observeLoading(webView)
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateDatesIfNeeded() }
            }
            syncIfNeeded()
        }

        @objc private func handleUserPan() {
            parent.controller.hasUserScrolled = true
        }

        func syncIfNeeded() {
            guard let pooled else { return }
            wireCallbacks(on: pooled)

            if parent.inlineParts != lastInlineParts {
                lastInlineParts = parent.inlineParts
                inlinePartLookup.update(parent.inlineParts)
            }

            // Before the load below, so the new document's images are allowed.
            parent.webViewPool.setLoadsImagesDirectly(parent.loadsImagesDirectly, for: pooled)

            if lastLoadedKey != parent.documentKey || lastLoadedPage != parent.page {
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                scrollCaptureTask?.cancel()
                scrollCaptureTask = nil
                menuSyncTask?.cancel()
                menuSyncTask = nil
                imageRetryTask?.cancel()
                imageRetryTask = nil
                removeAllMenuButtons()

                let isSameThreadRebuild = (lastLoadedThreadId == parent.threadId && lastLoadedPage != nil)
                let nextThreadId = parent.threadId
                let nextKey = parent.documentKey
                let nextPage = parent.page

                lastLoadedThreadId = nextThreadId
                lastLoadedKey = nextKey
                lastLoadedPage = nextPage
                lastLoadedNonce = parent.actionNonce
                terminationRetryCount = 0
                isReloadPending = true
                let loadNum = ThreadPerfLogger.nextWebViewLoadIndex(for: nextThreadId)
                activeLoadNumber = loadNum

                if isSameThreadRebuild {
                    let webView = pooled.webView
                    let captureStart = ThreadPerfLogger.nowNs()
                    scrollCaptureTask = Task { @MainActor [weak self, weak pooled] in
                        guard let self, let pooled, self.pooled?.webView === webView else { return }
                        self.pendingScrollAnchor = await self.captureVisibleScrollAnchor(in: webView)
                        let captureMs = ThreadPerfLogger.elapsedMs(since: captureStart)
                        guard !Task.isCancelled,
                              self.pooled?.webView === webView,
                              self.lastLoadedKey == nextKey else { return }
                        self.activeLoadStartNs = ThreadPerfLogger.nowNs()
                        self.didLogCommitForActiveLoad = false
                        ThreadPerfLogger.log(
                            threadId: nextThreadId,
                            stage: "webview_load_start",
                            durationMs: captureMs,
                            details: "loadNum=\(loadNum) sameThreadRebuild=true htmlBytes=\(nextPage.undated.utf8.count) hasRuleList=\(pooled.hasContentRuleList)"
                        )
                        self.load(nextPage, in: pooled)
                    }
                } else {
                    pendingScrollAnchor = nil
                    activeLoadStartNs = ThreadPerfLogger.nowNs()
                    didLogCommitForActiveLoad = false
                    ThreadPerfLogger.log(
                        threadId: nextThreadId,
                        stage: "webview_load_start",
                        details: "loadNum=\(loadNum) sameThreadRebuild=false htmlBytes=\(nextPage.undated.utf8.count) hasRuleList=\(pooled.hasContentRuleList)"
                    )
                    load(nextPage, in: pooled)
                }
            }
            updateDatesIfNeeded()
        }

        private func load(_ page: DatedHTML, in pooled: PooledWebView) {
            pageDates = parent.dates
            pooled.loadSanitizedHTML(page.dated(parent.dates))
        }

        /// Brings the page's dates up to date in place. One still loading is seen to once it has loaded.
        private func updateDatesIfNeeded() {
            guard let webView = pooled?.webView, let page = lastLoadedPage, let nonce = lastLoadedNonce,
                  pageDates != parent.dates, hasLoadedDocument(nonce: nonce) else { return }
            let dates = parent.dates
            let js = ThreadHTMLDocumentBuilder.updateDatesJS(page.dateTexts(dates))
            webView.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
                // Otherwise the next update tries again, or the app becoming active.
                guard case .success(let isWritten) = result, isWritten as? Bool == true,
                      let self, self.lastLoadedNonce == nonce else { return }
                self.pageDates = dates
            }
        }

        func releaseWebView() {
            reloadRetryTask?.cancel()
            reloadRetryTask = nil
            scrollCaptureTask?.cancel()
            scrollCaptureTask = nil
            menuSyncTask?.cancel()
            menuSyncTask = nil
            imageRetryTask?.cancel()
            imageRetryTask = nil
            loadingObservation?.invalidate()
            loadingObservation = nil
            progressObservation?.invalidate()
            progressObservation = nil
            contentSizeObservation?.invalidate()
            contentSizeObservation = nil
            if let activeObserver {
                NotificationCenter.default.removeObserver(activeObserver)
            }
            activeObserver = nil
            activeLoadStartNs = 0
            didLogCommitForActiveLoad = false
            lastObservedContentHeight = 0
            pendingScrollAnchor = nil
            isReloadPending = false
            removeAllMenuButtons()

            if let pooled {
                if let recognizer = tapRecognizer {
                    pooled.webView.removeGestureRecognizer(recognizer)
                }
                pooled.webView.scrollView.panGestureRecognizer.removeTarget(self, action: #selector(handleUserPan))
                pooled.webView.removeFromSuperview()
                parent.webViewPool.release(pooled)
                self.pooled = nil
            }
            tapRecognizer = nil
            container?.hostedWebView = nil
            container = nil
            lastLoadedThreadId = nil
            lastLoadedKey = nil
            lastLoadedPage = nil
            pageDates = nil
            lastLoadedNonce = nil
            terminationRetryCount = 0
            if parent.controller.coordinator === self {
                parent.controller.coordinator = nil
            }
        }

        // MARK: - `.defaultClient` JS Evaluation & Menu Anchor Sync

        func waitForPaint() async {
            // Animation frames only run for a page that is being drawn.
            _ = try? await pooled?.webView.callAsyncJavaScript(
                "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))",
                contentWorld: .defaultClient
            )
        }

        func hasLoadedDocument(nonce: String) -> Bool {
            guard let webView = pooled?.webView else { return false }
            return lastLoadedNonce == nonce && !isReloadPending && !webView.isLoading
        }

        fileprivate func evaluate(_ updates: [ThreadWebViewController.Update]) {
            guard let webView = pooled?.webView else { return }
            let start = ThreadPerfLogger.nowNs()
            let tid = parent.threadId
            let syncDelayMs = updates.compactMap(\.menuSyncDelayMs).max()
            for (index, update) in updates.enumerated() {
                let isLast = index == updates.count - 1
                webView.evaluateJavaScript(update.js, in: nil, in: .defaultClient) { [weak self] _ in
                    ThreadPerfLogger.log(
                        threadId: tid,
                        stage: "js_eval",
                        durationMs: ThreadPerfLogger.elapsedMs(since: start),
                        details: "jsBytes=\(update.js.utf8.count)"
                    )
                    guard isLast, let syncDelayMs else { return }
                    Task { @MainActor [weak self] in
                        self?.scheduleMenuButtonSync(delayMs: syncDelayMs)
                        self?.scheduleImageRetries()
                    }
                }
            }
        }

        func scheduleMenuButtonSync(delayMs: Int) {
            menuSyncTask?.cancel()
            menuSyncTask = Task { @MainActor [weak self] in
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                guard !Task.isCancelled, let self else { return }
                await self.syncMenuButtonsNow()
            }
        }

        /// Loads images again if they failed, as WebKit never does so itself: the network may have dropped,
        /// or an inline image's details may not have been synced yet.
        private func scheduleImageRetries() {
            imageRetryTask?.cancel()
            imageRetryTask = Task { @MainActor [weak self] in
                for delay in [1, 4, 15] {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let webView = self?.pooled?.webView else { return }
                    let js = ThreadHTMLDocumentBuilder.retryFailedImagesJS
                    let result = try? await webView.evaluateJavaScript(js, in: nil, contentWorld: .defaultClient)
                    if let failed = result as? Int, failed > 0 {
                        ThreadPerfLogger.log(threadId: self?.parent.threadId ?? "", stage: "image_retry", details: "images=\(failed)")
                    }
                }
            }
        }

        /// Queries document-space coordinates (relative to the root element, so they don't depend on zoom)
        /// for all visible expanded `[data-fm-menu-id]` buttons and positions transparent native
        /// `UIButton` overlays (`showsMenuAsPrimaryAction = true`) inside `webView.scrollView`.
        private func syncMenuButtonsNow() async {
            guard let webView = pooled?.webView else { return }
            let script = """
            (function() {
              var out = [];
              var page = document.documentElement.getBoundingClientRect();
              var sections = document.querySelectorAll('.fm-msg.is-expanded');
              for (var i = 0; i < sections.length; i++) {
                var btn = sections[i].querySelector('[data-fm-menu-id]');
                if (!btn) continue;
                var id = btn.getAttribute('data-fm-menu-id');
                if (!id) continue;
                var r = btn.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                out.push([id, r.left - page.left, r.top - page.top, r.width, r.height]);
              }
              return out;
            })();
            """
            do {
                let evalStart = ThreadPerfLogger.nowNs()
                let raw = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
                let evalMs = ThreadPerfLogger.elapsedMs(since: evalStart)
                guard !Task.isCancelled, self.pooled?.webView === webView else { return }
                guard let rows = raw as? [[Any]] else { return }
                ThreadPerfLogger.log(
                    threadId: parent.threadId,
                    stage: "js_sync_menu_buttons",
                    durationMs: evalMs,
                    details: "buttons=\(rows.count)"
                )
                var activeIds = Set<String>()
                let scrollView = webView.scrollView

                for row in rows {
                    guard row.count >= 5,
                          let emailId = row[0] as? String,
                          let left = (row[1] as? NSNumber)?.doubleValue,
                          let top = (row[2] as? NSNumber)?.doubleValue,
                          let width = (row[3] as? NSNumber)?.doubleValue,
                          let height = (row[4] as? NSNumber)?.doubleValue else {
                        continue
                    }
                    activeIds.insert(emailId)
                    menuButtonPageFrames[emailId] = CGRect(x: left, y: top, width: width, height: height)

                    let button = menuButtonsByEmailId[emailId] ?? makeNativeMenuButton(for: emailId)
                    if button.superview !== scrollView {
                        scrollView.addSubview(button)
                    }
                    scrollView.bringSubviewToFront(button)
                    menuButtonsByEmailId[emailId] = button
                }

                layoutMenuButtons()

                // Remove buttons for collapsed or removed messages.
                for (emailId, button) in menuButtonsByEmailId where !activeIds.contains(emailId) {
                    button.removeFromSuperview()
                    menuButtonsByEmailId.removeValue(forKey: emailId)
                    menuButtonPageFrames.removeValue(forKey: emailId)
                }
            } catch {
                // Ignore transient JS evaluation errors while WebContent is initializing.
            }
        }

        /// Places the native buttons over the page's own, wherever pinching to zoom has moved them.
        private func layoutMenuButtons() {
            guard let zoom = pooled?.webView.scrollView.zoomScale else { return }
            let minTarget: CGFloat = 44
            for (emailId, button) in menuButtonsByEmailId {
                guard let page = menuButtonPageFrames[emailId] else { continue }
                let w = max(page.width * zoom, minTarget)
                let h = max(page.height * zoom, minTarget)
                button.frame = CGRect(
                    x: (page.midX * zoom - w / 2).rounded(),
                    y: (page.midY * zoom - h / 2).rounded(),
                    width: w,
                    height: h
                )
            }
        }

        private func makeNativeMenuButton(for emailId: String) -> UIButton {
            let button = UIButton(type: .custom)
            button.backgroundColor = .clear
            button.showsMenuAsPrimaryAction = true
            button.accessibilityLabel = "Message actions"
            button.accessibilityIdentifier = "threadDetail.message.\(emailId).actionsMenu"
            button.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    guard let self, let menu = self.parent.onBuildMessageMenu(emailId) else {
                        completion([])
                        return
                    }
                    completion(menu.children)
                }
            ])
            return button
        }

        private func removeAllMenuButtons() {
            for button in menuButtonsByEmailId.values {
                button.removeFromSuperview()
            }
            menuButtonsByEmailId.removeAll()
            menuButtonPageFrames.removeAll()
        }

        /// Fallback native action sheet if `fastermail-action://menu/<emailId>` is tapped directly
        /// before the scroll-locked native `UIButton` finishes repositioning after a CSS transition.
        func presentFallbackActionSheet(for emailId: String, title: String?, actions: [UIAlertAction]) {
            guard let webView = pooled?.webView,
                  let presenter = topViewController(from: webView) else {
                return
            }

            Task { @MainActor [weak self] in
                guard let self, self.pooled?.webView === webView else { return }
                let anchorRect = await self.resolveMenuAnchorRect(for: emailId, in: webView)
                guard !Task.isCancelled, self.pooled?.webView === webView else { return }
                let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
                for action in actions {
                    sheet.addAction(action)
                }
                sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

                if let popover = sheet.popoverPresentationController {
                    popover.sourceView = webView
                    popover.sourceRect = anchorRect
                }
                presenter.present(sheet, animated: true)
            }
        }

        private func resolveMenuAnchorRect(for emailId: String, in webView: WKWebView) async -> CGRect {
            let js = ThreadHTMLDocumentBuilder.menuButtonRectJS(emailId: emailId)
            if let value = try? await webView.evaluateJavaScript(js, in: nil, contentWorld: .defaultClient),
               let arr = value as? [NSNumber],
               arr.count >= 4 {
                let rect = CGRect(
                    x: arr[0].doubleValue,
                    y: arr[1].doubleValue,
                    width: max(arr[2].doubleValue, 1),
                    height: max(arr[3].doubleValue, 1)
                )
                if rect.minX.isFinite && rect.minY.isFinite {
                    return rect
                }
            }
            if let tap = lastTapPointInWebView {
                return CGRect(x: tap.x, y: tap.y, width: 1, height: 1)
            }
            return CGRect(x: webView.bounds.maxX - 32, y: 120, width: 1, height: 1)
        }

        private func topViewController(from view: UIView) -> UIViewController? {
            var responder: UIResponder? = view
            while let next = responder {
                if let vc = next as? UIViewController {
                    var top = vc
                    while let presented = top.presentedViewController {
                        top = presented
                    }
                    return top
                }
                responder = next.next
            }
            return nil
        }

        // MARK: - Gesture & Delegate Hooks

        @objc
        private func handleWebViewTap(_ recognizer: UITapGestureRecognizer) {
            guard let webView = pooled?.webView else { return }
            lastTapPointInWebView = recognizer.location(in: webView)
        }

        nonisolated func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        private func wireCallbacks(on pooled: PooledWebView) {
            pooled.onActionLinkActivated = { [weak self] url in
                guard let self,
                      let action = ThreadHTMLDocumentBuilder.parseActionURL(
                          url,
                          expectedNonce: self.parent.actionNonce
                      ) else {
                    return
                }
                self.parent.onAction(action)
            }
            pooled.onLinkActivated = { [weak self] url in
                self?.parent.onExternalLink(url)
            }
            pooled.onContentRuleListError = { [weak self] _ in
                self?.parent.onRenderFailed?("This conversation couldn’t be displayed because content security rules failed to load.")
            }
        }

        private func observeLoading(_ webView: WKWebView) {
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
                guard let progress = change.newValue, progress > 0 else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.pooled?.webView === webView,
                          self.activeLoadStartNs > 0,
                          !self.didLogCommitForActiveLoad else { return }
                    self.didLogCommitForActiveLoad = true
                    let sinceLoadMs = ThreadPerfLogger.elapsedMs(since: self.activeLoadStartNs)
                    ThreadPerfLogger.log(
                        threadId: self.parent.threadId,
                        stage: "webview_commit_progress",
                        durationMs: sinceLoadMs,
                        details: String(format: "loadNum=%d progress=%.2f", self.activeLoadNumber, progress)
                    )
                }
            }

            loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
                guard let isLoading = change.newValue, !isLoading else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.pooled?.webView === webView, !webView.isLoading else { return }
                    // Another page may be the one that finished: a blank one, or the previous document,
                    // which can do so even after this one's load was asked for. So the page is asked.
                    let nonce = await self.nonceOfDocument(in: webView)
                    guard let nonce, nonce == self.lastLoadedNonce,
                          self.pooled?.webView === webView,
                          !webView.isLoading else { return }
                    let loadDurMs: Double? = self.activeLoadStartNs > 0
                        ? ThreadPerfLogger.elapsedMs(since: self.activeLoadStartNs)
                        : nil
                    self.isReloadPending = false
                    self.updateDatesIfNeeded()
                    let hadAnchor = (self.pendingScrollAnchor != nil)
                    ThreadPerfLogger.log(
                        threadId: self.parent.threadId,
                        stage: "webview_did_finish",
                        durationMs: loadDurMs,
                        details: "loadNum=\(self.activeLoadNumber) hadAnchor=\(hadAnchor) contentHeight=\(Int(webView.scrollView.contentSize.height))"
                    )
                    if let anchor = self.pendingScrollAnchor {
                        self.pendingScrollAnchor = nil
                        // `onDocumentLoaded` targets the opening position; it may be the very top,
                        // which it doesn't scroll to.
                        if !self.parent.retargetsOpeningPosition || self.parent.controller.hasUserScrolled {
                            self.restoreVisibleScrollAnchor(anchor, in: webView)
                        }
                    }
                    // Always notify so a pending initial scroll target is never dropped by an anchor reload.
                    self.parent.onDocumentLoaded?()
                    self.parent.controller.deliverUpdates()
                    self.scheduleMenuButtonSync(delayMs: 40)
                    self.scheduleImageRetries()
                }
            }

            contentSizeObservation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, change in
                guard let newHeight = change.newValue?.height, newHeight.isFinite, newHeight > 1 else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.pooled?.webView === webView else { return }
                    // Zooming changes the content size.
                    self.layoutMenuButtons()
                    guard !webView.isLoading,
                          abs(newHeight - self.lastObservedContentHeight) > 1 else { return }
                    self.lastObservedContentHeight = newHeight
                    self.scheduleMenuButtonSync(delayMs: 120)
                }
            }
        }

        private func nonceOfDocument(in webView: WKWebView) async -> String? {
            try? await webView.evaluateJavaScript(
                "document.querySelector('meta[name=\"fm-document\"]')?.content ?? null",
                in: nil,
                contentWorld: .defaultClient
            ) as? String
        }

        private func captureVisibleScrollAnchor(in webView: WKWebView) async -> (emailId: String, topOffset: Double)? {
            let script = """
            (function() {
              var sections = document.querySelectorAll('[data-fm-email-id]');
              for (var i = 0; i < sections.length; i++) {
                var r = sections[i].getBoundingClientRect();
                if (r.bottom > 0) {
                  var id = sections[i].getAttribute('data-fm-email-id');
                  if (id) return [id, r.top];
                }
              }
              return null;
            })();
            """
            guard let raw = try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient),
                  let arr = raw as? [Any],
                  arr.count >= 2,
                  let emailId = arr[0] as? String,
                  let top = (arr[1] as? NSNumber)?.doubleValue,
                  top.isFinite else {
                return nil
            }
            return (emailId, top)
        }

        private func restoreVisibleScrollAnchor(_ anchor: (emailId: String, topOffset: Double), in webView: WKWebView) {
            let idLit = ThreadHTMLDocumentBuilder.jsStringLiteral(anchor.emailId)
            let js = """
            (function() {
              var id = \(idLit);
              var selector = '[data-fm-email-id="' + (typeof CSS !== 'undefined' && CSS.escape ? CSS.escape(id) : id) + '"]';
              var el = document.querySelector(selector);
              if (!el) return false;
              var r = el.getBoundingClientRect();
              var delta = r.top - (\(anchor.topOffset));
              if (Math.abs(delta) > 1) {
                window.scrollBy(0, delta);
              }
              return true;
            })();
            """
            webView.evaluateJavaScript(js, in: nil, in: .defaultClient) { _ in }
        }

        private func handleWebContentTermination(for terminated: PooledWebView) {
            guard lastLoadedPage != nil else { return }
            if let onNeedsRebuild = parent.onNeedsRebuild {
                onNeedsRebuild()
                return
            }
            guard terminationRetryCount < Self.maxTerminationRetries else {
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                parent.onRenderFailed?("This conversation couldn’t be displayed because the renderer stopped repeatedly.")
                return
            }
            terminationRetryCount += 1
            let delayMs = terminationRetryCount == 1 ? 250 : 750
            reloadRetryTask?.cancel()
            reloadRetryTask = Task { @MainActor [weak self, weak terminated] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, let terminated, self.pooled === terminated else { return }
                if let page = self.lastLoadedPage {
                    self.load(page, in: terminated)
                }
            }
        }

        // MARK: - CID Inline Image Provider

        /// One provider serves the view for its whole life, as replacing it cancels the images still loading.
        private func makeCIDProvider() -> any CIDBlobProvider {
            let partLookup = inlinePartLookup
            let cache = parent.attachmentCache
            let engine = parent.syncEngine
            let maxBytes = Self.maxInlineCIDBytes
            let allowedMIMEs = Self.allowedInlineImageMIMETypes

            return ClosureCIDBlobProvider { contentID in
                let normalized = CIDURLUtility.normalizeContentID(contentID).lowercased()
                guard let part = await partLookup.part(forContentID: normalized) else {
                    return nil
                }

                let declaredMIME = part.type
                    .split(separator: ";")
                    .first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                // Some senders don't say that an inline image is one, so look at the data instead.
                let isUntyped = declaredMIME.isEmpty || declaredMIME == "application/octet-stream"
                guard isUntyped || allowedMIMEs.contains(declaredMIME) else {
                    return nil
                }
                let makeBlob: (Data) -> CIDBlob? = { data in
                    let mimeType = isUntyped ? Self.imageMIMEType(of: data) : declaredMIME
                    guard let mimeType, allowedMIMEs.contains(mimeType) else { return nil }
                    return CIDBlob(data: data, mimeType: mimeType)
                }

                guard part.size <= maxBytes else {
                    throw CIDSchemeError.blobTooLarge(size: Int(min(part.size, Int64(Int.max))), limit: Int(maxBytes))
                }

                if let cachedURL = cache.pinnedURL(forBlobId: part.blobId) {
                    defer { cache.unpin(blobId: part.blobId) }
                    if let data = try Self.readCappedFile(at: cachedURL, maxBytes: maxBytes) {
                        return makeBlob(data)
                    }
                }

                guard let engine else { return nil }
                cache.pin(blobId: part.blobId)
                defer { cache.unpin(blobId: part.blobId) }
                let downloadedURL = try await engine.downloadAttachment(
                    blobId: part.blobId,
                    filename: part.name ?? "inline-\(part.blobId)",
                    contentType: declaredMIME.isEmpty ? "application/octet-stream" : declaredMIME
                )
                guard let data = try Self.readCappedFile(at: downloadedURL, maxBytes: maxBytes) else {
                    return nil
                }
                return makeBlob(data)
            }
        }

        nonisolated static func imageMIMEType(of data: Data) -> String? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let type = CGImageSourceGetType(source) else { return nil }
            return UTType(type as String)?.preferredMIMEType
        }

        private nonisolated static func readCappedFile(at url: URL, maxBytes: Int64) throws -> Data? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if let fileSize = (attrs[.size] as? NSNumber)?.int64Value, fileSize > maxBytes {
                throw CIDSchemeError.blobTooLarge(size: Int(min(fileSize, Int64(Int.max))), limit: Int(maxBytes))
            }
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            if Int64(data.count) > maxBytes {
                throw CIDSchemeError.blobTooLarge(size: data.count, limit: Int(maxBytes))
            }
            return data
        }
    }
}

/// The thread's inline images by Content-ID. The page may ask for one just before SwiftUI passes on
/// the message it belongs to, so a missing image is waited for briefly.
final class InlinePartLookup: Sendable {
    private let parts = OSAllocatedUnfairLock<[String: EmailAttachmentValue]>(initialState: [:])

    func update(_ inlineParts: [EmailAttachmentValue]) {
        var lookup: [String: EmailAttachmentValue] = [:]
        for part in inlineParts {
            guard let cid = part.cid, !cid.isEmpty else { continue }
            lookup[CIDURLUtility.normalizeContentID(cid).lowercased()] = part
        }
        parts.withLock { [lookup] in $0 = lookup }
    }

    func part(forContentID contentID: String) async -> EmailAttachmentValue? {
        for attempt in 0..<4 {
            if let part = parts.withLock({ $0[contentID] }) { return part }
            if attempt < 3 { try? await Task.sleep(for: .milliseconds(150)) }
        }
        return nil
    }
}
