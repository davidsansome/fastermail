import DesignSystem
import SwiftUI

/// Sheet allowing the user to schedule a message for later delivery (`HOLDUNTIL`),
/// with quick presets clamped to the server session's `maxDelayedSend` plus a custom `DatePicker`.
struct ScheduledSendSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let maxDelayedSendSeconds: Int
    let supportsDelayedSend: Bool
    let onSchedule: (Date) -> Void

    @State private var customDate: Date

    init(
        maxDelayedSendSeconds: Int,
        supportsDelayedSend: Bool,
        now: Date = Date(),
        onSchedule: @escaping (Date) -> Void
    ) {
        self.maxDelayedSendSeconds = maxDelayedSendSeconds
        self.supportsDelayedSend = supportsDelayedSend
        self.onSchedule = onSchedule

        let defaultCustom = now.addingTimeInterval(3600)
        if maxDelayedSendSeconds > 0 {
            let maxAllowed = now.addingTimeInterval(TimeInterval(maxDelayedSendSeconds))
            _customDate = State(initialValue: min(defaultCustom, maxAllowed))
        } else {
            _customDate = State(initialValue: defaultCustom)
        }
    }

    private var minAllowedDate: Date {
        Date().addingTimeInterval(120)
    }

    private var maxAllowedDate: Date {
        let now = Date()
        if maxDelayedSendSeconds > 0 {
            return now.addingTimeInterval(TimeInterval(maxDelayedSendSeconds))
        }
        return now.addingTimeInterval(30 * 24 * 3600)
    }

    private var presets: [ScheduledSendPreset] {
        ScheduledSendPreset.presets(
            now: Date(),
            maxDelayedSendSeconds: maxDelayedSendSeconds,
            dates: environment.dates.display
        )
    }

    private var maxWindowDescription: String? {
        guard maxDelayedSendSeconds > 0 else { return nil }
        let days = maxDelayedSendSeconds / 86_400
        if days >= 1 {
            return "Server allows scheduling up to \(days) \(days == 1 ? "day" : "days") ahead."
        }
        let hours = max(1, maxDelayedSendSeconds / 3600)
        return "Server allows scheduling up to \(hours) \(hours == 1 ? "hour" : "hours") ahead."
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingLG) {
                    if !supportsDelayedSend {
                        HStack(spacing: DesignMetrics.spacingMD) {
                            Image(systemName: "clock.badge.exclamationmark")
                                .font(.title3)
                                .foregroundStyle(ThemePalette.warning)
                            Text("This mail server does not advertise delayed send support.")
                                .font(Typography.emptyStateBody)
                                .foregroundStyle(ThemePalette.textSecondary)
                        }
                        .padding(DesignMetrics.spacingMD)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .fill(ThemePalette.offlineBannerBackground)
                        )
                    } else {
                        // Quick Presets
                        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                            Text("QUICK PRESETS")
                                .font(Typography.sectionHeader)
                                .foregroundStyle(ThemePalette.textTertiary)
                                .padding(.horizontal, DesignMetrics.spacingXS)

                            VStack(spacing: DesignMetrics.spacingSM) {
                                ForEach(presets) { preset in
                                    Button {
                                        let freshDate = ScheduledSendPreset.resolvedDate(
                                            forPresetId: preset.id,
                                            now: Date(),
                                            maxDelayedSendSeconds: maxDelayedSendSeconds,
                                            dates: environment.dates.display
                                        )
                                        onSchedule(freshDate)
                                        dismiss()
                                    } label: {
                                        HStack(spacing: DesignMetrics.spacingMD) {
                                            Image(systemName: preset.systemImage)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(ThemePalette.accent)
                                                .frame(width: 28, height: 28)
                                                .background(
                                                    Circle()
                                                        .fill(ThemePalette.accentSubtle)
                                                )

                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(preset.title)
                                                    .font(Typography.messageHeaderTitle)
                                                    .foregroundStyle(ThemePalette.textPrimary)
                                                Text(preset.subtitle)
                                                    .font(Typography.messageHeaderValue)
                                                    .foregroundStyle(ThemePalette.textSecondary)
                                            }

                                            Spacer()

                                            Image(systemName: "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(ThemePalette.textTertiary)
                                        }
                                        .padding(.horizontal, DesignMetrics.spacingMD)
                                        .padding(.vertical, DesignMetrics.spacingSM + 2)
                                        .frame(minHeight: DesignMetrics.minimumTapTarget)
                                        .background(
                                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                                .fill(ThemePalette.backgroundSecondary)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("compose.schedulePreset.\(preset.id)")
                                }
                            }
                        }

                        // Custom Date & Time Picker
                        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                            Text("CUSTOM DATE & TIME")
                                .font(Typography.sectionHeader)
                                .foregroundStyle(ThemePalette.textTertiary)
                                .padding(.horizontal, DesignMetrics.spacingXS)

                            VStack(spacing: DesignMetrics.spacingMD) {
                                DatePicker(
                                    "Send at",
                                    selection: $customDate,
                                    in: minAllowedDate...maxAllowedDate,
                                    displayedComponents: [.date, .hourAndMinute]
                                )
                                .datePickerStyle(.compact)
                                .tint(ThemePalette.accent)
                                .foregroundStyle(ThemePalette.textPrimary)
                                .accessibilityIdentifier("compose.scheduleDatePicker")

                                Button {
                                    let now = Date()
                                    let minDate = now.addingTimeInterval(120)
                                    let maxDate = maxDelayedSendSeconds > 0
                                        ? now.addingTimeInterval(TimeInterval(maxDelayedSendSeconds))
                                        : now.addingTimeInterval(30 * 24 * 3600)
                                    let clamped = min(max(customDate, minDate), maxDate)
                                    onSchedule(clamped)
                                    dismiss()
                                } label: {
                                    HStack(spacing: DesignMetrics.spacingSM) {
                                        Image(systemName: "clock.badge.checkmark")
                                            .font(.subheadline.weight(.semibold))
                                        Text("Schedule Send")
                                            .font(Typography.buttonLabel)
                                    }
                                    .foregroundStyle(ThemePalette.onAccent)
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: DesignMetrics.minimumTapTarget)
                                    .background(
                                        RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                            .fill(ThemePalette.accent)
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("compose.scheduleConfirmButton")
                            }
                            .padding(DesignMetrics.spacingMD)
                            .background(
                                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                    .fill(ThemePalette.backgroundSecondary)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                    .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                            )
                        }

                        if let maxWindowDescription {
                            Text(maxWindowDescription)
                                .font(Typography.attachmentMeta)
                                .foregroundStyle(ThemePalette.textTertiary)
                                .padding(.horizontal, DesignMetrics.spacingXS)
                        }
                    }
                }
                .padding(DesignMetrics.spacingLG)
            }
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle("Schedule Send")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(ThemePalette.accent)
                    .accessibilityIdentifier("compose.scheduleCancelButton")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.scheduledSheet")
    }
}
