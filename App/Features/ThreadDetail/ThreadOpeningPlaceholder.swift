import DesignSystem
import SwiftUI

/// What the list row knows about a thread, shown while it loads.
struct ThreadOpeningHeader: Equatable, Sendable {
    let threadId: String
    let subject: String
    let senders: String
}

/// Stands in for the thread document, matching the place and size of its header. The spinner is only
/// for a load slow enough to need one.
struct ThreadOpeningPlaceholder: View {
    let subject: String?
    let senders: String?

    @State private var isSlow = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            if let subject {
                Text(subject)
                    .font(Typography.messageSubject.weight(.bold))
                    .foregroundStyle(ThemePalette.textPrimary)
            }
            if let senders {
                Text(senders)
                    .font(Typography.messageHeaderValue)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(1)
            }
            if isSlow {
                ProgressView()
                    .tint(ThemePalette.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.top, DesignMetrics.spacingXL)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ThemePalette.backgroundPrimary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("threadDetail.loading")
        .task {
            try? await Task.sleep(for: .milliseconds(500))
            isSlow = !Task.isCancelled
        }
    }
}
