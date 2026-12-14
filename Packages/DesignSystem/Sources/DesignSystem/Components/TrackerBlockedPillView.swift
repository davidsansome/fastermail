import SwiftUI

/// Subtle privacy shield pill reporting blocked email tracking pixels (e.g. "2 trackers blocked").
public struct TrackerBlockedPillView: View {
    public let blockedCount: Int
    public let accessibilityID: String
    public let onTap: (() -> Void)?

    public init(
        blockedCount: Int,
        accessibilityIdentifier: String = "trackerBlockedPill",
        onTap: (() -> Void)? = nil
    ) {
        self.blockedCount = max(blockedCount, 0)
        self.accessibilityID = accessibilityIdentifier
        self.onTap = onTap
    }

    /// Singular/plural formatted pill label.
    public var title: String {
        Self.formattedLabel(for: blockedCount)
    }

    nonisolated public static func formattedLabel(for count: Int) -> String {
        let clamped = max(count, 0)
        switch clamped {
        case 0:
            return "No trackers detected"
        case 1:
            return "1 tracker blocked"
        default:
            return "\(clamped) trackers blocked"
        }
    }

    public var body: some View {
        if let onTap {
            Button(action: onTap) {
                pillBody
                    .frame(minHeight: DesignMetrics.minimumTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title))
            .accessibilityHint(Text("Shows blocked tracker details"))
            .accessibilityIdentifier(accessibilityID)
        } else {
            pillBody
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(title))
                .accessibilityIdentifier(accessibilityID)
        }
    }

    private var pillBody: some View {
        HStack(spacing: DesignMetrics.spacingXS) {
            Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                .font(Typography.trackerPill)
                .accessibilityHidden(true)

            Text(title)
                .font(Typography.trackerPill)
                .lineLimit(1)
        }
        .foregroundStyle(ThemePalette.trackerPillText)
        .padding(.horizontal, DesignMetrics.spacingSM)
        .padding(.vertical, DesignMetrics.spacingXS)
        .background(
            Capsule(style: .continuous)
                .fill(ThemePalette.trackerPillBackground)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(ThemePalette.trackerPillText.opacity(0.22), lineWidth: DesignMetrics.hairlineWidth)
        )
    }
}
