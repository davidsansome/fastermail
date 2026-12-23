import SwiftUI

/// Floating action feedback toast with an animated countdown progress bar and optional Undo button.
///
/// Pass a stable `presentationID` from your toast model (e.g. `toast.id`) so consecutive toasts with
/// identical messages (such as archiving two threads in a row) cleanly restart the countdown timer
/// and animation without resetting during unrelated parent view updates.
/// When VoiceOver is enabled, auto-dismiss is suspended so users have unlimited time to reach Undo.
public struct UndoToastView: View {
    private struct CountdownKey: Hashable {
        let presentationID: AnyHashable
        let voiceOverEnabled: Bool
    }

    public let presentationID: AnyHashable
    public let message: String
    public let systemImage: String?
    public let undoTitle: String
    public let duration: TimeInterval
    public let staticProgress: Double?
    public let accessibilityID: String
    public let onUndo: (() -> Void)?
    public let onDismiss: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var remainingFraction: Double = 1.0

    public init(
        presentationID: AnyHashable = AnyHashable(UUID()),
        message: String,
        systemImage: String? = nil,
        undoTitle: String = "Undo",
        duration: TimeInterval = 5.0,
        staticProgress: Double? = nil,
        accessibilityIdentifier: String = "undoToast",
        onUndo: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.presentationID = presentationID
        self.message = message
        self.systemImage = systemImage
        self.undoTitle = undoTitle
        self.duration = max(duration, 0.1)
        self.staticProgress = staticProgress.map { min(max($0, 0.0), 1.0) }
        self.accessibilityID = accessibilityIdentifier
        self.onUndo = onUndo
        self.onDismiss = onDismiss
    }

    private var displayedProgress: Double {
        if let staticProgress {
            return staticProgress
        }
        return voiceOverEnabled ? 1.0 : remainingFraction
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignMetrics.spacingSM) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ThemePalette.toastAccent)
                        .accessibilityHidden(true)
                }

                Text(message)
                    .font(Typography.toastMessage)
                    .foregroundStyle(ThemePalette.toastText)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, DesignMetrics.spacingSM)
                    .accessibilityIdentifier("\(accessibilityID).message")

                if let onUndo {
                    Button(action: onUndo) {
                        Text(undoTitle)
                            .font(Typography.toastAction)
                            .foregroundStyle(ThemePalette.toastAccent)
                            .padding(.horizontal, DesignMetrics.spacingSM)
                            .frame(
                                minWidth: DesignMetrics.minimumTapTarget,
                                minHeight: DesignMetrics.minimumTapTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(accessibilityID).undoButton")
                }

                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ThemePalette.toastText.opacity(0.8))
                            .frame(
                                minWidth: DesignMetrics.minimumTapTarget,
                                minHeight: DesignMetrics.minimumTapTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Dismiss"))
                    .accessibilityIdentifier("\(accessibilityID).dismissButton")
                }
            }
            .padding(.leading, DesignMetrics.spacingLG)
            .padding(.trailing, onDismiss != nil ? DesignMetrics.spacingXS : DesignMetrics.spacingSM)

            countdownBar
                .accessibilityIdentifier("\(accessibilityID).progressBar")
        }
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous)
                .fill(ThemePalette.toastBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle.opacity(0.35), lineWidth: DesignMetrics.hairlineWidth)
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous))
        .shadow(color: ThemePalette.shadow, radius: 12, x: 0, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
        .task(id: presentationID) {
            AccessibilityNotification.Announcement(message).post()
        }
        .task(id: CountdownKey(presentationID: presentationID, voiceOverEnabled: voiceOverEnabled)) {
            guard staticProgress == nil else { return }

            var resetTransaction = Transaction()
            resetTransaction.disablesAnimations = true
            withTransaction(resetTransaction) {
                remainingFraction = 1.0
            }

            guard !voiceOverEnabled else { return }

            if reduceMotion {
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                remainingFraction = 0.0
                onDismiss?()
            } else {
                // Yield a frame so SwiftUI commits the reset to 1.0 before animating down to 0.0.
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.linear(duration: duration)) {
                    remainingFraction = 0.0
                }
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                onDismiss?()
            }
        }
    }

    private var countdownBar: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(ThemePalette.toastTrack)
                Rectangle()
                    .fill(ThemePalette.toastAccent)
                    .frame(width: max(0, geometry.size.width * displayedProgress))
            }
        }
        .frame(height: DesignMetrics.toastProgressHeight)
        .accessibilityHidden(true)
    }
}
