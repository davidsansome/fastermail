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
        private static let maxDynamicHeight: CGFloat = 20_000
        private static let maxMeasurementPasses: Int = 4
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
        private var reloadRetryTask: Task<Void, Never>?
        private var measurementPassCount: Int = 0
        private var terminationRetryCount: Int = 0

        init(parent: MessageBodyWebView) {
            self.parent = parent
        }

        func attach(to container: WebViewContainer) {
            self.container = container
            container.onWidthChanged = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let container = self.container else { return }
                    self.measurementPassCount = 0
                    self.syncContentIfNeeded(in: container)
                    self.scheduleHeightMeasurement()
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

        func syncContentIfNeeded(in container: WebViewContainer) {
            guard let pooled else { return }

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
                guard container.bounds.width > 1 else { return }
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                lastLoadedHTML = parent.html
                measurementPassCount = 0
                terminationRetryCount = 0
                pooled.loadSanitizedHTML(parent.html)
                scheduleHeightMeasurement()
            }
        }

        func releaseWebView() {
            measureTask?.cancel()
            measureTask = nil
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
            measurementPassCount = 0
            terminationRetryCount = 0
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
                self.measurementPassCount = 0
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
                    self?.scheduleHeightMeasurement()
                }
            }
        }

        private func handleObservedContentHeight(_ observedHeight: CGFloat) {
            guard observedHeight.isFinite, observedHeight > 1 else { return }
            guard measurementPassCount < Self.maxMeasurementPasses else { return }
            let clampedObserved = clampHeight(observedHeight)
            guard abs(clampedObserved - parent.dynamicHeight) > 2 else { return }
            // Schedule a bounded layout measurement so collapsing quoted text can also shrink height cleanly.
            scheduleHeightMeasurement(fallbackHeight: clampedObserved)
        }

        private func clampHeight(_ raw: CGFloat) -> CGFloat {
            guard raw.isFinite, raw > 0 else { return Self.minDynamicHeight }
            return min(max(Self.minDynamicHeight, ceil(raw)), Self.maxDynamicHeight)
        }

        private func applyDynamicHeight(_ height: CGFloat, in webView: WKWebView) {
            let clamped = clampHeight(height)
            let needsInternalScroll = clamped >= Self.maxDynamicHeight
            if webView.scrollView.isScrollEnabled != needsInternalScroll {
                webView.scrollView.isScrollEnabled = needsInternalScroll
                webView.scrollView.showsVerticalScrollIndicator = needsInternalScroll
            }
            if abs(parent.dynamicHeight - clamped) > 2 {
                parent.dynamicHeight = clamped
            }
        }

        private func scheduleHeightMeasurement(fallbackHeight: CGFloat? = nil) {
            guard let container, container.bounds.width > 1 else { return }
            guard measurementPassCount < Self.maxMeasurementPasses else { return }
            measureTask?.cancel()
            measureTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(35))
                guard !Task.isCancelled, let self, let webView = self.pooled?.webView else { return }
                guard webView.bounds.width > 1, self.measurementPassCount < Self.maxMeasurementPasses else { return }

                self.measurementPassCount += 1
                let measured = await self.measureExactDocumentHeight(in: webView)
                let resolved = measured ?? fallbackHeight ?? webView.scrollView.contentSize.height
                let previous = self.parent.dynamicHeight
                self.applyDynamicHeight(resolved, in: webView)

                // Single bounded follow-up pass after async CID / proxied images settle.
                guard self.measurementPassCount < Self.maxMeasurementPasses else { return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let webViewAgain = self.pooled?.webView else { return }
                guard self.measurementPassCount < Self.maxMeasurementPasses else { return }
                self.measurementPassCount += 1
                if let settled = await self.measureExactDocumentHeight(in: webViewAgain) {
                    let clampedSettled = self.clampHeight(settled)
                    if abs(clampedSettled - previous) > 2 || abs(clampedSettled - self.parent.dynamicHeight) > 2 {
                        self.applyDynamicHeight(clampedSettled, in: webViewAgain)
                    }
                }
            }
        }

        /// Evaluates a read-only layout measurement in `.defaultClient` (isolated from page JS & CSP)
        /// using `documentElement.scrollHeight` and `body.scrollHeight` with `100vh` neutralized,
        /// avoiding infinite resize feedback loops.
        private func measureExactDocumentHeight(in webView: WKWebView) async -> CGFloat? {
            let script = """
            (function() {
              if (!document.body) return 0;
              var body = document.body;
              var docEl = document.documentElement;
              var maxBottom = Math.max(
                body.scrollHeight || 0,
                body.offsetHeight || 0,
                docEl ? (docEl.scrollHeight || 0) : 0
              );
              var children = body.children;
              var limit = Math.min(children.length, 250);
              for (var i = 0; i < limit; i++) {
                var r = children[i].getBoundingClientRect();
                if (r.bottom > maxBottom && r.bottom < 1000000) maxBottom = r.bottom;
              }
              return Math.min(Math.ceil(maxBottom), 20000);
            })();
            """
            do {
                let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
                if let num = value as? NSNumber {
                    let h = CGFloat(num.doubleValue)
                    return h.isFinite && h > 0 ? min(h, Self.maxDynamicHeight) : nil
                }
            } catch {
                // Fall back to UIScrollView.contentSize when WebContent is still initializing.
            }
            let scrollHeight = webView.scrollView.contentSize.height
            return scrollHeight.isFinite && scrollHeight > 0 ? min(scrollHeight, Self.maxDynamicHeight) : nil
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
