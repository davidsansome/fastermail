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
        var parent: MessageBodyWebView

        private var pooled: PooledWebView?
        private weak var container: WebViewContainer?
        private var lastLoadedHTML: String?
        private var lastInlineParts: [EmailAttachmentValue] = []
        private var contentSizeObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private var measureTask: Task<Void, Never>?

        init(parent: MessageBodyWebView) {
            self.parent = parent
        }

        func attach(to container: WebViewContainer) {
            self.container = container
            container.onWidthChanged = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let container = self.container else { return }
                    self.syncContentIfNeeded(in: container)
                    self.scheduleHeightMeasurement()
                }
            }

            let provider = makeCIDProvider(for: parent.inlineParts)
            let instance = parent.webViewPool.acquire(
                cidProvider: provider,
                onProcessTerminated: { [weak self] terminated in
                    guard let self, let html = self.lastLoadedHTML else { return }
                    terminated.loadSanitizedHTML(html)
                }
            )
            instance.onLinkActivated = { [weak self] url in
                self?.parent.onLinkActivated(url)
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

            if parent.inlineParts != lastInlineParts {
                lastInlineParts = parent.inlineParts
                pooled.cidSchemeHandler.setProvider(makeCIDProvider(for: parent.inlineParts))
            }

            if lastLoadedHTML != parent.html {
                // Defer loading until the container has a valid non-zero width so WebKit lays out
                // at the real viewport width instead of wrapping into a 0px-wide column first.
                guard container.bounds.width > 1 else { return }
                lastLoadedHTML = parent.html
                pooled.loadSanitizedHTML(parent.html)
                scheduleHeightMeasurement()
            }
        }

        func releaseWebView() {
            measureTask?.cancel()
            measureTask = nil
            contentSizeObservation?.invalidate()
            contentSizeObservation = nil
            loadingObservation?.invalidate()
            loadingObservation = nil

            if let pooled {
                pooled.webView.removeFromSuperview()
                pooled.webView.scrollView.isScrollEnabled = true
                parent.webViewPool.release(pooled)
                self.pooled = nil
            }
            container?.hostedWebView = nil
            container = nil
            lastLoadedHTML = nil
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
            // Schedule an exact layout measurement so collapsing quoted text can also shrink height cleanly.
            scheduleHeightMeasurement(fallbackHeight: observedHeight)
        }

        private func scheduleHeightMeasurement(fallbackHeight: CGFloat? = nil) {
            guard let container, container.bounds.width > 1 else { return }
            measureTask?.cancel()
            measureTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(35))
                guard !Task.isCancelled, let self, let webView = self.pooled?.webView else { return }
                guard webView.bounds.width > 1 else { return }

                let measured = await self.measureExactDocumentHeight(in: webView)
                let resolved = measured ?? fallbackHeight ?? webView.scrollView.contentSize.height
                let clamped = max(36, ceil(resolved))

                if abs(self.parent.dynamicHeight - clamped) > 1 {
                    self.parent.dynamicHeight = clamped
                }

                // Follow-up pass after async CID / proxied images settle.
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let webViewAgain = self.pooled?.webView else { return }
                if let settled = await self.measureExactDocumentHeight(in: webViewAgain) {
                    let finalClamped = max(36, ceil(settled))
                    if abs(self.parent.dynamicHeight - finalClamped) > 1 {
                        self.parent.dynamicHeight = finalClamped
                    }
                }
            }
        }

        /// Evaluates a read-only layout measurement in `.defaultClient` (isolated from page JS & CSP)
        /// so content can both grow for async images and shrink accurately when quoted text collapses.
        private func measureExactDocumentHeight(in webView: WKWebView) async -> CGFloat? {
            let script = """
            (function() {
              if (!document.body) return 0;
              var bodyRect = document.body.getBoundingClientRect();
              var maxBottom = Math.max(bodyRect.bottom, document.body.scrollHeight);
              var children = document.body.children;
              for (var i = 0; i < children.length; i++) {
                var r = children[i].getBoundingClientRect();
                if (r.bottom > maxBottom) maxBottom = r.bottom;
              }
              return Math.ceil(maxBottom) + 6;
            })();
            """
            do {
                let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
                if let num = value as? NSNumber {
                    let h = CGFloat(num.doubleValue)
                    return h.isFinite && h > 0 ? h : nil
                }
            } catch {
                // Fall back to UIScrollView.contentSize when WebContent is still initializing.
            }
            let scrollHeight = webView.scrollView.contentSize.height
            return scrollHeight.isFinite && scrollHeight > 0 ? scrollHeight : nil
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

            return ClosureCIDBlobProvider { contentID in
                let normalized = CIDURLUtility.normalizeContentID(contentID).lowercased()
                guard let part = partLookup[normalized] else {
                    return nil
                }

                // 1. Instant hit from local AttachmentDiskCache.
                if let cachedURL = cache.url(forBlobId: part.blobId),
                   let data = try? Data(contentsOf: cachedURL, options: [.mappedIfSafe]) {
                    return CIDBlob(data: data, mimeType: part.type)
                }

                // 2. On-demand download via SyncEngine (stores in AttachmentDiskCache automatically).
                guard let engine else { return nil }
                let downloadedURL = try await engine.downloadAttachment(
                    blobId: part.blobId,
                    filename: part.name ?? "inline-\(part.blobId)",
                    contentType: part.type
                )
                let data = try Data(contentsOf: downloadedURL, options: [.mappedIfSafe])
                return CIDBlob(data: data, mimeType: part.type)
            }
        }
    }
}
