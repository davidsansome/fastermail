import SwiftUI

/// Crisp circular unread status indicator for thread rows and message headers.
public struct UnreadDotView: View {
    public let isUnread: Bool
    public let accessibilityID: String

    @ScaledMetric private var scaledSize: CGFloat

    public init(
        isUnread: Bool = true,
        size: CGFloat = DesignMetrics.unreadDotSize,
        accessibilityIdentifier: String = "unreadDot"
    ) {
        self.isUnread = isUnread
        self._scaledSize = ScaledMetric(wrappedValue: size, relativeTo: .subheadline)
        self.accessibilityID = accessibilityIdentifier
    }

    public var body: some View {
        Circle()
            .fill(isUnread ? ThemePalette.unreadIndicator : ThemePalette.clear)
            .frame(width: scaledSize, height: scaledSize)
            .accessibilityLabel(Text(isUnread ? "Unread" : "Read"))
            .accessibilityHidden(!isUnread)
            .accessibilityIdentifier(accessibilityID)
    }
}

/// Compact warm-amber pin badge for pinned threads and messages.
public struct PinBadgeView: View {
    public enum Style: Sendable, Hashable {
        /// Compact filled pin glyph without background container (for dense thread rows).
        case iconOnly
        /// Tinted amber pill with pin glyph and optional label (for headers and section callouts).
        case pill(title: String? = nil)
    }

    public let style: Style
    public let accessibilityID: String

    public init(
        style: Style = .iconOnly,
        accessibilityIdentifier: String = "pinBadge"
    ) {
        self.style = style
        self.accessibilityID = accessibilityIdentifier
    }

    public var body: some View {
        Group {
            switch style {
            case .iconOnly:
                Image(systemName: "pin.fill")
                    .font(Typography.labelPill)
                    .foregroundStyle(ThemePalette.pinHighlight)

            case .pill(let title):
                HStack(spacing: DesignMetrics.spacingXS) {
                    Image(systemName: "pin.fill")
                        .font(Typography.labelPill)
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(Typography.labelPill)
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(ThemePalette.pinHighlight)
                .padding(.horizontal, DesignMetrics.spacingSM - 2)
                .padding(.vertical, DesignMetrics.spacingXXS)
                .background(
                    Capsule(style: .continuous)
                        .fill(ThemePalette.pinBackground)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(ThemePalette.pinHighlight.opacity(0.28), lineWidth: DesignMetrics.hairlineWidth)
                )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Pinned"))
        .accessibilityIdentifier(accessibilityID)
    }
}

/// Compact numeric badge for unread counts and thread message counts.
public struct UnreadCountBadgeView: View {
    public enum Kind: Sendable, Hashable {
        case unread
        case messageCount
    }

    public let count: Int
    public let kind: Kind
    public let maxDisplayCount: Int
    public let accessibilityID: String

    public init(
        count: Int,
        kind: Kind = .unread,
        maxDisplayCount: Int = 999,
        accessibilityIdentifier: String = "unreadCountBadge"
    ) {
        self.count = count
        self.kind = kind
        self.maxDisplayCount = max(maxDisplayCount, 1)
        self.accessibilityID = accessibilityIdentifier
    }

    public var formattedCount: String {
        Self.format(count: count, maxDisplayCount: maxDisplayCount)
    }

    public var accessibilityDescription: String {
        Self.accessibilityText(count: count, kind: kind)
    }

    nonisolated public static func format(count: Int, maxDisplayCount: Int = 999) -> String {
        guard count > 0 else { return "0" }
        let safeMax = max(maxDisplayCount, 1)
        if count > safeMax {
            return "\(safeMax)+"
        }
        return "\(count)"
    }

    nonisolated public static func accessibilityText(count: Int, kind: Kind) -> String {
        let clamped = max(count, 0)
        switch kind {
        case .unread:
            return "\(clamped) unread"
        case .messageCount:
            return clamped == 1 ? "1 message" : "\(clamped) messages"
        }
    }

    public var body: some View {
        if count > 0 {
            Text(formattedCount)
                .font(Typography.badge)
                .foregroundStyle(ThemePalette.badgeText)
                .padding(.horizontal, DesignMetrics.spacingSM - 1)
                .padding(.vertical, DesignMetrics.spacingXXS)
                .background(
                    Capsule(style: .continuous)
                        .fill(ThemePalette.badgeBackground)
                )
                .accessibilityLabel(Text(accessibilityDescription))
                .accessibilityIdentifier(accessibilityID)
        }
    }
}
