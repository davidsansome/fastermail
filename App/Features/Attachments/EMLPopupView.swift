import DesignSystem
import HTMLRendering
import MIMEParser
import SwiftUI
import UIKit

/// Native offline `.eml` (`message/rfc822`) popup email viewer.
///
/// Renders parsed headers, an "Attached Email (.eml)" badge, tracker-blocking pill, Dark Mode
/// "View in Light Mode" toggle, sandboxed `WKWebView` with offline `CIDSchemeHandler` inline
/// images (`fastermail-cid://`), and an embedded attachments strip that opens nested `.pdf`,
/// Office, image, or recursive `.eml` attachments in a nested `AttachmentViewerSheet`.
public struct EMLPopupView: View {
    private static let maxBodyInputBytes: Int = 5 * 1024 * 1024

    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    public let parsedEmail: ParsedEmail
    public let filename: String
    public let fileURL: URL?

    @State private var forceLightMode: Bool = false
    @State private var showAllRecipients: Bool = false
    @State private var showTrackerDetails: Bool = false
    @State private var nestedAttachment: AttachmentPresentation?
    @State private var attachmentOpenError: String?
    @State private var tempStore = ScopedTempAttachmentStore()
    @State private var cidProvider: InMemoryCIDBlobProvider
    @State private var renderedBody: RenderedEmailHTML?
    @State private var anchorTexts: [String: [String]] = [:]
    @State private var isRenderingBody: Bool = false
    @State private var bodyLoadError: String?
    @State private var renderFailureMessage: String?
    @State private var suspiciousLinkWarning: SuspiciousLinkWarning?
    @State private var webViewReloadGeneration: Int = 0
    @State private var bodyWebViewHeight: CGFloat = 88

    public init(parsedEmail: ParsedEmail, filename: String, fileURL: URL? = nil) {
        self.parsedEmail = parsedEmail
        self.filename = AttachmentChipView.sanitizedFilename(filename)
        self.fileURL = fileURL
        _cidProvider = State(initialValue: Self.makeCIDProvider(from: parsedEmail))
    }

    private struct RenderTaskKey: Equatable {
        let isDarkMode: Bool
        let forceLightMode: Bool
        let htmlByteCount: Int
        let textByteCount: Int
        let filename: String
    }

    private var renderTaskKey: RenderTaskKey {
        RenderTaskKey(
            isDarkMode: colorScheme == .dark,
            forceLightMode: forceLightMode,
            htmlByteCount: parsedEmail.htmlBody?.utf8.count ?? 0,
            textByteCount: parsedEmail.textBody?.utf8.count ?? 0,
            filename: filename
        )
    }

    private var displaySubject: String {
        let trimmed = parsedEmail.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "(No Subject)" : trimmed
    }

    private var formattedDate: String? {
        if let date = parsedEmail.date {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        let raw = parsedEmail.rawDate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    private var hasRenderableBody: Bool {
        let html = parsedEmail.htmlBody?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = parsedEmail.textBody?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !html.isEmpty || !text.isEmpty
    }

    public var body: some View {
        let rendered = renderedBody

        NavigationStack {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    headerCard(rendered: rendered)

                    if !parsedEmail.attachments.isEmpty {
                        embeddedAttachmentsStrip
                    }

                    bodySection(rendered: rendered)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(ThemePalette.backgroundPrimary)
            .accessibilityIdentifier("emlViewer.scrollView")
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
                        .accessibilityIdentifier("emlViewer.toolbarLightModeButton")
                    }

                    if let fileURL {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Share \(filename)")
                        .accessibilityIdentifier("emlViewer.shareButton")
                    }
                }
            }
            .sheet(item: $nestedAttachment) { nested in
                AttachmentViewerSheet(attachment: nested)
            }
            .popover(isPresented: $showTrackerDetails) {
                blockedTrackersPopover(domains: rendered?.blockedDomains ?? [])
            }
            .alert(
                "Unable to Open Attachment",
                isPresented: Binding(
                    get: { attachmentOpenError != nil },
                    set: { if !$0 { attachmentOpenError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    attachmentOpenError = nil
                }
            } message: {
                Text(attachmentOpenError ?? "")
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
                .accessibilityIdentifier("emlViewer.phishingAlert.openAnyway")

                Button("Cancel", role: .cancel) {
                    suspiciousLinkWarning = nil
                }
                .accessibilityIdentifier("emlViewer.phishingAlert.cancel")
            } message: {
                if let warning = suspiciousLinkWarning {
                    Text("\(warning.reason)\n\nFull URL:\n\(warning.destinationURL.absoluteString)")
                }
            }
        }
        .task(id: renderTaskKey) {
            await renderBodyOffMainActor()
        }
        .onDisappear {
            tempStore.cleanup()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("emlViewer.root")
    }

    // MARK: - Header Card

    private func headerCard(rendered: RenderedEmailHTML?) -> some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            HStack(spacing: DesignMetrics.spacingSM) {
                emlBadge

                Spacer(minLength: DesignMetrics.spacingXS)

                if let formattedDate {
                    Text(formattedDate)
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.textTertiary)
                        .lineLimit(1)
                        .accessibilityIdentifier("emlViewer.date")
                }
            }

            Text(displaySubject)
                .font(Typography.messageSubject)
                .foregroundStyle(ThemePalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("emlViewer.subject")

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
                if !parsedEmail.from.isEmpty {
                    headerAddressRow(label: "From", addresses: parsedEmail.from, id: "emlViewer.from")
                }
                if !parsedEmail.to.isEmpty {
                    headerAddressRow(label: "To", addresses: parsedEmail.to, id: "emlViewer.to")
                }
                if !parsedEmail.cc.isEmpty {
                    headerAddressRow(label: "Cc", addresses: parsedEmail.cc, id: "emlViewer.cc")
                }
            }

            if shouldShowPrivacyOrAppearanceRow(rendered: rendered) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    if let rendered, rendered.blockedTrackerCount > 0 {
                        TrackerBlockedPillView(
                            blockedCount: rendered.blockedTrackerCount,
                            accessibilityIdentifier: "emlViewer.trackerPill",
                            onTap: {
                                showTrackerDetails = true
                            }
                        )
                    }

                    if colorScheme == .dark, rendered != nil {
                        Button {
                            forceLightMode.toggle()
                        } label: {
                            HStack(spacing: DesignMetrics.spacingXS) {
                                Image(systemName: forceLightMode ? "moon" : "sun.max")
                                    .font(Typography.trackerPill)
                                Text(forceLightMode ? "Use Dark Mode" : "View in Light Mode")
                                    .font(Typography.trackerPill)
                                    .lineLimit(1)
                            }
                            .foregroundStyle(ThemePalette.accent)
                            .padding(.horizontal, DesignMetrics.spacingSM)
                            .padding(.vertical, DesignMetrics.spacingXS)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(ThemePalette.accentSubtle)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("emlViewer.lightModeToggle")
                    }

                    Spacer(minLength: 0)
                }
                .padding(.top, DesignMetrics.spacingXXS)
            }

            if parsedEmail.isTruncated {
                HStack(spacing: DesignMetrics.spacingXS) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(ThemePalette.warning)
                    Text("Some oversized or deeply nested parts in this .eml were truncated for safety.")
                        .font(Typography.messageHeaderValue)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
                .padding(.top, DesignMetrics.spacingXXS)
                .accessibilityIdentifier("emlViewer.truncatedNotice")
            }
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.vertical, DesignMetrics.spacingMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.backgroundElevated)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("emlViewer.headerCard")
    }

    private var emlBadge: some View {
        HStack(spacing: DesignMetrics.spacingXS) {
            Image(systemName: "envelope.badge")
                .font(Typography.labelPill)
                .accessibilityHidden(true)
            Text("Attached Email (.eml)")
                .font(Typography.labelPill)
                .lineLimit(1)
        }
        .foregroundStyle(ThemePalette.Tokens.attachmentEML.color)
        .padding(.horizontal, DesignMetrics.spacingSM)
        .padding(.vertical, DesignMetrics.spacingXS)
        .background(
            Capsule(style: .continuous)
                .fill(ThemePalette.Tokens.attachmentEML.color.opacity(0.14))
        )
        .accessibilityIdentifier("emlViewer.badge")
    }

    private func headerAddressRow(label: String, addresses: [EmailAddress], id: String) -> some View {
        let joined = addresses.map(\.displayString).joined(separator: ", ")
        return HStack(alignment: .firstTextBaseline, spacing: DesignMetrics.spacingSM) {
            Text(label)
                .font(Typography.messageHeaderLabel)
                .foregroundStyle(ThemePalette.textTertiary)
                .frame(width: 34, alignment: .leading)

            Text(joined)
                .font(label == "From" ? Typography.messageHeaderTitle : Typography.messageHeaderValue)
                .foregroundStyle(label == "From" ? ThemePalette.textPrimary : ThemePalette.textSecondary)
                .lineLimit(showAllRecipients ? nil : 2)
                .textSelection(.enabled)
        }
        .onTapGesture {
            if addresses.count > 1 {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showAllRecipients.toggle()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func shouldShowPrivacyOrAppearanceRow(rendered: RenderedEmailHTML?) -> Bool {
        let hasTrackers = (rendered?.blockedTrackerCount ?? 0) > 0
        let hasDarkToggle = colorScheme == .dark && rendered != nil
        return hasTrackers || hasDarkToggle
    }

    // MARK: - Embedded Attachments Strip

    private var embeddedAttachmentsStrip: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            HStack(spacing: DesignMetrics.spacingXS) {
                Image(systemName: "paperclip")
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .accessibilityHidden(true)
                Text(
                    parsedEmail.attachments.count == 1
                        ? "1 Embedded Attachment"
                        : "\(parsedEmail.attachments.count) Embedded Attachments"
                )
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textSecondary)
            }
            .padding(.horizontal, DesignMetrics.spacingLG)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    ForEach(Array(parsedEmail.attachments.enumerated()), id: \.offset) { index, item in
                        let safeName = AttachmentChipView.sanitizedFilename(item.filename)
                        AttachmentChipView(
                            filename: safeName,
                            byteCount: Int64(item.size),
                            mimeType: item.mimeType,
                            downloadState: .downloaded,
                            accessibilityIdentifier: "emlViewer.attachment.\(safeName)",
                            onTap: {
                                openEmbeddedAttachment(item, at: index)
                            }
                        )
                    }
                }
                .padding(.horizontal, DesignMetrics.spacingLG)
            }
        }
        .padding(.vertical, DesignMetrics.spacingMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.backgroundPrimary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("emlViewer.attachmentsStrip")
    }

    // MARK: - Sandboxed Body WebView

    @ViewBuilder
    private func bodySection(rendered: RenderedEmailHTML?) -> some View {
        if let renderFailureMessage {
            EmptyMailboxView(
                systemImage: "exclamationmark.triangle",
                title: "Unable to Display Email",
                message: renderFailureMessage,
                actionTitle: "Reload",
                accessibilityIdentifier: "emlViewer.renderError",
                onAction: {
                    self.renderFailureMessage = nil
                    self.bodyWebViewHeight = 88
                    self.webViewReloadGeneration += 1
                }
            )
            .frame(maxWidth: .infinity, minHeight: 240)
        } else if let bodyLoadError {
            EmptyMailboxView(
                systemImage: "doc.text.magnifyingglass",
                title: "Message Body Too Large",
                message: bodyLoadError,
                accessibilityIdentifier: "emlViewer.bodyTooLarge"
            )
            .frame(maxWidth: .infinity, minHeight: 240)
        } else if let rendered {
            SandboxedHTMLWebView(
                html: rendered.html,
                webViewPool: environment.webViewPool,
                cidProvider: cidProvider,
                forceLightCanvas: forceLightMode,
                dynamicHeight: $bodyWebViewHeight,
                onLinkActivated: { url in
                    handleActivatedLink(url)
                },
                onRenderFailed: { message in
                    renderFailureMessage = message
                }
            )
            .id(webViewReloadGeneration)
            .frame(maxWidth: .infinity)
            .frame(height: bodyWebViewHeight)
            .accessibilityIdentifier("emlViewer.bodyWebView")
        } else if isRenderingBody {
            ProgressView("Preparing message…")
                .frame(maxWidth: .infinity, minHeight: 240)
                .background(ThemePalette.backgroundPrimary)
        } else {
            EmptyMailboxView(
                systemImage: "doc.text",
                title: "Empty Message Body",
                message: "This attached email has no text or HTML content.",
                accessibilityIdentifier: "emlViewer.emptyBody"
            )
            .frame(maxWidth: .infinity, minHeight: 240)
        }
    }

    private func blockedTrackersPopover(domains: [String]) -> some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            Text("Blocked Trackers")
                .font(Typography.emptyStateTitle)
                .foregroundStyle(ThemePalette.textPrimary)

            if domains.isEmpty {
                Text("Tracking pixels were removed from this attached email.")
                    .font(Typography.emptyStateBody)
                    .foregroundStyle(ThemePalette.textSecondary)
            } else {
                ForEach(domains, id: \.self) { domain in
                    HStack(spacing: DesignMetrics.spacingXS) {
                        Image(systemName: "shield.checkmark.fill")
                            .font(.caption)
                            .foregroundStyle(ThemePalette.trackerPillText)
                        Text(domain)
                            .font(Typography.monoCaption)
                            .foregroundStyle(ThemePalette.textPrimary)
                    }
                }
            }
        }
        .padding(DesignMetrics.spacingLG)
        .frame(minWidth: 240, maxWidth: 320, alignment: .leading)
        .presentationCompactAdaptation(.popover)
    }

    // MARK: - Actions & Helpers

    private func openEmbeddedAttachment(_ item: MIMEAttachment, at index: Int) {
        let safeName = AttachmentChipView.sanitizedFilename(item.filename)
        let syntheticBlobId = "eml-embedded-\(index)-\(safeName)"

        // Recursive `.eml` inside `.eml`: pass `ParsedEmail` directly for 100% offline viewing.
        if let embeddedEmail = item.embeddedEmail {
            let tempURL = try? tempStore.write(
                data: item.data,
                filename: safeName,
                mimeType: item.mimeType,
                index: index
            )
            nestedAttachment = AttachmentPresentation(
                blobId: syntheticBlobId,
                filename: safeName,
                mimeType: item.mimeType,
                size: Int64(item.size),
                localURL: tempURL,
                parsedEmail: embeddedEmail
            )
            return
        }

        // Embedded binary attachment (PDF, DOCX, XLSX, PNG, etc.): extract to scoped temp dir.
        do {
            let extractedURL = try tempStore.write(
                data: item.data,
                filename: safeName,
                mimeType: item.mimeType,
                index: index
            )
            nestedAttachment = AttachmentPresentation(
                blobId: syntheticBlobId,
                filename: safeName,
                mimeType: item.mimeType,
                size: Int64(item.size),
                localURL: extractedURL,
                parsedEmail: nil
            )
        } catch {
            attachmentOpenError = "Couldn’t extract “\(safeName)”: \(error.localizedDescription)"
        }
    }

    private func renderBodyOffMainActor() async {
        guard hasRenderableBody else {
            renderedBody = nil
            anchorTexts = [:]
            bodyLoadError = nil
            isRenderingBody = false
            return
        }

        let htmlBody = parsedEmail.htmlBody
        let textBody = parsedEmail.textBody
        let isDark = colorScheme == .dark
        let forceLight = forceLightMode
        let maxBytes = Self.maxBodyInputBytes

        let selectedIsHTML = htmlBody.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let inputByteCount = selectedIsHTML ? (htmlBody?.utf8.count ?? 0) : (textBody?.utf8.count ?? 0)
        if inputByteCount > maxBytes {
            renderedBody = nil
            anchorTexts = [:]
            isRenderingBody = false
            bodyLoadError = "This attached email body exceeds the 5 MB safety limit for inline rendering."
            return
        }

        isRenderingBody = true
        bodyLoadError = nil

        let baseLightText = ThemePalette.Tokens.textPrimary.light.hexString
        let baseLightSecondary = ThemePalette.Tokens.textSecondary.light.hexString
        let baseLightLink = ThemePalette.Tokens.accent.light.hexString
        let baseLightBorder = ThemePalette.Tokens.borderSubtle.light.hexString
        let darkStyler = DarkModeStyler(
            backgroundColor: ThemePalette.Tokens.backgroundPrimary.dark.hexString,
            surfaceColor: ThemePalette.Tokens.backgroundSecondary.dark.hexString,
            textColor: ThemePalette.Tokens.textPrimary.dark.hexString,
            secondaryTextColor: ThemePalette.Tokens.textSecondary.dark.hexString,
            linkColor: ThemePalette.Tokens.accent.dark.hexString,
            borderColor: ThemePalette.Tokens.borderSubtle.dark.hexString
        )

        let result = await Task.detached(priority: .userInitiated) { () -> (RenderedEmailHTML?, [String: [String]]) in
            let baseCSS = Self.makeBaseLayoutCSS(
                textColor: baseLightText,
                secondaryTextColor: baseLightSecondary,
                linkColor: baseLightLink,
                borderColor: baseLightBorder
            )
            let pipeline = HTMLRenderingPipeline(
                imageProxyRewriter: nil,
                darkModeStyler: darkStyler
            )
            let options = HTMLRenderOptions(
                isDarkMode: isDark,
                forceLightMode: forceLight,
                loadRemoteImages: false,
                injectViewportMeta: true
            )
            let rendered: RenderedEmailHTML?
            if let html = htmlBody,
               !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let preparedHTML = Self.injectBaseCSS(baseCSS, into: html)
                rendered = pipeline.render(preparedHTML, options: options)
            } else if let text = textBody,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let escaped = text
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "\"", with: "&quot;")
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                let plainHTML = """
                <!DOCTYPE html>
                <html>
                <head><meta charset="utf-8">\(baseCSS)</head>
                <body style="white-space:pre-wrap;word-wrap:break-word;">\(escaped)</body>
                </html>
                """
                rendered = pipeline.render(plainHTML, options: options)
            } else {
                rendered = nil
            }
            let anchors = rendered.map { LinkPhishingInspector.extractAnchorTexts(from: $0.html) } ?? [:]
            return (rendered, anchors)
        }.value

        guard !Task.isCancelled else { return }
        renderedBody = result.0
        anchorTexts = result.1
        isRenderingBody = false
        renderFailureMessage = nil
    }

    /// Base layout CSS that neutralizes `100vh` / `height: 100%` feedback loops when the
    /// `WKWebView` is auto-sized inside `EMLPopupView`'s unified `ScrollView`, while giving
    /// unstyled `.eml` bodies clean typography and breathing room.
    private nonisolated static func makeBaseLayoutCSS(
        textColor: String,
        secondaryTextColor: String,
        linkColor: String,
        borderColor: String
    ) -> String {
        """
        <style id="fastermail-eml-base-layout">
          html, body {
            margin: 0;
            height: auto !important;
            min-height: 0 !important;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            font-size: 15px;
            line-height: 1.5;
            color: \(textColor);
            background-color: transparent;
            -webkit-text-size-adjust: 100%;
            overflow-wrap: break-word;
            word-wrap: break-word;
          }
          html {
            padding: 0;
          }
          body {
            padding: 16px 16px 28px 16px;
            display: flow-root;
          }
          body > :first-child {
            margin-top: 0;
          }
          body > :last-child {
            margin-bottom: 0;
          }
          body [style*="100vh" i] {
            min-height: 0 !important;
            height: auto !important;
          }
          img {
            max-width: 100%;
            height: auto;
          }
          table {
            max-width: 100%;
          }
          a {
            color: \(linkColor);
          }
          blockquote {
            margin: 10px 0 10px 4px;
            padding: 2px 0 2px 12px;
            border-left: 3px solid \(borderColor);
            color: \(secondaryTextColor);
          }
          pre, code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 13px;
            white-space: pre-wrap;
            word-break: break-word;
          }
        </style>
        """
    }

    private nonisolated static func injectBaseCSS(_ baseCSS: String, into html: String) -> String {
        if let headRange = html.range(of: #"(?i)<head(?:\s[^>]*)?>"#, options: .regularExpression) {
            let prefix = String(html[..<headRange.lowerBound])
            let strippedPrefix = prefix
                .replacingOccurrences(of: #"(?is)<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)<!doctype[^>]*>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)<html(?:\s[^>]*)?>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if strippedPrefix.isEmpty {
                var copy = html
                copy.insert(contentsOf: baseCSS, at: headRange.upperBound)
                return copy
            }
        }
        if let htmlRange = html.range(of: #"(?i)<html(?:\s[^>]*)?>"#, options: .regularExpression) {
            let prefix = String(html[..<htmlRange.lowerBound])
            let strippedPrefix = prefix
                .replacingOccurrences(of: #"(?is)<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)<!doctype[^>]*>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if strippedPrefix.isEmpty {
                var copy = html
                copy.insert(contentsOf: "<head><meta charset=\"utf-8\">\(baseCSS)</head>", at: htmlRange.upperBound)
                return copy
            }
        }
        return "<!DOCTYPE html><html><head><meta charset=\"utf-8\">\(baseCSS)</head><body>\(html)</body></html>"
    }

    private func handleActivatedLink(_ url: URL) {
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

    private static func makeCIDProvider(from parsedEmail: ParsedEmail) -> InMemoryCIDBlobProvider {
        var initial: [String: CIDBlob] = [:]
        for (cid, part) in parsedEmail.inlineParts {
            initial[cid] = CIDBlob(data: part.data, mimeType: part.mimeType)
        }
        for attachment in parsedEmail.attachments {
            if let cid = attachment.contentID, initial[cid] == nil {
                initial[cid] = CIDBlob(data: attachment.data, mimeType: attachment.mimeType)
            }
        }
        return InMemoryCIDBlobProvider(initial)
    }
}
