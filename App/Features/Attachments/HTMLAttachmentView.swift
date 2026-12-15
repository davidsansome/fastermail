import DesignSystem
import HTMLRendering
import SwiftUI
import UIKit
import WebKit

/// Sandboxed `WKWebView` SwiftUI wrapper backed by Fastermail's `WebViewPool`.
///
/// Enforces:
/// - `allowsContentJavaScript = false`
/// - `WKWebsiteDataStore.nonPersistent()`
/// - Default-deny `WKContentRuleList`
/// - Dedicated `CIDSchemeHandler` for offline `fastermail-cid://` inline images
/// - Automatic reload on WebContent process termination
/// - Optional non-scrolling auto-sizing mode (`dynamicHeight != nil`) for embedding inside a parent
///   `ScrollView` (matching `MessageBodyWebView`'s bounded measurement & `100vh` loop protection)
internal struct SandboxedHTMLWebView: UIViewRepresentable {
    let html: String
    let webViewPool: WebViewPool
    let cidProvider: (any CIDBlobProvider)?
    let forceLightCanvas: Bool
    var dynamicHeight: Binding<CGFloat>? = nil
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
        coordinator.release()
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

        var parent: SandboxedHTMLWebView

        private var pooled: PooledWebView?
        private weak var container: WebViewContainer?
        private var lastLoadedHTML: String?
        private var lastCIDProviderObject: AnyObject?
        private var hadCIDProvider: Bool = false
        private var contentSizeObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private var measureTask: Task<Void, Never>?
        private var reloadRetryTask: Task<Void, Never>?
        private var totalMeasurementCount: Int = 0
        private var consecutiveRapidGrowths: Int = 0
        private var lastGrowthDelta: CGFloat = 0
        private var lastHeightIncreaseTime: ContinuousClock.Instant?
        private var feedbackLoopLocked: Bool = false
        private var terminationRetryCount: Int = 0

        init(parent: SandboxedHTMLWebView) {
            self.parent = parent
        }

        private var isAutoSizing: Bool {
            parent.dynamicHeight != nil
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
            if isAutoSizing {
                container.onWidthChanged = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let container = self.container else { return }
                        self.resetMeasurementTracking()
                        self.syncContentIfNeeded(in: container)
                        self.scheduleHeightMeasurement(debounceMs: 40, includeFollowUp: true)
                    }
                }
            }

            let acquired = parent.webViewPool.acquire(
                cidProvider: parent.cidProvider,
                onProcessTerminated: { [weak self] terminated in
                    self?.handleWebContentTermination(for: terminated)
                }
            )
            acquired.onLinkActivated = { [weak self] url in
                self?.parent.onLinkActivated(url)
            }
            acquired.onContentRuleListError = { [weak self] _ in
                self?.parent.onRenderFailed?(
                    "This document couldn’t be displayed because content security rules failed to load."
                )
            }

            let webView = acquired.webView
            configureScrollBehavior(for: webView)
            applyCanvasStyle(to: webView)

            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(webView)
            container.hostedWebView = webView

            self.pooled = acquired
            recordProviderIdentity(parent.cidProvider)

            if isAutoSizing {
                observeWebView(webView)
            }
            syncContentIfNeeded(in: container)
        }

        func syncContentIfNeeded(in container: WebViewContainer) {
            guard let pooled else { return }

            pooled.onLinkActivated = { [weak self] url in
                self?.parent.onLinkActivated(url)
            }
            pooled.onContentRuleListError = { [weak self] _ in
                self?.parent.onRenderFailed?(
                    "This document couldn’t be displayed because content security rules failed to load."
                )
            }

            // Only replace CID provider when provider identity actually changes so SwiftUI state
            // updates (dynamic height, light mode, popovers, recipient expansion) never cancel
            // in-flight inline-image loads.
            if providerIdentityChanged(parent.cidProvider) {
                recordProviderIdentity(parent.cidProvider)
                pooled.cidSchemeHandler.setProvider(parent.cidProvider)
            }

            configureScrollBehavior(for: pooled.webView)
            applyCanvasStyle(to: pooled.webView)

            if lastLoadedHTML != parent.html {
                if isAutoSizing {
                    // Defer loading until the container has a valid non-zero width so WebKit lays out
                    // at the real viewport width instead of wrapping into a 0px-wide column first.
                    guard container.bounds.width > 1 else { return }
                }
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                lastLoadedHTML = parent.html
                resetMeasurementTracking()
                terminationRetryCount = 0
                pooled.loadSanitizedHTML(parent.html)
                if isAutoSizing {
                    scheduleHeightMeasurement(debounceMs: 40, includeFollowUp: true)
                }
            }
        }

        func release() {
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
            lastCIDProviderObject = nil
            hadCIDProvider = false
            resetMeasurementTracking()
            terminationRetryCount = 0
        }

        private func configureScrollBehavior(for webView: WKWebView) {
            let scrollView = webView.scrollView
            if isAutoSizing {
                if scrollView.isScrollEnabled {
                    scrollView.isScrollEnabled = false
                }
                scrollView.bounces = false
                scrollView.showsVerticalScrollIndicator = false
                scrollView.showsHorizontalScrollIndicator = false
                scrollView.contentInsetAdjustmentBehavior = .never
            } else {
                if !scrollView.isScrollEnabled {
                    scrollView.isScrollEnabled = true
                }
                scrollView.bounces = true
                scrollView.showsVerticalScrollIndicator = true
                scrollView.showsHorizontalScrollIndicator = true
                scrollView.contentInsetAdjustmentBehavior = .automatic
            }
        }

        private func applyCanvasStyle(to webView: WKWebView) {
            if parent.forceLightCanvas {
                webView.overrideUserInterfaceStyle = .light
                webView.backgroundColor = .white
                webView.scrollView.backgroundColor = .white
            } else {
                webView.overrideUserInterfaceStyle = .unspecified
                webView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
                webView.scrollView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
            }
        }

        private func handleWebContentTermination(for terminated: PooledWebView) {
            guard let html = lastLoadedHTML else { return }
            guard terminationRetryCount < Self.maxTerminationRetries else {
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                parent.onRenderFailed?(
                    "This document couldn’t be displayed because the renderer stopped repeatedly."
                )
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
                if self.isAutoSizing {
                    self.scheduleHeightMeasurement(debounceMs: 50, includeFollowUp: true)
                }
            }
        }

        // MARK: - Dynamic Height Measurement (Auto-Sizing Mode)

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
                    self?.scheduleHeightMeasurement(debounceMs: 50, includeFollowUp: true)
                }
            }
        }

        private func handleObservedContentHeight(_ observedHeight: CGFloat) {
            guard isAutoSizing, let binding = parent.dynamicHeight else { return }
            guard observedHeight.isFinite, observedHeight > 1 else { return }
            guard !feedbackLoopLocked else { return }
            guard totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }
            let clampedObserved = clampHeight(observedHeight)
            guard abs(clampedObserved - binding.wrappedValue) > 2 else { return }
            // Debounce KVO bursts so late-loading CID images resize smoothly without excessive passes.
            scheduleHeightMeasurement(debounceMs: 110, fallbackHeight: clampedObserved, includeFollowUp: false)
        }

        private func clampHeight(_ raw: CGFloat) -> CGFloat {
            guard raw.isFinite, raw > 0 else { return Self.minDynamicHeight }
            return min(max(Self.minDynamicHeight, ceil(raw)), Self.maxDynamicHeight)
        }

        private func applyDynamicHeight(
            _ height: CGFloat,
            pendingImageCount: Int,
            in webView: WKWebView
        ) {
            guard let binding = parent.dynamicHeight else { return }
            let clamped = clampHeight(height)

            // Keep auto-sized documents non-scrollable so they never trap vertical scrolling.
            if webView.scrollView.isScrollEnabled {
                webView.scrollView.isScrollEnabled = false
            }
            if webView.scrollView.showsVerticalScrollIndicator {
                webView.scrollView.showsVerticalScrollIndicator = false
            }

            let delta = clamped - binding.wrappedValue
            guard abs(delta) > 2 else { return }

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
                        return
                    }
                } else {
                    // Sufficient time elapsed (e.g. late-loading CID image settled): reset loop detector.
                    consecutiveRapidGrowths = 1
                }

                lastGrowthDelta = delta
                lastHeightIncreaseTime = now
            } else {
                consecutiveRapidGrowths = 0
                lastGrowthDelta = 0
                lastHeightIncreaseTime = nil
            }

            binding.wrappedValue = clamped
        }

        private func scheduleHeightMeasurement(
            debounceMs: Int = 40,
            fallbackHeight: CGFloat? = nil,
            includeFollowUp: Bool = false
        ) {
            guard isAutoSizing, let container, container.bounds.width > 1 else { return }
            guard !feedbackLoopLocked else { return }
            guard totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }
            measureTask?.cancel()
            measureTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(debounceMs))
                guard !Task.isCancelled, let self, let webView = self.pooled?.webView else { return }
                guard webView.bounds.width > 1,
                      !self.feedbackLoopLocked,
                      self.totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }

                self.totalMeasurementCount += 1
                let measurement = await self.measureExactDocumentHeight(in: webView)
                let resolved = measurement?.height ?? fallbackHeight ?? webView.scrollView.contentSize.height
                let pendingImages = measurement?.pendingImages ?? 0
                self.applyDynamicHeight(resolved, pendingImageCount: pendingImages, in: webView)

                guard includeFollowUp,
                      !self.feedbackLoopLocked,
                      self.totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }

                // Bounded follow-up pass after initial CID images finish decoding.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let webViewAgain = self.pooled?.webView else { return }
                guard !self.feedbackLoopLocked,
                      self.totalMeasurementCount < Self.maxTotalMeasurementsPerLoad else { return }
                self.totalMeasurementCount += 1
                if let settled = await self.measureExactDocumentHeight(in: webViewAgain) {
                    self.applyDynamicHeight(settled.height, pendingImageCount: settled.pendingImages, in: webViewAgain)
                }
            }
        }

        private struct DocumentMeasurement {
            let height: CGFloat
            let pendingImages: Int
        }

        /// Evaluates a read-only layout measurement in `.defaultClient` (isolated from page JS & CSP)
        /// using `documentElement.scrollHeight` and `body.scrollHeight` plus pending image count
        /// so late-loading inline images resize smoothly while `100vh` feedback loops are halted.
        private func measureExactDocumentHeight(in webView: WKWebView) async -> DocumentMeasurement? {
            let maxLimit = Int(Self.maxDynamicHeight)
            let script = """
            (function() {
              if (!document.body) return [0, 0];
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
            do {
                let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
                if let array = value as? [NSNumber], array.count >= 2 {
                    let h = CGFloat(array[0].doubleValue)
                    let pending = max(0, array[1].intValue)
                    if h.isFinite && h > 0 {
                        return DocumentMeasurement(height: min(h, Self.maxDynamicHeight), pendingImages: pending)
                    }
                } else if let num = value as? NSNumber {
                    let h = CGFloat(num.doubleValue)
                    if h.isFinite && h > 0 {
                        return DocumentMeasurement(height: min(h, Self.maxDynamicHeight), pendingImages: 0)
                    }
                }
            } catch {
                // Fall back to UIScrollView.contentSize when WebContent is still initializing.
            }
            let scrollHeight = webView.scrollView.contentSize.height
            guard scrollHeight.isFinite && scrollHeight > 0 else { return nil }
            return DocumentMeasurement(height: min(scrollHeight, Self.maxDynamicHeight), pendingImages: 0)
        }

        // MARK: - CID Provider Identity Tracking

        private func recordProviderIdentity(_ provider: (any CIDBlobProvider)?) {
            if let provider {
                hadCIDProvider = true
                if type(of: provider) is AnyClass {
                    lastCIDProviderObject = provider as AnyObject
                } else {
                    lastCIDProviderObject = nil
                }
            } else {
                hadCIDProvider = false
                lastCIDProviderObject = nil
            }
        }

        private func providerIdentityChanged(_ provider: (any CIDBlobProvider)?) -> Bool {
            switch (hadCIDProvider, provider) {
            case (false, nil):
                return false
            case (true, nil), (false, .some):
                return true
            case (true, .some(let incoming)):
                if let previousObj = lastCIDProviderObject,
                   type(of: incoming) is AnyClass {
                    return previousObj !== (incoming as AnyObject)
                }
                return true
            }
        }
    }
}

/// Sandboxed HTML attachment viewer for `.html` / `.htm` files.
///
/// Security guard: HTML attachments NEVER go to `QLPreviewController`. They are sanitized off the
/// main actor through `HTMLRenderingPipeline` (with a 5 MB input cap and `loadRemoteImages: false`),
/// displayed inside a JavaScript-off sandboxed `WKWebView`, and all tapped links are routed through
/// `LinkPhishingInspector`.
public struct HTMLAttachmentView: View {
    private static let maxHTMLInputBytes: Int64 = 5 * 1024 * 1024

    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String

    @State private var renderedHTML: RenderedEmailHTML?
    @State private var anchorTexts: [String: [String]] = [:]
    @State private var loadError: String?
    @State private var renderFailureMessage: String?
    @State private var forceLightMode: Bool = false
    @State private var suspiciousLinkWarning: SuspiciousLinkWarning?
    @State private var webViewReloadGeneration: Int = 0

    public init(fileURL: URL, filename: String) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
    }

    private struct RenderTaskKey: Equatable {
        let fileURL: URL
        let isDarkMode: Bool
        let forceLightMode: Bool
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sandboxNoticeBar(rendered: renderedHTML)

                if let renderFailureMessage {
                    EmptyMailboxView(
                        systemImage: "exclamationmark.triangle",
                        title: "Unable to Display HTML",
                        message: renderFailureMessage,
                        actionTitle: "Reload",
                        accessibilityIdentifier: "htmlViewer.renderError",
                        onAction: {
                            self.renderFailureMessage = nil
                            self.webViewReloadGeneration += 1
                        }
                    )
                } else if let rendered = renderedHTML {
                    SandboxedHTMLWebView(
                        html: rendered.html,
                        webViewPool: environment.webViewPool,
                        cidProvider: nil,
                        forceLightCanvas: forceLightMode,
                        onLinkActivated: { url in
                            handleLinkTap(url)
                        },
                        onRenderFailed: { message in
                            renderFailureMessage = message
                        }
                    )
                    .id(webViewReloadGeneration)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("htmlViewer.webView")
                } else if let loadError {
                    EmptyMailboxView(
                        systemImage: "doc.text.magnifyingglass",
                        title: "Unable to Open HTML",
                        message: loadError,
                        accessibilityIdentifier: "htmlViewer.error"
                    )
                } else {
                    ProgressView("Sanitizing HTML…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ThemePalette.backgroundPrimary)
                }
            }
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle(filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("attachmentViewer.doneButton")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if colorScheme == .dark, renderedHTML != nil {
                        Button {
                            forceLightMode.toggle()
                        } label: {
                            Image(systemName: forceLightMode ? "moon.fill" : "sun.max.fill")
                        }
                        .accessibilityLabel(forceLightMode ? "Use Dark Mode" : "View in Light Mode")
                        .accessibilityIdentifier("htmlViewer.lightModeToggle")
                    }

                    ShareLink(item: fileURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share \(filename)")
                    .accessibilityIdentifier("htmlViewer.shareButton")
                }
            }
            .alert(
                "Check Link Destination",
                isPresented: Binding(
                    get: { suspiciousLinkWarning != nil },
                    set: { if !$0 { suspiciousLinkWarning = nil } }
                )
            ) {
                Button("Open in Safari", role: .destructive) {
                    if let url = suspiciousLinkWarning?.destinationURL {
                        UIApplication.shared.open(url)
                    }
                    suspiciousLinkWarning = nil
                }
                .accessibilityIdentifier("htmlViewer.phishingAlert.openAnyway")

                Button("Cancel", role: .cancel) {
                    suspiciousLinkWarning = nil
                }
                .accessibilityIdentifier("htmlViewer.phishingAlert.cancel")
            } message: {
                if let warning = suspiciousLinkWarning {
                    Text("\(warning.reason)\n\nFull URL:\n\(warning.destinationURL.absoluteString)")
                }
            }
        }
        .task(id: RenderTaskKey(fileURL: fileURL, isDarkMode: colorScheme == .dark, forceLightMode: forceLightMode)) {
            await loadAndRenderHTMLOffMainActor()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("htmlViewer.root")
    }

    private func handleLinkTap(_ url: URL) {
        guard let scheme = url.scheme?.lowercased() else { return }
        if scheme == "mailto" {
            dismiss()
            _ = router.handleURL(url)
            return
        }
        if scheme == "tel" {
            UIApplication.shared.open(url)
            return
        }
        if scheme == "http" || scheme == "https" {
            if let warning = LinkPhishingInspector.inspect(url: url, anchorTextMap: anchorTexts) {
                suspiciousLinkWarning = warning
            } else {
                UIApplication.shared.open(url)
            }
        }
    }

    private func sandboxNoticeBar(rendered: RenderedEmailHTML?) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "lock.shield")
                .font(Typography.trackerPill)
                .foregroundStyle(ThemePalette.textSecondary)
                .accessibilityHidden(true)

            Text("Sandboxed HTML • Scripts & remote loads disabled")
                .font(Typography.trackerPill)
                .foregroundStyle(ThemePalette.textSecondary)
                .lineLimit(1)

            Spacer(minLength: DesignMetrics.spacingXS)

            if let rendered, rendered.blockedTrackerCount > 0 {
                TrackerBlockedPillView(
                    blockedCount: rendered.blockedTrackerCount,
                    accessibilityIdentifier: "htmlViewer.trackerPill"
                )
            }
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.vertical, DesignMetrics.spacingSM)
        .background(ThemePalette.backgroundElevated)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityIdentifier("htmlViewer.sandboxBanner")
    }

    private func loadAndRenderHTMLOffMainActor() async {
        let url = fileURL
        let isDark = colorScheme == .dark
        let forceLight = forceLightMode
        let maxBytes = Self.maxHTMLInputBytes

        do {
            let outcome = try await Task.detached(priority: .userInitiated) { () throws -> (RenderedEmailHTML, [String: [String]]) in
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                if let fileSize = (attrs[.size] as? NSNumber)?.int64Value, fileSize > maxBytes {
                    throw HTMLAttachmentError.fileTooLarge(limitBytes: maxBytes)
                }
                let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                if Int64(data.count) > maxBytes {
                    throw HTMLAttachmentError.fileTooLarge(limitBytes: maxBytes)
                }
                let raw: String
                if let utf8 = String(data: data, encoding: .utf8) {
                    raw = utf8
                } else if let latin1 = String(data: data, encoding: .isoLatin1) {
                    raw = latin1
                } else {
                    raw = String(decoding: data, as: UTF8.self)
                }

                let pipeline = HTMLRenderingPipeline(imageProxyRewriter: nil)
                let rendered = pipeline.render(
                    raw,
                    options: HTMLRenderOptions(
                        isDarkMode: isDark,
                        forceLightMode: forceLight,
                        loadRemoteImages: false,
                        injectViewportMeta: true
                    )
                )
                let anchors = LinkPhishingInspector.extractAnchorTexts(from: rendered.html)
                return (rendered, anchors)
            }.value

            guard !Task.isCancelled else { return }
            renderedHTML = outcome.0
            anchorTexts = outcome.1
            loadError = nil
            renderFailureMessage = nil
        } catch is CancellationError {
            return
        } catch let err as HTMLAttachmentError {
            renderedHTML = nil
            anchorTexts = [:]
            loadError = err.localizedDescription
        } catch {
            renderedHTML = nil
            anchorTexts = [:]
            loadError = "Couldn’t read “\(filename)”: \(error.localizedDescription)"
        }
    }
}

private enum HTMLAttachmentError: LocalizedError {
    case fileTooLarge(limitBytes: Int64)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let limitBytes):
            let mb = limitBytes / (1024 * 1024)
            return "This HTML attachment exceeds the \(mb) MB safety limit for inline rendering. Use Share to export it."
        }
    }
}

/// Safe blocked/metadata notice for `.svg` attachments.
///
/// Security guard: `.svg` files can contain embedded `<script>`, `<foreignObject>`, and external
/// resource references and MUST NEVER be passed to QuickLook or WebKit for inline rendering.
public struct BlockedSVGAttachmentView: View {
    @Environment(\.dismiss) private var dismiss

    public let filename: String
    public let mimeType: String
    public let fileSize: Int64
    public let fileURL: URL?

    public init(filename: String, mimeType: String, fileSize: Int64, fileURL: URL?) {
        self.filename = AttachmentChipView.sanitizedFilename(filename)
        self.mimeType = mimeType
        self.fileSize = fileSize
        self.fileURL = fileURL
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: DesignMetrics.spacingLG) {
                Spacer(minLength: DesignMetrics.spacingLG)

                ZStack {
                    Circle()
                        .fill(ThemePalette.warning.opacity(0.14))
                        .frame(width: 72, height: 72)

                    Image(systemName: "shield.lefthalf.filled.slash")
                        .font(.title.weight(.semibold))
                        .foregroundStyle(ThemePalette.warning)
                }
                .accessibilityHidden(true)

                VStack(spacing: DesignMetrics.spacingSM) {
                    Text("SVG Preview Blocked for Security")
                        .font(Typography.emptyStateTitle)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .multilineTextAlignment(.center)

                    Text("SVG files can contain embedded scripts or external references, so Fastermail does not render them inline or in QuickLook.")
                        .font(Typography.emptyStateBody)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }

                VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                    metadataRow(label: "File", value: filename)
                    metadataRow(label: "Type", value: mimeType.isEmpty ? "image/svg+xml" : mimeType)
                    metadataRow(label: "Size", value: AttachmentChipView.formatByteCount(fileSize))
                }
                .padding(DesignMetrics.spacingLG)
                .frame(maxWidth: 340, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .fill(ThemePalette.backgroundElevated)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                )

                if let fileURL {
                    ShareLink(item: fileURL) {
                        Label("Export File…", systemImage: "square.and.arrow.up")
                            .font(Typography.buttonLabel)
                            .foregroundStyle(ThemePalette.onAccent)
                            .padding(.horizontal, DesignMetrics.spacingXL)
                            .frame(minHeight: DesignMetrics.minimumTapTarget)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(ThemePalette.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("svgBlockedViewer.exportButton")
                }

                Spacer(minLength: DesignMetrics.spacingLG)
            }
            .padding(DesignMetrics.spacingXL)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle(filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("attachmentViewer.doneButton")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("svgBlockedViewer.root")
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignMetrics.spacingMD) {
            Text(label)
                .font(Typography.messageHeaderLabel)
                .foregroundStyle(ThemePalette.textTertiary)
                .frame(width: 44, alignment: .leading)
            Text(value)
                .font(Typography.messageHeaderValue)
                .foregroundStyle(ThemePalette.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }
}
