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

    func makeCoordinator() -> Coordinator {
        Coordinator(webViewPool: webViewPool)
    }

    func makeUIView(context: Context) -> WKWebView {
        let pooled = context.coordinator.acquire(
            cidProvider: cidProvider,
            onLinkActivated: onLinkActivated
        )
        applyCanvasStyle(to: pooled.webView)
        context.coordinator.loadIfNeeded(html: html)
        return pooled.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.updateCallbacks(
            cidProvider: cidProvider,
            onLinkActivated: onLinkActivated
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
        private let webViewPool: WebViewPool
        private var pooled: PooledWebView?
        private var lastLoadedHTML: String?

        init(webViewPool: WebViewPool) {
            self.webViewPool = webViewPool
        }

        func acquire(
            cidProvider: (any CIDBlobProvider)?,
            onLinkActivated: @escaping @MainActor (URL) -> Void
        ) -> PooledWebView {
            if let existing = pooled {
                return existing
            }
            let acquired = webViewPool.acquire(
                cidProvider: cidProvider,
                onProcessTerminated: { [weak self] terminated in
                    guard let self, let html = self.lastLoadedHTML else { return }
                    terminated.loadSanitizedHTML(html)
                }
            )
            acquired.onLinkActivated = onLinkActivated
            acquired.webView.scrollView.isScrollEnabled = true
            self.pooled = acquired
            return acquired
        }

        func updateCallbacks(
            cidProvider: (any CIDBlobProvider)?,
            onLinkActivated: @escaping @MainActor (URL) -> Void
        ) {
            pooled?.onLinkActivated = onLinkActivated
            if let cidProvider {
                pooled?.cidSchemeHandler.setProvider(cidProvider)
            }
        }

        func loadIfNeeded(html: String) {
            guard lastLoadedHTML != html else { return }
            lastLoadedHTML = html
            pooled?.loadSanitizedHTML(html)
        }

        func release() {
            guard let pooled else { return }
            self.pooled = nil
            self.lastLoadedHTML = nil
            webViewPool.release(pooled)
        }
    }
}

/// Sandboxed HTML attachment viewer for `.html` / `.htm` files.
///
/// Security guard: HTML attachments NEVER go to `QLPreviewController`. They are sanitized through
/// `HTMLRenderingPipeline` with `loadRemoteImages: false` and displayed inside a JavaScript-off
/// sandboxed `WKWebView`.
public struct HTMLAttachmentView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String

    @State private var rawHTML: String?
    @State private var loadError: String?
    @State private var forceLightMode: Bool = false

    public init(fileURL: URL, filename: String) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
    }

    private var renderedHTML: RenderedEmailHTML? {
        guard let rawHTML else { return nil }
        let pipeline = HTMLRenderingPipeline(imageProxyRewriter: nil)
        return pipeline.render(
            rawHTML,
            options: HTMLRenderOptions(
                isDarkMode: colorScheme == .dark,
                forceLightMode: forceLightMode,
                loadRemoteImages: false,
                injectViewportMeta: true
            )
        )
    }

    public var body: some View {
        let rendered = renderedHTML

        NavigationStack {
            VStack(spacing: 0) {
                sandboxNoticeBar(rendered: rendered)

                if let rendered {
                    SandboxedHTMLWebView(
                        html: rendered.html,
                        webViewPool: environment.webViewPool,
                        cidProvider: nil,
                        forceLightCanvas: forceLightMode,
                        onLinkActivated: { url in
                            if url.scheme?.lowercased() == "mailto" {
                                dismiss()
                                _ = router.handleURL(url)
                            } else {
                                UIApplication.shared.open(url)
                            }
                        }
                    )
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
                    if colorScheme == .dark, rendered != nil {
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
        }
        .task(id: fileURL) {
            await loadHTMLFile()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("htmlViewer.root")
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

    private func loadHTMLFile() async {
        let url = fileURL
        do {
            let decoded = try await Task.detached(priority: .userInitiated) { () throws -> String in
                let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                if let utf8 = String(data: data, encoding: .utf8) {
                    return utf8
                }
                if let latin1 = String(data: data, encoding: .isoLatin1) {
                    return latin1
                }
                return String(decoding: data, as: UTF8.self)
            }.value
            rawHTML = decoded
            loadError = nil
        } catch {
            rawHTML = nil
            loadError = "Couldn’t read “\(filename)”: \(error.localizedDescription)"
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
