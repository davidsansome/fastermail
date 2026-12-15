import DesignSystem
import HTMLRendering
import Storage
import SwiftUI
import UIKit

/// Expandable Fastmail-inspired conversation card for a single `EmailRecord` inside a thread.
struct MessageCardView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme

    let email: EmailRecord
    let priorMessages: [PriorThreadMessage]
    let hasReplyHeader: Bool
    let canCollapse: Bool
    let isExpanded: Bool
    let isFullWidth: Bool
    let connectsToPreviousCollapsed: Bool
    let connectsToNextCollapsed: Bool
    let isLoadingBody: Bool
    let isUnsubscribed: Bool
    let forceLightMode: Bool
    let onToggleExpand: () -> Void
    let onToggleLightMode: () -> Void
    let onMarkUnsubscribed: () -> Void
    let onReply: () -> Void
    let onReplyAll: () -> Void
    let onForward: () -> Void
    let onSuspiciousLink: (SuspiciousLinkWarning) -> Void
    var onInitialBodyMeasured: (() -> Void)? = nil

    @State private var showQuotedText = false
    @State private var displayedShowQuotedText = false
    @State private var quotedToggleSyncTask: Task<Void, Never>?
    @State private var placeholderCache = PlaceholderCache()
    @State private var showHeaderDetails = false
    @State private var showTrackerPopover = false
    @State private var unsubscribeCoordinator = MessageUnsubscribeCoordinator()
    @State private var renderedPayload: RenderedMessagePayload?
    @State private var webViewHeight: CGFloat = 0
    @State private var lastMeasuredWebViewHeight: CGFloat?
    @State private var hasMeasuredCurrentWebView = false
    @State private var didReportInitialBodyMeasure = false
    @State private var renderFailureMessage: String?
    @State private var webViewReloadGeneration: Int = 0

    private var senderColor: LabelColorToken {
        ThemePalette.labelColor(for: email.senderDisplayName)
    }

    private var visibleAttachments: [EmailAttachmentValue] {
        email.visibleAttachments
    }

    private var unsubscribeDecision: UnsubscribeDecision {
        #if DEBUG
        let debugSessionURL = environment.launchConfiguration.jmapSessionURL
        #else
        let debugSessionURL: URL? = nil
        #endif
        return ThreadUnsubscribeEvaluator.evaluate(
            email: email,
            debugLoopbackSessionURL: debugSessionURL
        )
    }

    private var hasMultipleRecipients: Bool {
        let total = email.parsedTo.count + email.parsedCc.count
        return total > 1
    }

    private struct RenderTriggerKey: Equatable {
        let emailId: String
        let bodyFetched: Bool
        let htmlLength: Int
        let textLength: Int
        let priorContextHash: Int
        let isDarkMode: Bool
        let forceLightMode: Bool
        let showQuotedText: Bool
        let trackerBlockingEnabled: Bool
        let imageProxyEnabled: Bool
        let loadRemoteImagesAutomatically: Bool
        let workerBaseURL: String
        let proxyKeyFingerprint: String
    }

    private var priorContextHash: Int {
        var hasher = Hasher()
        hasher.combine(hasReplyHeader)
        hasher.combine(priorMessages.count)
        for prior in priorMessages {
            hasher.combine(prior.id)
            hasher.combine(prior.htmlBody?.utf8.count ?? 0)
            hasher.combine(prior.textBody?.utf8.count ?? 0)
        }
        return hasher.finalize()
    }

    private var renderKey: RenderTriggerKey {
        RenderTriggerKey(
            emailId: email.id,
            bodyFetched: email.bodyFetched,
            htmlLength: email.htmlBody?.utf8.count ?? 0,
            textLength: email.textBody?.utf8.count ?? 0,
            priorContextHash: priorContextHash,
            isDarkMode: colorScheme == .dark,
            forceLightMode: forceLightMode,
            showQuotedText: showQuotedText,
            trackerBlockingEnabled: environment.settings.trackerBlockingEnabled,
            imageProxyEnabled: environment.settings.imageProxyEnabled,
            loadRemoteImagesAutomatically: environment.settings.loadRemoteImagesAutomatically,
            workerBaseURL: environment.settings.workerBaseURLString,
            proxyKeyFingerprint: ThreadProxyFactory.proxyKeyFingerprint(environment: environment)
        )
    }

    private var cardBorderColor: Color {
        email.isUnread ? ThemePalette.accent.opacity(0.35) : ThemePalette.borderSubtle
    }

    private var cardShape: UnevenRoundedRectangle {
        if isFullWidth {
            return UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0,
                style: .continuous
            )
        }
        let topRadius: CGFloat = connectsToPreviousCollapsed ? 0 : DesignMetrics.radiusMD
        let bottomRadius: CGFloat = connectsToNextCollapsed ? 0 : DesignMetrics.radiusMD
        return UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
    }

    private var resolvedWebViewHeight: CGFloat {
        if webViewHeight > 0 {
            return webViewHeight
        }
        return lastMeasuredWebViewHeight ?? 88
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isExpanded {
                expandedHeader
                    .padding(.top, DesignMetrics.spacingMD)
                    .transition(.identity)
            } else {
                collapsedRow
                    .transition(.identity)
            }

            if isExpanded {
                expandedBodyContainer
                    .transition(.opacity)
            }
        }
        .background(
            cardShape
                .fill(ThemePalette.backgroundElevated)
        )
        .overlay {
            if isFullWidth {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(connectsToPreviousCollapsed ? ThemePalette.separator : cardBorderColor)
                        .frame(height: DesignMetrics.hairlineWidth)
                    Spacer(minLength: 0)
                    if !connectsToNextCollapsed {
                        Rectangle()
                            .fill(cardBorderColor)
                            .frame(height: DesignMetrics.hairlineWidth)
                    }
                }
                .allowsHitTesting(false)
            } else {
                cardShape
                    .strokeBorder(cardBorderColor, lineWidth: DesignMetrics.hairlineWidth)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(cardShape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.message.\(email.id)")
        .task(id: isExpanded ? renderKey : nil) {
            guard isExpanded else { return }
            await renderBodyOffMainThread()
        }
        .onChange(of: renderKey) { _, _ in
            lastMeasuredWebViewHeight = nil
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                hasMeasuredCurrentWebView = false
                webViewHeight = 0
                quotedToggleSyncTask?.cancel()
                quotedToggleSyncTask = nil
                displayedShowQuotedText = showQuotedText
            }
        }
        .onChange(of: webViewHeight) { _, newHeight in
            guard isExpanded,
                  renderedPayload != nil,
                  newHeight > 0 else { return }
            lastMeasuredWebViewHeight = newHeight
            if !hasMeasuredCurrentWebView {
                withAnimation(.easeOut(duration: 0.16)) {
                    hasMeasuredCurrentWebView = true
                }
            }
            if !didReportInitialBodyMeasure {
                didReportInitialBodyMeasure = true
                onInitialBodyMeasured?()
            }
        }
        .onDisappear {
            quotedToggleSyncTask?.cancel()
            quotedToggleSyncTask = nil
            displayedShowQuotedText = showQuotedText
        }
        .messageUnsubscribeAlerts(
            coordinator: unsubscribeCoordinator,
            email: email,
            decision: unsubscribeDecision,
            onMarkUnsubscribed: onMarkUnsubscribed
        )
    }

    // MARK: - Collapsed Row (Compact Single-Line)

    private var collapsedRow: some View {
        CollapsedMessageRowView(
            email: email,
            horizontalPadding: isFullWidth ? DesignMetrics.spacingLG : DesignMetrics.spacingMD,
            onExpand: onToggleExpand
        )
    }

    // MARK: - Expanded Card Body

    private var expandedBodyContainer: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
            if showHeaderDetails {
                headerDetailsDrawer
            }

            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
                .padding(.horizontal, DesignMetrics.spacingLG)

            bodySection

            if !visibleAttachments.isEmpty {
                attachmentStrip
            }
        }
        .padding(.top, DesignMetrics.spacingMD)
        .padding(.bottom, DesignMetrics.spacingMD)
    }

    // MARK: - Expanded Header

    private var expandedHeader: some View {
        HStack(alignment: .center, spacing: DesignMetrics.spacingSM) {
            avatarCircle(size: 38)
                .onTapGesture {
                    if canCollapse {
                        onToggleExpand()
                    }
                }

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                HStack(spacing: DesignMetrics.spacingXS) {
                    Text(email.senderDisplayName)
                        .font(Typography.messageHeaderTitle)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .lineLimit(1)

                    if email.isPinned {
                        PinBadgeView(style: .iconOnly)
                    }

                    Spacer(minLength: DesignMetrics.spacingXS)

                    Text(ThreadFormatting.compactTimestamp(for: email.receivedAt))
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.textTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: DesignMetrics.spacingXS) {
                    let summary = ThreadFormatting.recipientSummary(
                        to: email.parsedTo,
                        cc: email.parsedCc,
                        myEmail: environment.accountEmail
                    )
                    if !summary.isEmpty {
                        Text(summary)
                            .font(Typography.messageHeaderValue)
                            .foregroundStyle(ThemePalette.textSecondary)
                            .lineLimit(1)
                    } else if !email.primarySender.email.isEmpty {
                        Text(email.primarySender.email)
                            .font(Typography.messageHeaderValue)
                            .foregroundStyle(ThemePalette.textSecondary)
                            .lineLimit(1)
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHeaderDetails.toggle()
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(showHeaderDetails ? "Hide" : "Details")
                                .font(Typography.labelPill)
                            Image(systemName: showHeaderDetails ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("threadDetail.detailsToggle.\(email.id)")

                    Spacer(minLength: 0)

                    if canCollapse {
                        Button(action: onToggleExpand) {
                            Image(systemName: "chevron.up.circle")
                                .font(.subheadline)
                                .foregroundStyle(ThemePalette.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Collapse message")
                        .accessibilityIdentifier("threadDetail.collapse.\(email.id)")
                    }
                }
            }

            messageActionsMenu
        }
        .padding(.leading, DesignMetrics.spacingLG)
        .padding(.trailing, DesignMetrics.spacingXS)
    }

    private var messageActionsMenu: some View {
        Menu {
            Button(action: onReply) {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .accessibilityIdentifier("threadDetail.message.\(email.id).reply")

            if hasMultipleRecipients {
                Button(action: onReplyAll) {
                    Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                }
                .accessibilityIdentifier("threadDetail.message.\(email.id).replyAll")
            }

            Button(action: onForward) {
                Label("Forward", systemImage: "arrowshape.turn.up.right")
            }
            .accessibilityIdentifier("threadDetail.message.\(email.id).forward")

            if unsubscribeDecision != .unavailable || colorScheme == .dark {
                Divider()
            }

            if unsubscribeDecision != .unavailable {
                if isUnsubscribed {
                    Button {} label: {
                        Label("Unsubscribed", systemImage: "checkmark.circle")
                    }
                    .disabled(true)
                    .accessibilityIdentifier("threadDetail.message.\(email.id).unsubscribed")
                } else if unsubscribeCoordinator.isSubmitting {
                    Button {} label: {
                        Label("Unsubscribing…", systemImage: "bell.slash")
                    }
                    .disabled(true)
                } else {
                    Button {
                        unsubscribeCoordinator.triggerUnsubscribe(
                            decision: unsubscribeDecision,
                            router: router
                        )
                    } label: {
                        Label("Unsubscribe", systemImage: "bell.slash")
                    }
                    .accessibilityIdentifier("threadDetail.message.\(email.id).unsubscribe")
                }
            }

            if colorScheme == .dark {
                Button(action: onToggleLightMode) {
                    Label(
                        forceLightMode ? "Use Dark Mode" : "View in Light Mode",
                        systemImage: forceLightMode ? "moon" : "sun.max"
                    )
                }
                .accessibilityIdentifier("threadDetail.message.\(email.id).lightModeToggle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(ThemePalette.textSecondary)
                .frame(minWidth: DesignMetrics.minimumTapTarget, minHeight: DesignMetrics.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Message actions")
        .accessibilityIdentifier("threadDetail.message.\(email.id).actionsMenu")
    }

    private var headerDetailsDrawer: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
            detailRow(label: "From", value: ThreadFormatting.formattedAddressList(email.parsedFrom))
            if !email.parsedTo.isEmpty {
                detailRow(label: "To", value: ThreadFormatting.formattedAddressList(email.parsedTo))
            }
            if !email.parsedCc.isEmpty {
                detailRow(label: "Cc", value: ThreadFormatting.formattedAddressList(email.parsedCc))
            }
            detailRow(label: "Date", value: ThreadFormatting.fullTimestamp(for: email.receivedAt))
            if let dkimPass = email.dkimPass {
                detailRow(
                    label: "Unsubscribe",
                    value: dkimPass ? "DKIM-verified one-click" : "Standard unsubscribe"
                )
            }
            if let payload = renderedPayload, payload.rendered.blockedTrackerCount > 0 {
                trackerDetailRow(
                    count: payload.rendered.blockedTrackerCount,
                    domains: payload.rendered.blockedDomains
                )
            }
        }
        .padding(DesignMetrics.spacingMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                .fill(ThemePalette.backgroundSecondary)
        )
        .padding(.horizontal, DesignMetrics.spacingLG)
        .accessibilityIdentifier("threadDetail.headerDetails.\(email.id)")
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
            Text(label)
                .font(Typography.messageHeaderLabel)
                .foregroundStyle(ThemePalette.textTertiary)
                .frame(width: 68, alignment: .trailing)

            Text(value)
                .font(Typography.messageHeaderValue)
                .foregroundStyle(ThemePalette.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func trackerDetailRow(count: Int, domains: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: DesignMetrics.spacingSM) {
                Text("Trackers")
                    .font(Typography.messageHeaderLabel)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .frame(width: 68, alignment: .trailing)

                trackerPillButton(count: count, domains: domains)
            }

            if !domains.isEmpty {
                HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
                    Color.clear
                        .frame(width: 68, height: 1)

                    Text(domains.joined(separator: ", "))
                        .font(Typography.monoCaption)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, -DesignMetrics.spacingXS)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.details.trackers.\(email.id)")
    }

    // MARK: - Tracker Blocked Pill & Popover

    private func trackerPillButton(count: Int, domains: [String]) -> some View {
        TrackerBlockedPillView(
            blockedCount: count,
            accessibilityIdentifier: "threadDetail.trackerPill.\(email.id)"
        ) {
            showTrackerPopover = true
        }
        .popover(isPresented: $showTrackerPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .font(.headline)
                        .foregroundStyle(ThemePalette.trackerPillText)
                    Text(TrackerBlockedPillView.formattedLabel(for: count))
                        .font(Typography.messageHeaderTitle)
                        .foregroundStyle(ThemePalette.textPrimary)
                }

                Text("Fastermail stripped tracking pixels before loading this message so the sender cannot see when you opened it.")
                    .font(Typography.messageHeaderValue)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !domains.isEmpty {
                    VStack(alignment: .leading, spacing: DesignMetrics.spacingXS + 2) {
                        Text("BLOCKED DOMAINS")
                            .font(Typography.sectionHeader)
                            .foregroundStyle(ThemePalette.textTertiary)

                        VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
                            ForEach(domains, id: \.self) { domain in
                                HStack(spacing: DesignMetrics.spacingSM) {
                                    Image(systemName: "nosign")
                                        .font(.caption2)
                                        .foregroundStyle(ThemePalette.destructive)
                                    Text(domain)
                                        .font(Typography.monoCaption)
                                        .foregroundStyle(ThemePalette.textPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, DesignMetrics.spacingSM)
                                .padding(.vertical, DesignMetrics.spacingXS + 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(ThemePalette.backgroundSecondary.opacity(0.75))
                                )
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 30)
            .padding(.bottom, 24)
            .frame(minWidth: 260, maxWidth: 304, alignment: .leading)
            .presentationCompactAdaptation(.popover)
            .accessibilityIdentifier("threadDetail.trackerPopover.\(email.id)")
        }
    }

    // MARK: - Body Section (Pre-Warmed Pooled WKWebView)

    private var bodySection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            if let renderFailureMessage {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ThemePalette.warning)
                        Text("Message couldn’t be displayed")
                            .font(Typography.messageHeaderTitle)
                            .foregroundStyle(ThemePalette.textPrimary)
                    }
                    Text(renderFailureMessage)
                        .font(Typography.messageHeaderValue)
                        .foregroundStyle(ThemePalette.textSecondary)
                    Button("Reload Message") {
                        self.renderFailureMessage = nil
                        self.hasMeasuredCurrentWebView = false
                        self.webViewHeight = 0
                        self.lastMeasuredWebViewHeight = nil
                        self.webViewReloadGeneration += 1
                    }
                    .font(Typography.labelPill)
                    .foregroundStyle(ThemePalette.accent)
                }
                .padding(DesignMetrics.spacingMD)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                        .fill(ThemePalette.backgroundSecondary)
                )
                .accessibilityIdentifier("threadDetail.webViewFallback.\(email.id)")
            } else {
                ZStack(alignment: .topLeading) {
                    if !hasMeasuredCurrentWebView {
                        plainTextPlaceholder
                    }

                    if let payload = renderedPayload {
                        let webView = MessageBodyWebView(
                            emailId: email.id,
                            html: payload.rendered.html,
                            inlineParts: email.allInlineCIDParts,
                            forceLightMode: forceLightMode,
                            webViewPool: environment.webViewPool,
                            attachmentCache: environment.attachmentCache,
                            syncEngine: environment.syncEngine,
                            dynamicHeight: $webViewHeight,
                            onLinkActivated: { url in
                                handleLinkTap(url, anchorTexts: payload.anchorTexts)
                            },
                            onRenderFailed: { message in
                                renderFailureMessage = message
                            },
                            onContentSettled: { settledHTML, settledHeight in
                                guard isExpanded,
                                      let currentPayload = renderedPayload,
                                      currentPayload.rendered.html == settledHTML else { return }
                                lastMeasuredWebViewHeight = settledHeight
                                quotedToggleSyncTask?.cancel()
                                quotedToggleSyncTask = nil
                                if !hasMeasuredCurrentWebView || displayedShowQuotedText != showQuotedText {
                                    withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                                        hasMeasuredCurrentWebView = true
                                        displayedShowQuotedText = showQuotedText
                                    }
                                }
                                if !didReportInitialBodyMeasure {
                                    didReportInitialBodyMeasure = true
                                    onInitialBodyMeasured?()
                                }
                            }
                        )
                        .id(webViewReloadGeneration)
                        .frame(height: hasMeasuredCurrentWebView ? webViewHeight : resolvedWebViewHeight)
                        .opacity(hasMeasuredCurrentWebView ? 1 : 0)
                        .accessibilityIdentifier("threadDetail.webView.\(email.id)")

                        if colorScheme == .dark && forceLightMode {
                            webView
                                .padding(DesignMetrics.spacingMD)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                                        .fill(ThemePalette.Tokens.backgroundElevated.color(for: .light))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                                        .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                                )
                        } else {
                            webView
                        }
                    }
                }
                .animation(.snappy(duration: 0.2, extraBounce: 0), value: webViewHeight)

                if let payload = renderedPayload, payload.hasQuotedText {
                    Button {
                        toggleQuotedText()
                    } label: {
                        HStack(spacing: DesignMetrics.spacingXS + 2) {
                            Image(systemName: "ellipsis")
                                .font(.subheadline.weight(.semibold))
                            if displayedShowQuotedText {
                                Text("Hide quoted")
                                    .font(.footnote.weight(.medium))
                                    .transition(.opacity)
                            }
                        }
                        .foregroundStyle(ThemePalette.textSecondary)
                        .padding(.horizontal, DesignMetrics.spacingLG)
                        .frame(minWidth: 52, minHeight: 36)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.backgroundSecondary)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                        )
                        .frame(minHeight: DesignMetrics.minimumTapTarget, alignment: .center)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(displayedShowQuotedText ? "Hide quoted text" : "Show quoted text")
                    .accessibilityIdentifier("threadDetail.quotedTextToggle.\(email.id)")
                }
            }
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
    }

    private func toggleQuotedText() {
        let nextValue = !showQuotedText
        showQuotedText = nextValue
        quotedToggleSyncTask?.cancel()
        quotedToggleSyncTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            if displayedShowQuotedText != showQuotedText {
                withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                    displayedShowQuotedText = showQuotedText
                }
            }
        }
    }

    private struct PlaceholderCacheKey: Equatable {
        let emailId: String
        let bodyFetched: Bool
        let textLength: Int
        let previewLength: Int
        let showQuotedText: Bool
        let priorContextHash: Int
    }

    @MainActor
    private final class PlaceholderCache {
        var key: PlaceholderCacheKey?
        var text: String = ""
    }

    private var placeholderDisplayText: String {
        let key = PlaceholderCacheKey(
            emailId: email.id,
            bodyFetched: email.bodyFetched,
            textLength: email.textBody?.utf8.count ?? 0,
            previewLength: email.preview.utf8.count,
            showQuotedText: showQuotedText,
            priorContextHash: priorContextHash
        )
        if placeholderCache.key == key {
            return placeholderCache.text
        }

        let raw = email.textBody ?? email.preview
        let resolved: String
        if !showQuotedText, !raw.isEmpty {
            let bounded = String(raw.prefix(32_768))
            let extraction = QuotedTextProcessor.processPlainText(
                bounded,
                subject: email.subject,
                senderEmail: email.primarySender.email.isEmpty ? nil : email.primarySender.email,
                hasReplyHeader: hasReplyHeader,
                priorMessages: priorMessages
            )
            let candidate = extraction.collapsedBody.trimmingCharacters(in: .whitespacesAndNewlines)
            resolved = candidate.isEmpty ? raw : candidate
        } else {
            resolved = raw
        }

        placeholderCache.key = key
        placeholderCache.text = resolved
        return resolved
    }

    private var plainTextPlaceholder: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            Text(placeholderDisplayText)
                .font(.system(size: 15))
                .lineSpacing(4.5)
                .foregroundStyle(ThemePalette.textPrimary)
                .lineLimit(12)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isLoadingBody {
                HStack(spacing: DesignMetrics.spacingSM) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ThemePalette.accent)
                    Text("Loading full message…")
                        .font(Typography.messageHeaderValue)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
            }
        }
    }

    // MARK: - Attachment Strip

    private var attachmentStrip: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
            Text(visibleAttachments.count == 1 ? "1 ATTACHMENT" : "\(visibleAttachments.count) ATTACHMENTS")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)
                .padding(.horizontal, DesignMetrics.spacingLG)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    ForEach(visibleAttachments, id: \.blobId) { attachment in
                        let displayName = attachment.name ?? "Attachment"
                        let isCached = environment.attachmentCache.contains(blobId: attachment.blobId)
                        AttachmentChipView(
                            filename: displayName,
                            byteCount: attachment.size,
                            mimeType: attachment.type,
                            downloadState: isCached ? .downloaded : .idle,
                            accessibilityIdentifier: "threadDetail.attachment.\(attachment.blobId)"
                        ) {
                            let localURL = environment.attachmentCache.url(forBlobId: attachment.blobId)
                            router.presentAttachment(
                                AttachmentPresentation(
                                    blobId: attachment.blobId,
                                    filename: displayName,
                                    mimeType: attachment.type,
                                    size: attachment.size,
                                    localURL: localURL
                                )
                            )
                        }
                    }
                }
                .padding(.horizontal, DesignMetrics.spacingLG)
            }
        }
    }

    // MARK: - Avatar

    private func avatarCircle(size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(senderColor.background.color)
                .overlay(
                    Circle()
                        .strokeBorder(senderColor.border.color, lineWidth: DesignMetrics.hairlineWidth)
                )

            Text(email.senderInitials)
                .font(.caption.weight(.semibold))
                .foregroundStyle(senderColor.foreground.color)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // MARK: - Off-Main-Thread Rendering & Link Handling

    private func renderBodyOffMainThread() async {
        let rewriter = ThreadProxyFactory.makeRewriter(environment: environment)
        let input = EmailRenderInput(
            htmlBody: email.htmlBody,
            textBody: email.textBody,
            preview: email.preview,
            subject: email.subject,
            senderEmail: email.primarySender.email.isEmpty ? nil : email.primarySender.email,
            hasReplyHeader: hasReplyHeader,
            priorMessages: priorMessages,
            isDarkMode: colorScheme == .dark,
            forceLightMode: forceLightMode,
            showQuotedText: showQuotedText,
            trackerBlockingEnabled: environment.settings.trackerBlockingEnabled,
            loadRemoteImages: environment.settings.loadRemoteImagesAutomatically,
            imageProxyRewriter: rewriter
        )

        let payload = await Task.detached(priority: .userInitiated) {
            EmailBodyDocumentBuilder.render(input)
        }.value

        guard !Task.isCancelled else { return }
        renderFailureMessage = nil
        renderedPayload = payload
    }

    private func handleLinkTap(_ url: URL, anchorTexts: [String: [String]]) {
        guard let scheme = url.scheme?.lowercased() else { return }

        if scheme == "mailto" {
            _ = router.handleURL(url)
            return
        }

        if scheme == "tel" {
            UIApplication.shared.open(url)
            return
        }

        if scheme == "http" || scheme == "https" {
            if let warning = LinkPhishingInspector.inspect(url: url, anchorTextMap: anchorTexts) {
                onSuspiciousLink(warning)
            } else {
                UIApplication.shared.open(url)
            }
        }
    }
}

// MARK: - Compact Single-Line Collapsed Message Row

/// Compact single-line collapsed message row: 22pt avatar, sender name, elided snippet,
/// optional attachment paperclip, and compact date on one horizontal line.
struct CollapsedMessageRowView: View {
    let email: EmailRecord
    var horizontalPadding: CGFloat = DesignMetrics.spacingMD
    let onExpand: () -> Void

    private var senderColor: LabelColorToken {
        ThemePalette.labelColor(for: email.senderDisplayName)
    }

    private var hasVisibleAttachment: Bool {
        !email.visibleAttachments.isEmpty || email.hasAttachment
    }

    var body: some View {
        Button(action: onExpand) {
            HStack(alignment: .center, spacing: DesignMetrics.spacingSM) {
                ZStack {
                    Circle()
                        .fill(senderColor.background.color)
                        .overlay(
                            Circle()
                                .strokeBorder(senderColor.border.color, lineWidth: DesignMetrics.hairlineWidth)
                        )

                    Text(email.senderInitials)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(senderColor.foreground.color)
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                }
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)

                if email.isUnread {
                    UnreadDotView(isUnread: true, size: 6)
                }

                Text(email.senderDisplayName)
                    .font(.footnote.weight(email.isUnread ? .semibold : .medium))
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Text(email.collapsedSnippet)
                    .font(.caption)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if hasVisibleAttachment {
                    Image(systemName: "paperclip")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(ThemePalette.textTertiary)
                        .fixedSize()
                        .accessibilityLabel("Has attachment")
                }

                Text(ThreadFormatting.compactTimestamp(for: email.receivedAt))
                    .font(Typography.timestamp)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(email.senderDisplayName), \(email.collapsedSnippet)")
        .accessibilityHint("Double tap to expand message")
        .accessibilityIdentifier("threadDetail.message.\(email.id).collapsed")
    }
}
