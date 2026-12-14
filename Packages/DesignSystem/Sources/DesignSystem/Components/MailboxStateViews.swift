import SwiftUI

/// Refined empty state placeholder for empty mailboxes, filtered lists, or search results.
public struct EmptyMailboxView: View {
    public let systemImage: String
    public let title: String
    public let message: String
    public let actionTitle: String?
    public let accessibilityID: String
    public let onAction: (() -> Void)?

    @ScaledMetric(relativeTo: .title2) private var iconCircleSize: CGFloat = 64

    public init(
        systemImage: String = "tray",
        title: String,
        message: String,
        actionTitle: String? = nil,
        accessibilityIdentifier: String = "emptyMailboxView",
        onAction: (() -> Void)? = nil
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.accessibilityID = accessibilityIdentifier
        self.onAction = onAction
    }

    /// Preset for Inbox Zero.
    public static func inboxZero(
        accessibilityIdentifier: String = "emptyMailboxView.inbox"
    ) -> EmptyMailboxView {
        EmptyMailboxView(
            systemImage: "checkmark.seal",
            title: "All caught up",
            message: "No messages waiting in your Inbox.",
            accessibilityIdentifier: accessibilityIdentifier
        )
    }

    /// Preset for an empty search result.
    public static func noSearchResults(
        query: String,
        accessibilityIdentifier: String = "emptyMailboxView.search",
        onClear: (() -> Void)? = nil
    ) -> EmptyMailboxView {
        EmptyMailboxView(
            systemImage: "magnifyingglass",
            title: "No matching messages",
            message: query.isEmpty
                ? "Try a different keyword, sender, or label."
                : "Nothing matched “\(query)”.",
            actionTitle: onClear != nil ? "Clear Search" : nil,
            accessibilityIdentifier: accessibilityIdentifier,
            onAction: onClear
        )
    }

    public var body: some View {
        VStack(spacing: DesignMetrics.spacingMD) {
            ZStack {
                Circle()
                    .fill(ThemePalette.accentSubtle)
                    .frame(width: iconCircleSize, height: iconCircleSize)

                Image(systemName: systemImage)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(ThemePalette.accent)
            }
            .accessibilityHidden(true)

            VStack(spacing: DesignMetrics.spacingXS) {
                Text(title)
                    .font(Typography.emptyStateTitle)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(Typography.emptyStateBody)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }

            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(Typography.buttonLabel)
                        .foregroundStyle(ThemePalette.onAccent)
                        .padding(.horizontal, DesignMetrics.spacingLG)
                        .frame(minHeight: DesignMetrics.minimumTapTarget)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.accent)
                        )
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, DesignMetrics.spacingXS)
                .accessibilityIdentifier("\(accessibilityID).actionButton")
            }
        }
        .padding(DesignMetrics.spacingXL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.backgroundPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
    }
}

/// Non-intrusive top status banner displayed when the device is offline or syncing queued actions.
public struct OfflineBannerView: View {
    public let queuedActionCount: Int
    public let customMessage: String?
    public let accessibilityID: String
    public let onRetry: (() -> Void)?

    public init(
        queuedActionCount: Int = 0,
        message: String? = nil,
        accessibilityIdentifier: String = "offlineBannerView",
        onRetry: (() -> Void)? = nil
    ) {
        self.queuedActionCount = max(queuedActionCount, 0)
        self.customMessage = message
        self.accessibilityID = accessibilityIdentifier
        self.onRetry = onRetry
    }

    public var displayMessage: String {
        if let customMessage, !customMessage.isEmpty {
            return customMessage
        }
        return Self.formattedMessage(queuedActionCount: queuedActionCount)
    }

    nonisolated public static func formattedMessage(queuedActionCount: Int) -> String {
        let clamped = max(queuedActionCount, 0)
        switch clamped {
        case 0:
            return "Offline — showing cached mail"
        case 1:
            return "Offline — 1 change queued"
        default:
            return "Offline — \(clamped) changes queued"
        }
    }

    public var body: some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "wifi.slash")
                .font(Typography.offlineBanner)
                .foregroundStyle(ThemePalette.offlineBannerText)
                .accessibilityHidden(true)

            Text(displayMessage)
                .font(Typography.offlineBanner)
                .foregroundStyle(ThemePalette.offlineBannerText)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, DesignMetrics.spacingSM)

            if let onRetry {
                Button(action: onRetry) {
                    Text("Retry")
                        .font(Typography.labelPill)
                        .foregroundStyle(ThemePalette.offlineBannerText)
                        .padding(.horizontal, DesignMetrics.spacingSM)
                        .padding(.vertical, DesignMetrics.spacingXS)
                        .background(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    ThemePalette.offlineBannerText.opacity(0.45),
                                    lineWidth: DesignMetrics.hairlineWidth
                                )
                        )
                        .frame(
                            minWidth: DesignMetrics.minimumTapTarget,
                            minHeight: DesignMetrics.minimumTapTarget
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(accessibilityID).retryButton")
            }
        }
        .padding(.leading, DesignMetrics.spacingLG)
        .padding(.trailing, onRetry != nil ? DesignMetrics.spacingSM : DesignMetrics.spacingLG)
        .background(ThemePalette.offlineBannerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.borderSubtle)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
    }
}
