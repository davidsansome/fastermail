import DesignSystem
import HTMLRendering
import Storage
import SwiftUI
import SyncEngine
import WebKit

/// Sandboxed, pre-warmed `WKWebView` wrapper backed by `AppEnvironment.webViewPool`.
///
/// Key properties:
/// - Acquires a `PooledWebView` on creation and releases it cleanly on dismantle/collapse.
/// - Never overwrites `PooledWebView`'s internal `WKNavigationDelegate` (`WebViewNavigationProxy`).
/// - Serves `fastermail-cid://` inline images via `CIDSchemeHandler` backed by `AttachmentDiskCache`
///   and on-demand `SyncEngine.downloadAttachment(...)`.
/// - Auto-reloads cleanly on `webViewWebContentProcessDidTerminate`.
/// - Dynamically tracks intrinsic document height without nested vertical scrolling traps.
struct MessageBodyWebView: UIViewRepresentable {
    let emailId: String
    let html: String
    let inlineParts: [EmailAttachmentValue]
    let forceLightMode: Bool
    let webViewPool: WebViewPool
    let attachmentCache: AttachmentDiskCache
    let syncEngine: SyncEngine?
    @Binding var dynamicHeight: CGFloat
    let onLinkActivated: @MainActor (URL) -> Void
    var onRenderFailed: (@MainActor (String) -> Void)? = nil
    var onContentSettled: (@MainActor (_ html: String, _ height: CGFloat) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WebViewContainer {
        let container = WebViewContainer()
        container.backgroundColor = .clear
        container.isOpaque = false
        context.coordinator.attach(to: container)
        return container
    }

    func updateUIView(_ uiView: WebViewContainer, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncContentIfNeeded(in: uiView)
    }

    static func dismantleUIView(_ uiView: WebViewContainer, coordinator: Coordinator) {
        coordinator.releaseWebView()
    }

    // MARK: - Container View

    final class WebViewContainer: UIView {
        weak var hostedWebView: WKWebView?
        var onWidthChanged: ((CGFloat) -> Void)?
        private var lastReportedWidth: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            hostedWebView?.frame = bounds
            let width = bounds.width.rounded()
            if width > 0 && abs(width - lastReportedWidth) > 1 {
                lastReportedWidth = width
                onWidthChanged?(width)
            }
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator {
        private static let minDynamicHeight: CGFloat = 36
        private static let maxDynamicHeight: CGFloat = 45_000
        private static let maxTotalMeasurementsPerLoad: Int = 32
        private static let maxConsecutiveFeedbackGrowths: Int = 4
        private static let maxConsecutiveRapidGrowthsHardCap: Int = 8
        private static let feedbackWindowSeconds: Double = 0.65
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

        var parent: MessageBodyWebView

        private var pooled: PooledWebView?
        private weak var container: WebViewContainer?
        private var lastLoadedHTML: String?
        private var lastInlineParts: [EmailAttachmentValue] = []
        private var contentSizeObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private var measureTask: Task<Void, Never>?
        private var loadTimeoutTask: Task<Void, Never>?
        private var reloadRetryTask: Task<Void, Never>?
        private var totalMeasurementCount: Int = 0
        private var consecutiveRapidGrowths: Int = 0
        private var lastGrowthDelta: CGFloat = 0
        private var lastHeightIncreaseTime: ContinuousClock.Instant?
        private var feedbackLoopLocked: Bool = false
        private var terminationRetryCount: Int = 0
        private var isAwaitingLoadFinish: Bool = false
        private var didNotifySettledForCurrentHTML: Bool = false

        init(parent: MessageBodyWebView) {
            self.parent = parent
        }

        private func resetMeasurementTracking() {
            totalMeasurementCount = 0
            consecutiveRapidGrowths = 0
            lastGrowthDelta = 0
            lastHeightIncreaseTime = nil
            feedbackLoopLocked = false
        }

        func attach(to container: WebViewContainer) {
            self.container = container
            container.onWidthChanged = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let container = self.container else { return }
                    self.resetMeasurementTracking()
                    let startedNewLoad = self.syncContentIfNeeded(in: container)
                    if !startedNewLoad,
                       !self.isAwaitingLoadFinish,
                       !(self.pooled?.webView.isLoading ?? false) {
                        self.scheduleHeightMeasurement(debounceMs: 40, includeFollowUp: true)
                    }
                }
            }

            let provider = makeCIDProvider(for: parent.inlineParts)
            let instance = parent.webViewPool.acquire(
                cidProvider: provider,
                onProcessTerminated: { [weak self] terminated in
                    self?.handleWebContentTermination(for: terminated)
                }
            )
            instance.onLinkActivated = { [weak self] url in
                self?.parent.onLinkActivated(url)
            }
            instance.onContentRuleListError = { [weak self] _ in
                self?.parent.onRenderFailed?("This message couldn’t be displayed because content security rules failed to load.")
            }

            let webView = instance.webView
            webView.scrollView.isScrollEnabled = false
            webView.scrollView.bounces = false
            webView.scrollView.showsVerticalScrollIndicator = false
            webView.scrollView.showsHorizontalScrollIndicator = false
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear

            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(webView)
            container.hostedWebView = webView

            self.pooled = instance
            self.lastInlineParts = parent.inlineParts

            observeWebView(webView)
            syncContentIfNeeded(in: container)
        }

        @discardableResult
        func syncContentIfNeeded(in container: WebViewContainer) -> Bool {
            guard let pooled else { return false }

            pooled.onLinkActivated = { [weak self] url in
                self?.parent.onLinkActivated(url)
            }
            pooled.onContentRuleListError = { [weak self] _ in
                self?.parent.onRenderFailed?("This message couldn’t be displayed because content security rules failed to load.")
            }

            if parent.inlineParts != lastInlineParts {
                lastInlineParts = parent.inlineParts
                pooled.cidSchemeHandler.setProvider(makeCIDProvider(for: parent.inlineParts))
            }

            if lastLoadedHTML != parent.html {
                // Defer loading until the container has a valid non-zero width so WebKit lays out
                // at the real viewport width instead of wrapping into a 0px-wide column first.
                guard container.bounds.width > 1 else { return false }
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                loadTimeoutTask?.cancel()
                loadTimeoutTask = nil
                let htmlToLoad = parent.html
                lastLoadedHTML = htmlToLoad
                resetMeasurementTracking()
                terminationRetryCount = 0
                isAwaitingLoadFinish = true
                didNotifySettledForCurrentHTML = false
                pooled.webView.scrollView.setContentOffset(.zero, animated: false)
                pooled.loadSanitizedHTML(htmlToLoad)
                // Safety fallback in case `isLoading` does not transition (e.g. cached/empty load);
                // primary measurement triggers after `isLoading` becomes `false` and paint commits.
                scheduleHeightMeasurement(debounceMs: 350, includeFollowUp: true, requireLoadComplete: true)
                // Hard 1.5s timeout so a slow/hanging remote subresource cannot block reveal/settle forever.
                loadTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, let self,
                          self.lastLoadedHTML == htmlToLoad,
                          !self.didNotifySettledForCurrentHTML else { return }
                    self.isAwaitingLoadFinish = false
                    self.scheduleHeightMeasurement(debounceMs: 0, includeFollowUp: true, requireLoadComplete: false)
                }
                return true
            }
            return false
        }

        func releaseWebView() {
            measureTask?.cancel()
            measureTask = nil
            loadTimeoutTask?.cancel()
            loadTimeoutTask = nil
            reloadRetryTask?.cancel()
            reloadRetryTask = nil
            contentSizeObservation?.invalidate()
            contentSizeObservation = nil
            loadingObservation?.invalidate()
            loadingObservation = nil

            if let pooled {
                pooled.webView.removeFromSuperview()
                parent.webViewPool.release(pooled)
                self.pooled = nil
            }
            container?.hostedWebView = nil
            container = nil
            lastLoadedHTML = nil
            resetMeasurementTracking()
            terminationRetryCount = 0
            isAwaitingLoadFinish = false
            didNotifySettledForCurrentHTML = false
        }

        private func handleWebContentTermination(for terminated: PooledWebView) {
            guard let html = lastLoadedHTML else { return }
            guard terminationRetryCount < Self.maxTerminationRetries else {
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                parent.onRenderFailed?("This message couldn’t be displayed because the renderer stopped repeatedly.")
                return
            }
            terminationRetryCount += 1
            let delayMs = terminationRetryCount == 1 ? 250 : 750
            reloadRetryTask?.cancel()
            reloadRetryTask = Task { @MainActor [weak self, weak terminated] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, let terminated, self.lastLoadedHTML == html else { return }
                self.resetMeasurementTracking()
                terminated.loadSanitizedHTML(html)
            }
        }

        private func observeWebView(_ webView: WKWebView) {
            contentSizeObservation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, change in
                guard let newSize = change.newValue else { return }
                let height = newSize.height
                Task { @MainActor [weak self] in
                    self?.handleObservedContentHeight(height)
                }
            }

            loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
                guard let isLoading = change.newValue, !isLoading else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isAwaitingLoadFinish = false
                    // Give WebKit ~3 display frames (50ms) at opacity=1 behind the veil to
                    // finish layout, zoomScale, and GPU tile rasterization before revealing.
                    self.scheduleHeightMeasurement(debounceMs: 50, includeFollowUp: true, requireLoadComplete: true)
                }
            }
        }

        private func handleObservedContentHeight(_ observedHeight: CGFloat) {
            guard observedHeight.isFinite, observedHeight > 1 else { return }
            guard !isAwaitingLoadFinish, !(pooled?.webView.isLoading ?? false) else { return }
            guard !feedbackLoopLocked else { return }
            guard totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }
            let clampedObserved = clampHeight(observedHeight)
            guard abs(clampedObserved - parent.dynamicHeight) > 2 else { return }
            // Debounce KVO bursts so late-loading proxied/CID images still resize smoothly
            // without burning measurement passes during rapid layout ticks.
            scheduleHeightMeasurement(debounceMs: 110, fallbackHeight: clampedObserved, includeFollowUp: false)
        }

        private func clampHeight(_ raw: CGFloat) -> CGFloat {
            guard raw.isFinite, raw > 0 else { return Self.minDynamicHeight }
            return min(max(Self.minDynamicHeight, ceil(raw)), Self.maxDynamicHeight)
        }

        private func notifyContentSettledIfNeeded(for loadedHTML: String?, height: CGFloat) {
            guard !didNotifySettledForCurrentHTML,
                  let loadedHTML,
                  loadedHTML == lastLoadedHTML,
                  loadedHTML == parent.html else { return }
            didNotifySettledForCurrentHTML = true
            loadTimeoutTask?.cancel()
            loadTimeoutTask = nil
            parent.onContentSettled?(loadedHTML, height)
        }

        @discardableResult
        private func applyDynamicHeight(
            _ height: CGFloat,
            pendingImageCount: Int,
            in webView: WKWebView
        ) -> CGFloat {
            let clamped = clampHeight(height)
            // Keep message bodies non-scrollable so they never trap vertical scrolling inside the thread.
            if webView.scrollView.isScrollEnabled {
                webView.scrollView.isScrollEnabled = false
            }
            if webView.scrollView.showsVerticalScrollIndicator {
                webView.scrollView.showsVerticalScrollIndicator = false
            }

            let delta = clamped - parent.dynamicHeight
            guard abs(delta) > 2 else { return parent.dynamicHeight }

            let now = ContinuousClock.now
            if delta > 0 {
                let isRapidFollowingIncrease: Bool
                if let lastTime = lastHeightIncreaseTime {
                    let elapsed = now - lastTime
                    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                    isRapidFollowingIncrease = seconds < Self.feedbackWindowSeconds
                } else {
                    isRapidFollowingIncrease = false
                }

                if isRapidFollowingIncrease {
                    let looksLikeViewportLoop = pendingImageCount == 0
                        && (delta <= 80 || abs(delta - lastGrowthDelta) <= 10)
                    consecutiveRapidGrowths += 1
                    if (looksLikeViewportLoop && consecutiveRapidGrowths >= Self.maxConsecutiveFeedbackGrowths)
                        || consecutiveRapidGrowths >= Self.maxConsecutiveRapidGrowthsHardCap {
                        feedbackLoopLocked = true
                        return parent.dynamicHeight
                    }
                } else {
                    // Sufficient time elapsed (e.g. a late-loading image arrived): reset loop detector.
                    consecutiveRapidGrowths = 1
                }

                lastGrowthDelta = delta
                lastHeightIncreaseTime = now
            } else {
                // Height shrank (e.g. collapsed quoted text): not a monotonic growth loop.
                consecutiveRapidGrowths = 0
                lastGrowthDelta = 0
                lastHeightIncreaseTime = nil
            }

            parent.dynamicHeight = clamped
            return clamped
        }

        private func scheduleHeightMeasurement(
            debounceMs: Int = 40,
            fallbackHeight: CGFloat? = nil,
            includeFollowUp: Bool = false,
            requireLoadComplete: Bool = false
        ) {
            guard let container, container.bounds.width > 1 else { return }
            let expectedHTML = lastLoadedHTML
            guard !feedbackLoopLocked, totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else {
                notifyContentSettledIfNeeded(for: expectedHTML, height: parent.dynamicHeight)
                return
            }
            measureTask?.cancel()
            measureTask = Task { @MainActor [weak self] in
                if debounceMs > 0 {
                    try? await Task.sleep(for: .milliseconds(debounceMs))
                }
                guard !Task.isCancelled, let self, let webView = self.pooled?.webView else { return }
                guard self.lastLoadedHTML == expectedHTML else { return }
                if requireLoadComplete && webView.isLoading { return }
                guard webView.bounds.width > 1 else { return }
                guard !self.feedbackLoopLocked,
                      self.totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else {
                    self.notifyContentSettledIfNeeded(for: expectedHTML, height: self.parent.dynamicHeight)
                    return
                }

                self.isAwaitingLoadFinish = false
                let measurement = await self.measureExactDocumentHeight(in: webView)
                guard !Task.isCancelled, self.lastLoadedHTML == expectedHTML else { return }
                self.totalMeasurementCount += 1
                let resolved = measurement?.height ?? fallbackHeight ?? webView.scrollView.contentSize.height
                let pendingImages = measurement?.pendingImages ?? 0
                let appliedHeight = self.applyDynamicHeight(resolved, pendingImageCount: pendingImages, in: webView)
                self.notifyContentSettledIfNeeded(for: expectedHTML, height: appliedHeight)

                guard includeFollowUp,
                      !self.feedbackLoopLocked,
                      self.totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }

                // Bounded follow-up pass after initial CID / proxied images settle.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let webViewAgain = self.pooled?.webView else { return }
                guard self.lastLoadedHTML == expectedHTML else { return }
                guard !self.feedbackLoopLocked,
                      self.totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }
                if let settled = await self.measureExactDocumentHeight(in: webViewAgain) {
                    guard !Task.isCancelled, self.lastLoadedHTML == expectedHTML else { return }
                    self.totalMeasurementCount += 1
                    self.applyDynamicHeight(settled.height, pendingImageCount: settled.pendingImages, in: webViewAgain)
                }
            }
        }

        private struct DocumentMeasurement {
            let height: CGFloat
            let pendingImages: Int
        }

        /// Evaluates a read-only layout measurement in `.defaultClient` (isolated from page JS & CSP)
        /// using intrinsic `body` content bounds (excluding `documentElement.scrollHeight`, which
        /// expands to `window.innerHeight` and would otherwise prevent shrinking) scaled by the
        /// active `WKScrollView.zoomScale` so shrink-to-fit emails never leave blank space at the bottom.
        private func measureExactDocumentHeight(in webView: WKWebView) async -> DocumentMeasurement? {
            let maxLimit = Int(Self.maxDynamicHeight)
            let script = """
            (function() {
              if (!document.body) return [0, 0];
              var body = document.body;
              var scrollY = window.scrollY || window.pageYOffset || 0;
              var bodyRect = body.getBoundingClientRect();
              var maxBottom = Math.max(
                body.offsetHeight || 0,
                bodyRect ? Math.ceil(bodyRect.height) : 0
              );
              var children = body.children;
              var limit = Math.min(children.length, 250);
              for (var i = 0; i < limit; i++) {
                var child = children[i];
                var cs = window.getComputedStyle(child);
                if (cs && (cs.display === "none" || cs.visibility === "hidden")) continue;
                var r = child.getBoundingClientRect();
                if (r.height <= 0 && r.width <= 0 && (child.scrollHeight || 0) <= 0) continue;
                var bottom = r.bottom + scrollY;
                if (cs && cs.overflowY !== "hidden" && cs.overflowY !== "clip" && child.scrollHeight > r.height) {
                  var overflowBottom = r.top + scrollY + child.scrollHeight;
                  if (overflowBottom > bottom) bottom = overflowBottom;
                }
                if (bottom > maxBottom && bottom < 1000000) maxBottom = bottom;
              }
              var pending = 0;
              var imgs = document.images;
              if (imgs) {
                var imgLimit = Math.min(imgs.length, 100);
                for (var j = 0; j < imgLimit; j++) {
                  if (!imgs[j].complete) pending++;
                }
              }
              return [Math.min(Math.ceil(maxBottom), \(maxLimit)), pending];
            })();
            """
            let zoomScale = webView.scrollView.zoomScale
            let effectiveScale: CGFloat = (zoomScale.isFinite && zoomScale > 0.05 && zoomScale < 1.0) ? zoomScale : 1.0
            do {
                let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
                if let array = value as? [NSNumber], array.count >= 2 {
                    let cssHeight = CGFloat(array[0].doubleValue)
                    let pending = max(0, array[1].intValue)
                    if cssHeight.isFinite && cssHeight > 0 {
                        let scaledHeight = ceil(cssHeight * effectiveScale)
                        return DocumentMeasurement(height: min(scaledHeight, Self.maxDynamicHeight), pendingImages: pending)
                    }
                } else if let num = value as? NSNumber {
                    let cssHeight = CGFloat(num.doubleValue)
                    if cssHeight.isFinite && cssHeight > 0 {
                        let scaledHeight = ceil(cssHeight * effectiveScale)
                        return DocumentMeasurement(height: min(scaledHeight, Self.maxDynamicHeight), pendingImages: 0)
                    }
                }
            } catch {
                // Fall back to UIScrollView.contentSize when WebContent is still initializing.
            }
            let scrollHeight = webView.scrollView.contentSize.height
            guard scrollHeight.isFinite && scrollHeight > 0 else { return nil }
            return DocumentMeasurement(height: min(scrollHeight, Self.maxDynamicHeight), pendingImages: 0)
        }

        private func makeCIDProvider(for inlineParts: [EmailAttachmentValue]) -> (any CIDBlobProvider)? {
            guard !inlineParts.isEmpty else { return nil }

            var lookup: [String: EmailAttachmentValue] = [:]
            for part in inlineParts {
                guard let cid = part.cid, !cid.isEmpty else { continue }
                let normalized = CIDURLUtility.normalizeContentID(cid).lowercased()
                lookup[normalized] = part
            }

            let partLookup = lookup
            let cache = parent.attachmentCache
            let engine = parent.syncEngine
            let maxBytes = Self.maxInlineCIDBytes
            let allowedMIMEs = Self.allowedInlineImageMIMETypes

            return ClosureCIDBlobProvider { contentID in
                let normalized = CIDURLUtility.normalizeContentID(contentID).lowercased()
                guard let part = partLookup[normalized] else {
                    return nil
                }

                // Enforce raster image MIME allowlist (blocks SVG/HTML/executable inline CID payloads).
                let normalizedMIME = part.type
                    .split(separator: ";")
                    .first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                guard allowedMIMEs.contains(normalizedMIME) else {
                    return nil
                }

                // Reject oversized inline blobs before reading or downloading.
                guard part.size <= maxBytes else {
                    throw CIDSchemeError.blobTooLarge(size: Int(min(part.size, Int64(Int.max))), limit: Int(maxBytes))
                }

                // 1. Atomic cache lookup + pin so concurrent LRU eviction cannot delete the file mid-read.
                if let cachedURL = cache.pinnedURL(forBlobId: part.blobId) {
                    defer { cache.unpin(blobId: part.blobId) }
                    if let data = try Self.readCappedFile(at: cachedURL, maxBytes: maxBytes) {
                        return CIDBlob(data: data, mimeType: normalizedMIME)
                    }
                }

                // 2. On-demand download via SyncEngine with pre-download cache pin.
                guard let engine else { return nil }
                cache.pin(blobId: part.blobId)
                defer { cache.unpin(blobId: part.blobId) }
                let downloadedURL = try await engine.downloadAttachment(
                    blobId: part.blobId,
                    filename: part.name ?? "inline-\(part.blobId)",
                    contentType: normalizedMIME
                )
                guard let data = try Self.readCappedFile(at: downloadedURL, maxBytes: maxBytes) else {
                    return nil
                }
                return CIDBlob(data: data, mimeType: normalizedMIME)
            }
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
