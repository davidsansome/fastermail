import DesignSystem
import SwiftUI

/// One-off fullscreen loading screen presented immediately after a fresh account connection
/// while initial mailboxes and Inbox messages are syncing into local SQLite.
///
/// Styled exclusively with `ThemePalette`, `Typography`, and `DesignMetrics` so the transition
/// from Onboarding directly into a populated Inbox feels crisp and intentional.
public struct InitialSyncLoadingView: View {
    public let statusText: String

    @ScaledMetric(relativeTo: .title2) private var iconContainerSize: CGFloat = 76
    @ScaledMetric(relativeTo: .title2) private var iconSymbolSize: CGFloat = 32

    public init(statusText: String = "Syncing messages…") {
        self.statusText = statusText
    }

    public var body: some View {
        ZStack {
            ThemePalette.backgroundPrimary
                .ignoresSafeArea()

            VStack(spacing: DesignMetrics.spacingXL) {
                brandMark

                VStack(spacing: DesignMetrics.spacingSM) {
                    Text("Loading your inbox…")
                        .font(Typography.messageSubject)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .multilineTextAlignment(.center)

                    Text(statusText)
                        .font(Typography.emptyStateBody.monospacedDigit())
                        .foregroundStyle(ThemePalette.textSecondary)
                        .multilineTextAlignment(.center)
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.2), value: statusText)
                        .accessibilityIdentifier("initialLoading.statusText")
                }
                .frame(maxWidth: 320)

                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.regular)
                    .tint(ThemePalette.accent)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, DesignMetrics.spacingXL)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("initialLoading.view")
    }

    private var brandMark: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignMetrics.radiusLG + 4, style: .continuous)
                    .fill(ThemePalette.accentSubtle)
                    .frame(width: iconContainerSize, height: iconContainerSize)

                Image(systemName: "envelope.fill")
                    .font(.system(size: iconSymbolSize, weight: .semibold))
                    .foregroundStyle(ThemePalette.accent)
            }
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusLG + 4, style: .continuous)
                    .strokeBorder(
                        ThemePalette.accent.opacity(0.22),
                        lineWidth: DesignMetrics.hairlineWidth
                    )
            )
            .shadow(color: ThemePalette.shadow.opacity(0.35), radius: 12, x: 0, y: 5)

            Image(systemName: "bolt.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(ThemePalette.onAccent)
                .padding(DesignMetrics.spacingXS + 1)
                .background(
                    Circle()
                        .fill(ThemePalette.accent)
                )
                .overlay(
                    Circle()
                        .strokeBorder(ThemePalette.backgroundPrimary, lineWidth: 2)
                )
                .offset(x: DesignMetrics.spacingXS, y: DesignMetrics.spacingXS)
        }
        .accessibilityHidden(true)
    }
}
