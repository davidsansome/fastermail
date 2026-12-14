import SwiftUI

/// Compact, high-contrast colored pill for email labels and folders.
public struct LabelPillView: View {
    public let title: String
    public let colorToken: LabelColorToken
    public let systemImage: String?
    public let accessibilityID: String

    /// Creates a label pill with an explicit `LabelColorToken`.
    public init(
        title: String,
        color: LabelColorToken,
        systemImage: String? = nil,
        accessibilityIdentifier: String? = nil
    ) {
        self.title = title
        self.colorToken = color
        self.systemImage = systemImage
        self.accessibilityID = accessibilityIdentifier ?? "labelPill.\(title)"
    }

    /// Creates a label pill choosing its color safely from `ThemePalette.labelColor(at:)`.
    public init(
        title: String,
        colorIndex: Int,
        systemImage: String? = nil,
        accessibilityIdentifier: String? = nil
    ) {
        self.init(
            title: title,
            color: ThemePalette.labelColor(at: colorIndex),
            systemImage: systemImage,
            accessibilityIdentifier: accessibilityIdentifier
        )
    }

    /// Creates a label pill choosing its color deterministically from the label title.
    public init(
        title: String,
        systemImage: String? = nil,
        accessibilityIdentifier: String? = nil
    ) {
        self.init(
            title: title,
            color: ThemePalette.labelColor(for: title),
            systemImage: systemImage,
            accessibilityIdentifier: accessibilityIdentifier
        )
    }

    public var body: some View {
        HStack(spacing: DesignMetrics.spacingXS) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(Typography.labelPill)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(Typography.labelPill)
                .lineLimit(1)
        }
        .foregroundStyle(colorToken.foreground.color)
        .padding(.horizontal, DesignMetrics.spacingSM)
        .padding(.vertical, DesignMetrics.spacingXXS + 1)
        .background(
            Capsule(style: .continuous)
                .fill(colorToken.background.color)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(colorToken.border.color, lineWidth: DesignMetrics.hairlineWidth)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Label: \(title)"))
        .accessibilityIdentifier(accessibilityID)
    }
}
