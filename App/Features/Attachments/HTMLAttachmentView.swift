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
internal struct SandboxedHTMLWebView: UIViewRepresentable {
    let html: String
    let webViewPool: WebViewPool
    let cidProvider: (any CIDBlobProvider)?
    let forceLightCanvas: Bool
    let onLinkActivated: @MainActor (URL) -> Void
    var onRenderFailed: (@MainActor (String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(webViewPool: webViewPool)
    }

    func makeUIView(context: Context) -> WKWebView {
        let pooled = context.coordinator.acquire(
            cidProvider: cidProvider,
            onLinkActivated: onLinkActivated,
            onRenderFailed: onRenderFailed
        )
        applyCanvasStyle(to: pooled.webView)
        context.coordinator.loadIfNeeded(html: html)
        return pooled.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.updateCallbacks(
            cidProvider: cidProvider,
            onLinkActivated: onLinkActivated,
            onRenderFailed: onRenderFailed
        )
        applyCanvasStyle(to: uiView)
        context.coordinator.loadIfNeeded(html: html)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.release()
    }

    private func applyCanvasStyle(to webView: WKWebView) {
        if forceLightCanvas {
            webView.overrideUserInterfaceStyle = .light
            webView.backgroundColor = .white
            webView.scrollView.backgroundColor = .white
        } else {
            webView.overrideUserInterfaceStyle = .unspecified
            webView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
            webView.scrollView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        }
    }

    @MainActor
    final class Coordinator {
        private static let maxTerminationRetries = 2

        private let webViewPool: WebViewPool
        private var pooled: PooledWebView?
        private var lastLoadedHTML: String?
        private var lastCIDProviderObject: AnyObject?
        private var hadCIDProvider: Bool = false
        private var onRenderFailed: (@MainActor (String) -> Void)?
        private var terminationRetryCount: Int = 0
        private var reloadRetryTask: Task<Void, Never>?

        init(webViewPool: WebViewPool) {
            self.webViewPool = webViewPool
        }

        func acquire(
            cidProvider: (any CIDBlobProvider)?,
            onLinkActivated: @escaping @MainActor (URL) -> Void,
            onRenderFailed: (@MainActor (String) -> Void)?
        ) -> PooledWebView {
            self.onRenderFailed = onRenderFailed
            if let existing = pooled {
                return existing
            }
            let acquired = webViewPool.acquire(
                cidProvider: cidProvider,
                onProcessTerminated: { [weak self] terminated in
                    self?.handleWebContentTermination(for: terminated)
                }
            )
            acquired.onLinkActivated = onLinkActivated
            acquired.onContentRuleListError = { [weak self] _ in
                self?.onRenderFailed?("This document couldn’t be displayed because content security rules failed to load.")
            }
            acquired.webView.scrollView.isScrollEnabled = true
            self.pooled = acquired
            recordProviderIdentity(cidProvider)
            return acquired
        }

        func updateCallbacks(
            cidProvider: (any CIDBlobProvider)?,
            onLinkActivated: @escaping @MainActor (URL) -> Void,
            onRenderFailed: (@MainActor (String) -> Void)?
        ) {
            self.onRenderFailed = onRenderFailed
            pooled?.onLinkActivated = onLinkActivated
            pooled?.onContentRuleListError = { [weak self] _ in
                self?.onRenderFailed?("This document couldn’t be displayed because content security rules failed to load.")
            }

            // Only replace CID provider when provider identity actually changes so SwiftUI state
            // updates (light mode, popovers, recipient expansion) never cancel in-flight inline-image loads.
            if providerIdentityChanged(cidProvider) {
                recordProviderIdentity(cidProvider)
                pooled?.cidSchemeHandler.setProvider(cidProvider)
            }
        }

        func loadIfNeeded(html: String) {
            guard lastLoadedHTML != html else { return }
            reloadRetryTask?.cancel()
            reloadRetryTask = nil
            lastLoadedHTML = html
            terminationRetryCount = 0
            pooled?.loadSanitizedHTML(html)
        }

        func release() {
            reloadRetryTask?.cancel()
            reloadRetryTask = nil
            guard let pooled else { return }
            self.pooled = nil
            self.lastLoadedHTML = nil
            self.lastCIDProviderObject = nil
            self.hadCIDProvider = false
            self.terminationRetryCount = 0
            webViewPool.release(pooled)
        }

        private func handleWebContentTermination(for terminated: PooledWebView) {
            guard let html = lastLoadedHTML else { return }
            guard terminationRetryCount < Self.maxTerminationRetries else {
                reloadRetryTask?.cancel()
                reloadRetryTask = nil
                onRenderFailed?("This document couldn’t be displayed because the renderer stopped repeatedly.")
                return
            }
            terminationRetryCount += 1
            let delayMs = terminationRetryCount == 1 ? 250 : 750
            reloadRetryTask?.cancel()
            reloadRetryTask = Task { @MainActor [weak self, weak terminated] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, let terminated, self.lastLoadedHTML == html else { return }
                terminated.loadSanitizedHTML(html)
            }
        }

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
