import SwiftUI

/// Settings palette inspector rendering Fastermail's surfaces, typography, components,
/// semantic tokens, and 12 label colors in both Light and Dark modes simultaneously.
public struct ThemePreviewView: View {
    public let accessibilityID: String

    public init(accessibilityIdentifier: String = "themePreviewView") {
        self.accessibilityID = accessibilityIdentifier
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingXL) {
                headerSection
                liveCardsSection
                labelPaletteSection
                semanticTokensSection
            }
            .padding(DesignMetrics.spacingLG)
        }
        .background(ThemePalette.backgroundPrimary)
        .accessibilityIdentifier(accessibilityID)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
            Text("Theme Palette")
                .font(Typography.messageSubject)
                .foregroundStyle(ThemePalette.textPrimary)

            Text("All Fastermail colors are centralized in ThemePalette.swift for instant full-app theming.")
                .font(Typography.emptyStateBody)
                .foregroundStyle(ThemePalette.textSecondary)
        }
    }

    private var liveCardsSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
            sectionTitle("Light & Dark Preview")

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DesignMetrics.spacingMD) {
                    previewCard(scheme: .light)
                    previewCard(scheme: .dark)
                }

                VStack(spacing: DesignMetrics.spacingMD) {
                    previewCard(scheme: .light)
                    previewCard(scheme: .dark)
                }
            }
        }
    }

    private func previewCard(scheme: ThemeColorScheme) -> some View {
        let title = scheme == .light ? "Light Mode" : "Dark Mode"
        let cardID = "\(accessibilityID).\(scheme.rawValue)Card"

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.Tokens.textSecondary.color(for: scheme))
                Spacer()
                Text("12 unread")
                    .font(Typography.badge)
                    .foregroundStyle(ThemePalette.Tokens.badgeText.color(for: scheme))
                    .padding(.horizontal, DesignMetrics.spacingSM)
                    .padding(.vertical, DesignMetrics.spacingXXS)
                    .background(
                        Capsule(style: .continuous)
                            .fill(ThemePalette.Tokens.badgeBackground.color(for: scheme))
                    )
            }
            .padding(.horizontal, DesignMetrics.spacingMD)
            .padding(.vertical, DesignMetrics.spacingSM)
            .background(ThemePalette.Tokens.sidebarBackground.color(for: scheme))

            divider(for: scheme)

            // Pinned & unread thread sample
            VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Circle()
                        .fill(ThemePalette.Tokens.unreadIndicator.color(for: scheme))
                        .frame(width: DesignMetrics.unreadDotSize, height: DesignMetrics.unreadDotSize)
                    Text("Elena Vance")
                        .font(Typography.senderUnread)
                        .foregroundStyle(ThemePalette.Tokens.textPrimary.color(for: scheme))
                    Image(systemName: "pin.fill")
                        .font(Typography.labelPill)
                        .foregroundStyle(ThemePalette.Tokens.pinHighlight.color(for: scheme))
                    Spacer()
                    Text("9:42 AM")
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.Tokens.textTertiary.color(for: scheme))
                }

                Text("Q4 Architecture Review Notes")
                    .font(Typography.subjectUnread)
                    .foregroundStyle(ThemePalette.Tokens.textPrimary.color(for: scheme))
                    .lineLimit(1)

                Text("Attached the final JMAP sync latency benchmarks and rollout schedule.")
                    .font(Typography.previewSnippet)
                    .foregroundStyle(ThemePalette.Tokens.textSecondary.color(for: scheme))
                    .lineLimit(1)

                HStack(spacing: DesignMetrics.spacingXS) {
                    staticLabelPill(title: "Engineering", token: ThemePalette.labelColor(at: 0), scheme: scheme)
                    staticLabelPill(title: "Priority", token: ThemePalette.labelColor(at: 2), scheme: scheme)
                    staticTrackerPill(scheme: scheme)
                }
                .padding(.top, DesignMetrics.spacingXXS)
            }
            .padding(DesignMetrics.spacingMD)
            .background(ThemePalette.Tokens.pinBackground.color(for: scheme))

            divider(for: scheme)

            // Selected thread sample
            VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
                HStack {
                    Text("Fastmail Billing")
                        .font(Typography.senderRead)
                        .foregroundStyle(ThemePalette.Tokens.textPrimary.color(for: scheme))
                    Spacer()
                    Text("Yesterday")
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.Tokens.textTertiary.color(for: scheme))
                }
                Text("Receipt for your annual renewal")
                    .font(Typography.subjectRead)
                    .foregroundStyle(ThemePalette.Tokens.textSecondary.color(for: scheme))
                    .lineLimit(1)
            }
            .padding(DesignMetrics.spacingMD)
            .background(ThemePalette.Tokens.selectedRowBackground.color(for: scheme))

            divider(for: scheme)

            // Swipe action strip
            HStack(spacing: DesignMetrics.spacingXS) {
                swipeChip("Archive", token: ThemePalette.Tokens.swipeArchive, scheme: scheme)
                swipeChip("Read", token: ThemePalette.Tokens.swipeRead, scheme: scheme)
                swipeChip("Pin", token: ThemePalette.Tokens.swipePin, scheme: scheme)
                swipeChip("Move", token: ThemePalette.Tokens.swipeMove, scheme: scheme)
                swipeChip("Delete", token: ThemePalette.Tokens.swipeDelete, scheme: scheme)
            }
            .padding(DesignMetrics.spacingMD)
            .background(ThemePalette.Tokens.backgroundPrimary.color(for: scheme))
        }
        .clipShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous)
                .strokeBorder(
                    ThemePalette.Tokens.borderSubtle.color(for: scheme),
                    lineWidth: DesignMetrics.hairlineWidth
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(cardID)
    }

    private func staticLabelPill(
        title: String,
        token: LabelColorToken,
        scheme: ThemeColorScheme
    ) -> some View {
        Text(title)
            .font(Typography.labelPill)
            .foregroundStyle(token.foreground.color(for: scheme))
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.vertical, DesignMetrics.spacingXXS)
            .background(Capsule(style: .continuous).fill(token.background.color(for: scheme)))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(token.border.color(for: scheme), lineWidth: DesignMetrics.hairlineWidth)
            )
    }

    private func staticTrackerPill(scheme: ThemeColorScheme) -> some View {
        HStack(spacing: DesignMetrics.spacingXXS) {
            Image(systemName: "shield.lefthalf.filled.badge.checkmark")
            Text("2 blocked")
        }
        .font(Typography.trackerPill)
        .foregroundStyle(ThemePalette.Tokens.trackerPillText.color(for: scheme))
        .padding(.horizontal, DesignMetrics.spacingSM)
        .padding(.vertical, DesignMetrics.spacingXXS)
        .background(
            Capsule(style: .continuous)
                .fill(ThemePalette.Tokens.trackerPillBackground.color(for: scheme))
        )
    }

    private func swipeChip(
        _ title: String,
        token: ColorToken,
        scheme: ThemeColorScheme
    ) -> some View {
        Text(title)
            .font(Typography.labelPill)
            .foregroundStyle(ThemePalette.Tokens.onSwipeAction.color(for: scheme))
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                    .fill(token.color(for: scheme))
            )
    }

    private func divider(for scheme: ThemeColorScheme) -> some View {
        Rectangle()
            .fill(ThemePalette.Tokens.separator.color(for: scheme))
            .frame(height: DesignMetrics.hairlineWidth)
    }

    private var labelPaletteSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
            sectionTitle("Label Pill Palette (\(ThemePalette.labelColors.count))")

            VStack(spacing: DesignMetrics.spacingSM) {
                labelGrid(for: .light)
                labelGrid(for: .dark)
            }
        }
    }

    private func labelGrid(for scheme: ThemeColorScheme) -> some View {
        let columns = [GridItem(.adaptive(minimum: 112), spacing: DesignMetrics.spacingSM)]

        return VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            Text(scheme == .light ? "Light Surface" : "Dark Surface")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.Tokens.textSecondary.color(for: scheme))

            LazyVGrid(columns: columns, alignment: .leading, spacing: DesignMetrics.spacingSM) {
                ForEach(ThemePalette.labelColors) { label in
                    staticLabelPill(title: label.name, token: label, scheme: scheme)
                }
            }
        }
        .padding(DesignMetrics.spacingMD)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .fill(ThemePalette.Tokens.backgroundPrimary.color(for: scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .strokeBorder(
                    ThemePalette.Tokens.borderSubtle.color(for: scheme),
                    lineWidth: DesignMetrics.hairlineWidth
                )
        )
    }

    private var semanticTokensSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
            sectionTitle("Semantic Tokens (\(ThemePalette.allSemanticTokens.count))")

            ForEach(NamedColorToken.Category.allCases, id: \.self) { category in
                let items = ThemePalette.allSemanticTokens.filter { $0.category == category }
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                        Text(category.rawValue)
                            .font(Typography.sectionHeader)
                            .foregroundStyle(ThemePalette.textSecondary)

                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                tokenRow(item)
                                if index < items.count - 1 {
                                    Rectangle()
                                        .fill(ThemePalette.separator)
                                        .frame(height: DesignMetrics.hairlineWidth)
                                }
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .fill(ThemePalette.backgroundSecondary)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous))
                    }
                }
            }
        }
    }

    private func tokenRow(_ item: NamedColorToken) -> some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                Text(item.name)
                    .font(Typography.attachmentName)
                    .foregroundStyle(ThemePalette.textPrimary)
                Text(item.id)
                    .font(Typography.monoCaption)
                    .foregroundStyle(ThemePalette.textTertiary)
            }

            Spacer()

            swatchPill(label: "L", color: item.token.color(for: .light), hex: item.token.light.hexString)
            swatchPill(label: "D", color: item.token.color(for: .dark), hex: item.token.dark.hexString)
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingSM)
    }

    private func swatchPill(label: String, color: Color, hex: String) -> some View {
        HStack(spacing: DesignMetrics.spacingXS) {
            RoundedRectangle(cornerRadius: DesignMetrics.radiusXS, style: .continuous)
                .fill(color)
                .frame(width: 20, height: 20)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusXS, style: .continuous)
                        .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                )

            VStack(alignment: .leading, spacing: 0) {
                Text(label)
                    .font(Typography.monoCaption)
                    .foregroundStyle(ThemePalette.textTertiary)
                Text(hex)
                    .font(Typography.monoCaption)
                    .foregroundStyle(ThemePalette.textSecondary)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(Typography.sectionHeader)
            .foregroundStyle(ThemePalette.textTertiary)
    }
}
