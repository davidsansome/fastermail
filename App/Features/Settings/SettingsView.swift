import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine
import UserNotifications

/// Full Settings sheet covering Account, Push/NSE Health, Mailbox Mode, Swipe Gestures,
/// Sending & Privacy, Offline Cache & Storage, and Theme & Palette inspection.
public struct SettingsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var storageStats: SettingsStorageStats = .empty
    @State private var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    @State private var isWorkerConfigExpanded: Bool = false
    @State private var isSignOutConfirmationPresented: Bool = false
    @State private var isClearCacheConfirmationPresented: Bool = false
    @State private var isSyncingNow: Bool = false
    @State private var workerURLDraft: String = ""
    @State private var workerURLDebounceTask: Task<Void, Never>?
    @State private var cacheTrimTask: Task<Void, Never>?
    @State private var hasPendingCacheTrim: Bool = false
    @State private var pushToggleTask: Task<Void, Never>?
    @State private var mailboxModeTask: Task<Void, Never>?
    @State private var isRevertingMailboxMode: Bool = false
    @State private var settingsErrorMessage: String?

    private static var cacheCapSliderRangeMB: ClosedRange<Double> {
        Double(AppSettings.attachmentCacheLimitRangeMB.lowerBound)...Double(AppSettings.attachmentCacheLimitRangeMB.upperBound)
    }

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                accountSection
                pushHealthSection
                mailboxModeSection
                swipeGesturesSection
                sendingAndPrivacySection
                offlineCacheSection
                appearanceSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(ThemePalette.backgroundSecondary)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(Typography.buttonLabel)
                        .foregroundStyle(ThemePalette.accent)
                        .accessibilityIdentifier("settings.doneButton")
                }
            }
            .alert("Sign Out?", isPresented: $isSignOutConfirmationPresented) {
                Button("Cancel", role: .cancel) {}
                Button("Sign Out", role: .destructive) {
                    Task {
                        await environment.signOut()
                        dismiss()
                    }
                }
            } message: {
                Text("You will need your Fastmail API token to sign back in. Local preferences will be preserved.")
            }
            .alert("Clear Attachment Cache?", isPresented: $isClearCacheConfirmationPresented) {
                Button("Cancel", role: .cancel) {}
                Button("Clear Cache", role: .destructive) {
                    let cache = environment.attachmentCache
                    Task {
                        await SettingsStorageStats.clearUnpinnedAttachments(cache)
                        await refreshStorageStats()
                    }
                }
            } message: {
                Text("Downloaded attachment files will be removed from this device and re-downloaded when opened.")
            }
            .alert(
                "Couldn't Update Setting",
                isPresented: Binding(
                    get: { settingsErrorMessage != nil },
                    set: { if !$0 { settingsErrorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { settingsErrorMessage = nil }
            } message: {
                Text(settingsErrorMessage ?? "")
            }
            .task(id: environment.dbChangeRevision) {
                await refreshStorageStats()
            }
            .task {
                workerURLDraft = settings.workerBaseURLString
                await refreshNotificationStatus()
                await refreshStorageStats()
            }
            .onChange(of: settings.workerBaseURLString) { _, newValue in
                if workerURLDraft != newValue && workerURLDebounceTask == nil {
                    workerURLDraft = newValue
                }
            }
            .onDisappear {
                workerURLDebounceTask?.cancel()
                workerURLDebounceTask = nil
                let pendingURL = workerURLDraft
                let pendingTrim = hasPendingCacheTrim
                hasPendingCacheTrim = false
                let targetCacheBytes = settings.attachmentCacheLimitBytes
                let env = environment
                let appSettings = settings
                Task { @MainActor in
                    await Self.applyWorkerURLIfChanged(pendingURL, settings: appSettings, environment: env)
                    if pendingTrim {
                        await SettingsStorageStats.enforceAttachmentCacheLimit(
                            env.attachmentCache,
                            maxBytes: targetCacheBytes
                        )
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.root")
    }

    // MARK: - 1. Account Section

    private var accountSection: some View {
        Section {
            HStack(spacing: DesignMetrics.spacingMD) {
                ZStack {
                    Circle()
                        .fill(ThemePalette.accentSubtle)
                        .frame(width: 46, height: 46)

                    Text(accountInitials)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(ThemePalette.accent)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text(displayName)
                        .font(Typography.messageHeaderTitle)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .lineLimit(1)

                    Text(accountSubtitle)
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.accountRow")

            HStack(spacing: DesignMetrics.spacingSM) {
                Circle()
                    .fill(syncStatusColor)
                    .frame(width: 9, height: 9)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text("Sync Status")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Text(syncStatusDescription)
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: DesignMetrics.spacingSM)

                Button {
                    guard !isSyncingNow else { return }
                    isSyncingNow = true
                    Task {
                        await environment.triggerSync()
                        await refreshStorageStats()
                        isSyncingNow = false
                    }
                } label: {
                    HStack(spacing: DesignMetrics.spacingXS) {
                        if isSyncingNow || isActivelySyncing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(ThemePalette.accent)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(Typography.labelPill)
                        }
                        Text("Sync Now")
                            .font(Typography.labelPill)
                    }
                    .foregroundStyle(ThemePalette.accent)
                    .padding(.horizontal, DesignMetrics.spacingMD)
                    .padding(.vertical, DesignMetrics.spacingXS + 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(ThemePalette.accentSubtle)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isSyncingNow || environment.syncEngine == nil)
                .accessibilityIdentifier("settings.syncNowButton")
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.syncStatusRow")

            if environment.queuedOutboxCount > 0 {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "tray.and.arrow.up")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.warning)
                        .frame(width: 22)

                    Text("Queued Outbox Changes")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)

                    Spacer()

                    Text("\(environment.queuedOutboxCount)")
                        .font(Typography.badge)
                        .foregroundStyle(ThemePalette.offlineBannerText)
                        .padding(.horizontal, DesignMetrics.spacingSM)
                        .padding(.vertical, DesignMetrics.spacingXXS + 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.offlineBannerBackground)
                        )
                }
                .listRowBackground(ThemePalette.backgroundElevated)
                .accessibilityIdentifier("settings.outboxCountRow")
            }

            Button {
                isSignOutConfirmationPresented = true
            } label: {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.subheadline)
                        .frame(width: 22)
                    Text("Sign Out")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(ThemePalette.destructive)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.signOutButton")
        } header: {
            sectionHeader("Account")
        }
    }

    // MARK: - 2. Push & Background Sync Health

    private var pushHealthSection: some View {
        @Bindable var bindableSettings = settings

        return Section {
            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: pushHealthPresentation.icon)
                    .font(.subheadline)
                    .foregroundStyle(pushHealthPresentation.color)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text("Push Notifications")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Text(pushHealthPresentation.detail)
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                }

                Spacer(minLength: DesignMetrics.spacingSM)

                if let actionLabel = pushHealthPresentation.actionLabel {
                    Button {
                        registerOrRetryPush()
                    } label: {
                        HStack(spacing: DesignMetrics.spacingXS) {
                            if environment.pushCoordinator.isRegistering {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(ThemePalette.accent)
                            }
                            Text(actionLabel)
                                .font(Typography.labelPill)
                        }
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, DesignMetrics.spacingSM)
                        .padding(.vertical, DesignMetrics.spacingXXS + 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.accentSubtle)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(environment.pushCoordinator.isRegistering)
                    .accessibilityIdentifier("settings.pushRegisterButton")
                }

                Text(pushHealthPresentation.badge)
                    .font(Typography.labelPill)
                    .foregroundStyle(pushHealthPresentation.badgeForeground)
                    .padding(.horizontal, DesignMetrics.spacingSM)
                    .padding(.vertical, DesignMetrics.spacingXXS + 1)
                    .background(
                        Capsule(style: .continuous)
                            .fill(pushHealthPresentation.badgeBackground)
                    )
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.pushStatusRow")

            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: "server.rack")
                    .font(.subheadline)
                    .foregroundStyle(settings.workerBaseURL != nil ? ThemePalette.success : ThemePalette.textTertiary)
                    .frame(width: 22)

                Text("Worker Endpoint")
                    .font(.subheadline)
                    .foregroundStyle(ThemePalette.textPrimary)

                Spacer(minLength: DesignMetrics.spacingSM)

                Text(workerStatusText)
                    .font(Typography.previewSnippet)
                    .foregroundStyle(settings.workerBaseURL != nil ? ThemePalette.textSecondary : ThemePalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.workerStatusRow")

            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: "clock.badge.checkmark")
                    .font(.subheadline)
                    .foregroundStyle(environment.lastSuccessfulNSEWriteAt != nil ? ThemePalette.accent : ThemePalette.textTertiary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text("Last Background Delivery")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Text(lastNSEWriteDescription)
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                }

                Spacer(minLength: 0)
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.lastNSEWriteRow")

            Toggle(isOn: $bindableSettings.notificationsEnabled) {
                Text("Enable Push Alerts")
                    .font(.subheadline)
                    .foregroundStyle(ThemePalette.textPrimary)
            }
            .tint(ThemePalette.accent)
            .onChange(of: settings.notificationsEnabled) { oldValue, newValue in
                guard oldValue != newValue else { return }
                handlePushAlertsToggle(enabled: newValue)
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.notificationsToggle")
        } header: {
            sectionHeader("Push & Background Sync Health")
        }
    }

    // MARK: - 3. Mailbox Mode

    private var mailboxModeSection: some View {
        @Bindable var bindableSettings = settings

        return Section {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                Picker("Mailbox Mode", selection: $bindableSettings.mailboxMode) {
                    Text("Labels").tag(MailboxMode.labels)
                    Text("Folders").tag(MailboxMode.folders)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.mailboxModePicker")
                .onChange(of: settings.mailboxMode) { oldMode, newMode in
                    guard !isRevertingMailboxMode, oldMode != newMode else { return }
                    persistMailboxMode(newMode, previousMode: oldMode)
                }

                Text(mailboxModeExplanation)
                    .font(Typography.previewSnippet)
                    .foregroundStyle(ThemePalette.textSecondary)
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
            .listRowBackground(ThemePalette.backgroundElevated)
        } header: {
            sectionHeader("Mailbox Mode")
        }
    }

    // MARK: - 4. Swipe Gestures Customization

    private var swipeGesturesSection: some View {
        @Bindable var bindableSettings = settings

        return Section {
            swipePickerRow(
                title: "Leading Swipe",
                selection: $bindableSettings.leadingSwipeAction,
                identifier: "settings.leadingSwipePicker"
            )

            swipePickerRow(
                title: "Trailing Primary",
                selection: $bindableSettings.trailingSwipeAction,
                identifier: "settings.trailingPrimarySwipePicker"
            )

            swipePickerRow(
                title: "Trailing Secondary",
                selection: $bindableSettings.trailingSecondarySwipeAction,
                identifier: "settings.trailingSecondarySwipePicker"
            )

            // Live color-coded swipe summary strip
            HStack(spacing: DesignMetrics.spacingSM) {
                swipePreviewBadge(label: "Left", action: settings.leadingSwipeAction)
                Spacer(minLength: 0)
                swipePreviewBadge(label: "Right 1", action: settings.trailingSwipeAction)
                swipePreviewBadge(label: "Right 2", action: settings.trailingSecondarySwipeAction)
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.swipePreviewStrip")
        } header: {
            sectionHeader("Swipe Gestures")
        }
    }

    private func swipePickerRow(
        title: String,
        selection: Binding<SwipeAction>,
        identifier: String
    ) -> some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            swipeIconBadge(for: selection.wrappedValue)

            Picker(title, selection: selection) {
                ForEach(SwipeAction.allCases) { action in
                    Label(swipeDisplayTitle(for: action), systemImage: action.systemImage)
                        .tag(action)
                }
            }
            .tint(ThemePalette.textSecondary)
            .foregroundStyle(ThemePalette.textPrimary)
            .accessibilityIdentifier(identifier)
        }
        .listRowBackground(ThemePalette.backgroundElevated)
    }

    private func swipeIconBadge(for action: SwipeAction) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                .fill(swipeColor(for: action))
                .frame(width: 28, height: 28)

            Image(systemName: action.systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(action == .none ? ThemePalette.textSecondary : ThemePalette.onSwipeAction)
        }
        .accessibilityHidden(true)
    }

    private func swipePreviewBadge(label: String, action: SwipeAction) -> some View {
        HStack(spacing: DesignMetrics.spacingXS) {
            Image(systemName: action.systemImage)
                .font(Typography.labelPill)
            Text(shortSwipeLabel(for: action))
                .font(Typography.labelPill)
                .lineLimit(1)
        }
        .foregroundStyle(action == .none ? ThemePalette.textSecondary : ThemePalette.onSwipeAction)
        .padding(.horizontal, DesignMetrics.spacingSM)
        .padding(.vertical, DesignMetrics.spacingXS)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                .fill(swipeColor(for: action))
        )
        .accessibilityLabel("\(label): \(swipeDisplayTitle(for: action))")
    }

    // MARK: - 5. Sending & Privacy

    private var sendingAndPrivacySection: some View {
        @Bindable var bindableSettings = settings

        let undoBinding = Binding<Double>(
            get: { Double(settings.undoSendDelaySeconds) },
            set: { settings.undoSendDelaySeconds = Int($0.rounded()) }
        )

        return Section {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                HStack {
                    Text("Undo Send Delay")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Spacer()
                    Text("\(settings.undoSendDelaySeconds)s")
                        .font(Typography.badge)
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, DesignMetrics.spacingSM)
                        .padding(.vertical, DesignMetrics.spacingXXS + 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.accentSubtle)
                        )
                        .accessibilityIdentifier("settings.undoDelayValue")
                }

                Slider(
                    value: undoBinding,
                    in: Double(AppSettings.undoSendDelayRange.lowerBound)...Double(AppSettings.undoSendDelayRange.upperBound),
                    step: 1
                )
                .tint(ThemePalette.accent)
                .accessibilityLabel("Undo Send Delay")
                .accessibilityValue("\(settings.undoSendDelaySeconds) seconds")
                .accessibilityIdentifier("settings.undoDelaySlider")

                HStack {
                    Text("5s")
                        .font(Typography.monoCaption)
                        .foregroundStyle(ThemePalette.textTertiary)
                    Spacer()
                    Text("20s")
                        .font(Typography.monoCaption)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
            .listRowBackground(ThemePalette.backgroundElevated)

            Toggle(isOn: $bindableSettings.trackerBlockingEnabled) {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text("Smart Tracker Blocking")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Text("Strips known email tracking pixels before rendering.")
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
            }
            .tint(ThemePalette.accent)
            .onChange(of: settings.trackerBlockingEnabled) { _, _ in
                Task {
                    await environment.reconfigureContentRuleList()
                }
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.trackerBlockingToggle")

            Toggle(isOn: $bindableSettings.imageProxyEnabled) {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text("Safe Image Proxy")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Text("Routes remote images through your Cloudflare Worker to hide your IP.")
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
            }
            .tint(ThemePalette.accent)
            .onChange(of: settings.imageProxyEnabled) { _, _ in
                Task {
                    await environment.reconfigureContentRuleList()
                }
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.imageProxyToggle")

            Toggle(isOn: $bindableSettings.confirmBeforeDelete) {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text("Confirm Before Delete")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Text("Ask before moving conversations to Trash.")
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
            }
            .tint(ThemePalette.accent)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.confirmBeforeDeleteToggle")

            DisclosureGroup(isExpanded: $isWorkerConfigExpanded) {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                    Text("Worker Base URL")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)

                    TextField("https://fastermail-worker.example.workers.dev", text: $workerURLDraft)
                        .font(Typography.monoCaption)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .submitLabel(.done)
                        .padding(.horizontal, DesignMetrics.spacingMD)
                        .frame(minHeight: DesignMetrics.minimumTapTarget)
                        .background(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                                .fill(ThemePalette.backgroundSecondary)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                        )
                        .onSubmit {
                            workerURLDebounceTask?.cancel()
                            workerURLDebounceTask = nil
                            let submitted = workerURLDraft
                            Task {
                                await Self.applyWorkerURLIfChanged(submitted, settings: settings, environment: environment)
                            }
                        }
                        .onChange(of: workerURLDraft) { _, newValue in
                            scheduleWorkerURLCommit(newValue)
                        }
                        .accessibilityIdentifier("settings.workerURLField")

                    if !workerURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if let validURL = Self.validatedWorkerURL(from: workerURLDraft) {
                            Label("Valid endpoint (\(validURL.host ?? ""))", systemImage: "checkmark.circle.fill")
                                .font(Typography.previewSnippet)
                                .foregroundStyle(ThemePalette.success)
                        } else {
                            Label("Enter a valid https:// Worker URL", systemImage: "exclamationmark.triangle.fill")
                                .font(Typography.previewSnippet)
                                .foregroundStyle(ThemePalette.warning)
                        }
                    } else {
                        Text("Used for push notification delivery and safe image proxying.")
                            .font(Typography.previewSnippet)
                            .foregroundStyle(ThemePalette.textTertiary)
                    }
                }
                .padding(.top, DesignMetrics.spacingXS)
            } label: {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.accent)
                        .frame(width: 22)
                    Text("Worker & Image Proxy Configuration")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                }
            }
            .tint(ThemePalette.accent)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.workerConfigDisclosure")
        } header: {
            sectionHeader("Sending & Privacy")
        }
    }

    // MARK: - 6. Offline Cache & Storage

    private var offlineCacheSection: some View {
        let rangeMB = AppSettings.attachmentCacheLimitRangeMB
        let clampedSliderMB = min(
            max(Double(settings.attachmentCacheLimitMB), Double(rangeMB.lowerBound)),
            Double(rangeMB.upperBound)
        )
        let cacheCapBinding = Binding<Double>(
            get: { clampedSliderMB },
            set: { newValue in
                let stepped = Int((newValue / 50.0).rounded()) * 50
                let bounded = min(max(stepped, rangeMB.lowerBound), rangeMB.upperBound)
                settings.attachmentCacheLimitMB = bounded
                hasPendingCacheTrim = true
            }
        )

        let usageFraction: Double = {
            let cap = Double(max(settings.attachmentCacheLimitBytes, 1))
            return min(max(Double(storageStats.attachmentCacheBytes) / cap, 0), 1)
        }()

        return Section {
            HStack {
                Label {
                    Text("Cached Messages")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                } icon: {
                    Image(systemName: "envelope.fill")
                        .foregroundStyle(ThemePalette.accent)
                }
                Spacer()
                Text("\(storageStats.cachedEmailCount.formatted()) emails")
                    .font(Typography.timestamp)
                    .foregroundStyle(ThemePalette.textSecondary)
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.cachedEmailsStat")

            HStack {
                Label {
                    Text("SQLite Database")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                } icon: {
                    Image(systemName: "cylinder.split.1x2.fill")
                        .foregroundStyle(ThemePalette.accent)
                }
                Spacer()
                Text(SettingsStorageStats.formattedByteCount(storageStats.databaseBytes))
                    .font(Typography.timestamp)
                    .foregroundStyle(ThemePalette.textSecondary)
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.dbSizeStat")

            VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                HStack {
                    Label {
                        Text("Attachment Disk Cache")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.textPrimary)
                    } icon: {
                        Image(systemName: "paperclip")
                            .foregroundStyle(ThemePalette.accent)
                    }
                    Spacer()
                    Text("\(SettingsStorageStats.formattedByteCount(storageStats.attachmentCacheBytes))")
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.textSecondary)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(ThemePalette.badgeBackground)
                        Capsule(style: .continuous)
                            .fill(ThemePalette.accent)
                            .frame(width: max(usageFraction > 0 ? 6 : 0, proxy.size.width * usageFraction))
                    }
                }
                .frame(height: 5)
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.attachmentCacheStat")

            VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                HStack {
                    Text("Attachment Cache Limit")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                    Spacer()
                    Text(SettingsStorageStats.formattedCacheCap(megabytes: settings.attachmentCacheLimitMB))
                        .font(Typography.badge)
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, DesignMetrics.spacingSM)
                        .padding(.vertical, DesignMetrics.spacingXXS + 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.accentSubtle)
                        )
                        .accessibilityIdentifier("settings.cacheCapValue")
                }

                Slider(
                    value: cacheCapBinding,
                    in: Self.cacheCapSliderRangeMB,
                    step: 50,
                    onEditingChanged: { isEditing in
                        if !isEditing {
                            applyAttachmentCacheLimit()
                        }
                    }
                )
                .tint(ThemePalette.accent)
                .accessibilityLabel("Attachment Cache Limit")
                .accessibilityValue(SettingsStorageStats.formattedCacheCap(megabytes: settings.attachmentCacheLimitMB))
                .accessibilityIdentifier("settings.cacheCapSlider")

                HStack {
                    Text(SettingsStorageStats.formattedCacheCap(megabytes: rangeMB.lowerBound))
                        .font(Typography.monoCaption)
                        .foregroundStyle(ThemePalette.textTertiary)
                    Spacer()
                    Text(SettingsStorageStats.formattedCacheCap(megabytes: rangeMB.upperBound))
                        .font(Typography.monoCaption)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
            .listRowBackground(ThemePalette.backgroundElevated)

            Button {
                isClearCacheConfirmationPresented = true
            } label: {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "trash")
                        .font(.subheadline)
                        .frame(width: 22)
                    Text("Clear Attachment Cache")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(ThemePalette.destructive)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.clearCacheButton")
        } header: {
            sectionHeader("Offline Cache & Storage")
        }
    }

    // MARK: - 7. Appearance & Theme

    private var appearanceSection: some View {
        Section {
            NavigationLink {
                ThemePreviewView(accessibilityIdentifier: "settings.themePreview")
                    .navigationTitle("Theme & Palette")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                HStack(spacing: DesignMetrics.spacingMD) {
                    Image(systemName: "paintpalette.fill")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.accent)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                        Text("Theme & Palette")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.textPrimary)
                        Text("Light & Dark tokens and 12 label colors")
                            .font(Typography.previewSnippet)
                            .foregroundStyle(ThemePalette.textSecondary)
                    }

                    Spacer(minLength: DesignMetrics.spacingSM)

                    HStack(spacing: -4) {
                        ForEach([0, 2, 3, 5], id: \.self) { index in
                            Circle()
                                .fill(ThemePalette.labelColor(at: index).foreground.color)
                                .frame(width: 12, height: 12)
                                .overlay(
                                    Circle()
                                        .strokeBorder(ThemePalette.backgroundElevated, lineWidth: 1.5)
                                )
                        }
                    }
                    .accessibilityHidden(true)
                }
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.themePreviewLink")
        } header: {
            sectionHeader("Appearance & Theme")
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Typography.sectionHeader)
            .foregroundStyle(ThemePalette.textTertiary)
    }

    private var displayName: String {
        if let name = environment.accountDisplayName, !name.isEmpty {
            return name
        }
        return environment.accountEmail ?? "Fastermail Account"
    }

    private var accountSubtitle: String {
        guard let email = environment.accountEmail, !email.isEmpty else {
            return "Not signed in"
        }
        if displayName.caseInsensitiveCompare(email) == .orderedSame {
            return "Fastmail Account"
        }
        return email
    }

    private var accountInitials: String {
        let source = displayName
        let words = source.split(whereSeparator: { $0.isWhitespace || $0 == "@" || $0 == "." })
        let letters = words.prefix(2).compactMap { $0.first }.map { String($0).uppercased() }
        return letters.isEmpty ? "FM" : letters.joined()
    }

    private var isActivelySyncing: Bool {
        switch environment.syncStatus {
        case .syncing, .bootstrapping:
            return true
        case .idle, .listening, .offline, .failed:
            return false
        }
    }

    private var syncStatusColor: Color {
        switch environment.syncStatus {
        case .listening, .idle:
            return ThemePalette.success
        case .syncing, .bootstrapping:
            return ThemePalette.accent
        case .offline:
            return ThemePalette.warning
        case .failed:
            return ThemePalette.destructive
        }
    }

    private var syncStatusDescription: String {
        switch environment.syncStatus {
        case .idle:
            return "Up to date"
        case .listening:
            return "Live push sync connected"
        case .syncing:
            return "Syncing changes…"
        case .bootstrapping(let completed, let total):
            if total > 0 {
                return "Initial sync (\(completed) / \(total))"
            }
            return "Bootstrapping mailbox…"
        case .offline:
            return "Offline — showing cached mail"
        case .failed(let reason):
            return "Sync error: \(reason)"
        }
    }

    private struct PushHealthPresentation {
        let icon: String
        let color: Color
        let badge: String
        let badgeForeground: Color
        let badgeBackground: Color
        let detail: String
        let actionLabel: String?
    }

    private var pushHealthPresentation: PushHealthPresentation {
        let isDebugLocalServer: Bool = {
            #if DEBUG
            if let url = environment.launchConfiguration.jmapSessionURL,
               let host = url.host?.lowercased(),
               host == "127.0.0.1" || host == "localhost" || host == "::1"
            {
                return true
            }
            #endif
            return false
        }()

        if isDebugLocalServer {
            return PushHealthPresentation(
                icon: "wrench.and.screwdriver.fill",
                color: ThemePalette.warning,
                badge: "Debug Mode",
                badgeForeground: ThemePalette.offlineBannerText,
                badgeBackground: ThemePalette.offlineBannerBackground,
                detail: "Connected to local JMAP test server",
                actionLabel: nil
            )
        }

        if !settings.notificationsEnabled {
            return PushHealthPresentation(
                icon: "bell.slash.fill",
                color: ThemePalette.textTertiary,
                badge: "Inactive",
                badgeForeground: ThemePalette.badgeText,
                badgeBackground: ThemePalette.badgeBackground,
                detail: "Push alerts paused in Settings",
                actionLabel: nil
            )
        }

        let health = environment.pushCoordinator.healthStatus
        switch health.state {
        case .active:
            return PushHealthPresentation(
                icon: "bell.badge.fill",
                color: ThemePalette.success,
                badge: "Registered",
                badgeForeground: ThemePalette.trackerPillText,
                badgeBackground: ThemePalette.trackerPillBackground,
                detail: "Zero-knowledge APNs relay active (\(health.apnsEnvironment.rawValue))",
                actionLabel: nil
            )
        case .registering, .pendingVerification:
            return PushHealthPresentation(
                icon: "bell.and.waves.left.and.right",
                color: ThemePalette.accent,
                badge: "Registering",
                badgeForeground: ThemePalette.accent,
                badgeBackground: ThemePalette.accentSubtle,
                detail: "Verifying encrypted JMAP push channel…",
                actionLabel: nil
            )
        case .degraded, .failed, .revoked:
            return PushHealthPresentation(
                icon: "exclamationmark.triangle.fill",
                color: ThemePalette.warning,
                badge: "Inactive",
                badgeForeground: ThemePalette.offlineBannerText,
                badgeBackground: ThemePalette.offlineBannerBackground,
                detail: health.lastError ?? "Push relay degraded — tap Retry to re-register",
                actionLabel: settings.workerBaseURL != nil ? "Retry" : nil
            )
        case .unregistered:
            if notificationAuthStatus == .denied {
                return PushHealthPresentation(
                    icon: "bell.slash.fill",
                    color: ThemePalette.destructive,
                    badge: "Not registered",
                    badgeForeground: ThemePalette.destructive,
                    badgeBackground: ThemePalette.backgroundSecondary,
                    detail: "Notifications denied in iOS Settings",
                    actionLabel: nil
                )
            }

            if settings.workerBaseURL == nil {
                return PushHealthPresentation(
                    icon: "bell.fill",
                    color: ThemePalette.warning,
                    badge: "Not registered",
                    badgeForeground: ThemePalette.offlineBannerText,
                    badgeBackground: ThemePalette.offlineBannerBackground,
                    detail: "Configure a Worker URL to enable push",
                    actionLabel: nil
                )
            }

            return PushHealthPresentation(
                icon: "bell.fill",
                color: ThemePalette.warning,
                badge: "Not registered",
                badgeForeground: ThemePalette.offlineBannerText,
                badgeBackground: ThemePalette.offlineBannerBackground,
                detail: notificationAuthStatus == .notDetermined
                    ? "Awaiting notification permission"
                    : "Push channel not yet registered",
                actionLabel: "Register"
            )
        }
    }

    private var workerStatusText: String {
        if let url = settings.workerBaseURL {
            return url.host ?? url.absoluteString
        }
        return "Not configured"
    }

    private var lastNSEWriteDescription: String {
        guard let date = environment.lastSuccessfulNSEWriteAt else {
            return "No background delivery yet"
        }
        let relative = Self.relativeDateFormatter.localizedString(for: date, relativeTo: Date())
        let clock = Self.exactTimeFormatter.string(from: date)
        return "\(relative) · \(clock)"
    }

    private var mailboxModeExplanation: String {
        switch settings.mailboxMode {
        case .labels:
            return "Labels mode lets each message belong to multiple labels simultaneously."
        case .folders:
            return "Folders mode keeps each message in a single folder when moved."
        }
    }

    private func swipeDisplayTitle(for action: SwipeAction) -> String {
        switch action {
        case .archive: "Archive"
        case .delete: "Delete"
        case .toggleRead: "Toggle Read"
        case .togglePin: "Toggle Pin"
        case .move: "Move / Label"
        case .none: "None"
        }
    }

    private func shortSwipeLabel(for action: SwipeAction) -> String {
        switch action {
        case .archive: "Archive"
        case .delete: "Delete"
        case .toggleRead: "Read"
        case .togglePin: "Pin"
        case .move: "Move"
        case .none: "None"
        }
    }

    private func swipeColor(for action: SwipeAction) -> Color {
        switch action {
        case .archive: ThemePalette.swipeArchive
        case .delete: ThemePalette.swipeDelete
        case .toggleRead: ThemePalette.swipeRead
        case .togglePin: ThemePalette.swipePin
        case .move: ThemePalette.swipeMove
        case .none: ThemePalette.badgeBackground
        }
    }

    private func scheduleWorkerURLCommit(_ draft: String) {
        workerURLDebounceTask?.cancel()
        workerURLDebounceTask = nil
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == settings.workerBaseURLString {
            return
        }
        workerURLDebounceTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await Self.applyWorkerURLIfChanged(draft, settings: settings, environment: environment)
            workerURLDebounceTask = nil
        }
    }

    private static func applyWorkerURLIfChanged(
        _ rawDraft: String,
        settings: AppSettings,
        environment: AppEnvironment
    ) async {
        let trimmed = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard !settings.workerBaseURLString.isEmpty else { return }
            settings.workerBaseURLString = ""
            await environment.reconfigureContentRuleList()
            return
        }

        guard let validURL = validatedWorkerURL(from: trimmed) else {
            return
        }
        let normalized = validURL.absoluteString
        guard settings.workerBaseURLString != normalized else { return }
        settings.workerBaseURLString = normalized
        await environment.reconfigureContentRuleList()
    }

    private static func validatedWorkerURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            return nil
        }

        if scheme == "https" {
            return components.url
        }

        #if DEBUG
        if scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]") {
            return components.url
        }
        #endif

        return nil
    }

    private func applyAttachmentCacheLimit() {
        hasPendingCacheTrim = false
        let cache = environment.attachmentCache
        let targetBytes = settings.attachmentCacheLimitBytes
        cacheTrimTask?.cancel()
        cacheTrimTask = Task {
            await SettingsStorageStats.enforceAttachmentCacheLimit(cache, maxBytes: targetBytes)
            guard !Task.isCancelled else { return }
            await refreshStorageStats()
        }
    }

    private func handlePushAlertsToggle(enabled: Bool) {
        pushToggleTask?.cancel()
        pushToggleTask = Task {
            if enabled {
                await refreshNotificationStatus()
                guard !Task.isCancelled else { return }
                if notificationAuthStatus == .notDetermined {
                    _ = await environment.pushCoordinator.requestNotificationAuthorization()
                    await refreshNotificationStatus()
                }
                guard !Task.isCancelled else { return }
                await environment.pushCoordinator.ensurePushRegisteredAndRenewed(force: true)
                await refreshNotificationStatus()
            } else {
                await environment.pushCoordinator.unregisterPushOnSignOut()
                guard !Task.isCancelled else { return }
                await refreshNotificationStatus()
            }
        }
    }

    private func registerOrRetryPush() {
        pushToggleTask?.cancel()
        pushToggleTask = Task {
            await refreshNotificationStatus()
            guard !Task.isCancelled else { return }
            if notificationAuthStatus == .notDetermined {
                _ = await environment.pushCoordinator.requestNotificationAuthorization()
                await refreshNotificationStatus()
            }
            guard !Task.isCancelled else { return }
            await environment.pushCoordinator.ensurePushRegisteredAndRenewed(force: true)
            await refreshNotificationStatus()
        }
    }

    private func persistMailboxMode(_ mode: MailboxMode, previousMode: MailboxMode) {
        guard let accountId = environment.accountId else { return }
        let database = environment.database
        mailboxModeTask?.cancel()
        mailboxModeTask = Task {
            do {
                let didUpdate = try await database.writer.write { db -> Bool in
                    let existing = try String.fetchOne(
                        db,
                        sql: "SELECT mailboxMode FROM accounts WHERE accountId = ?",
                        arguments: [accountId]
                    )
                    if existing == mode.rawValue {
                        return false
                    }
                    try db.execute(
                        sql: "UPDATE accounts SET mailboxMode = ?, updatedAt = ? WHERE accountId = ?",
                        arguments: [mode.rawValue, Date().timeIntervalSince1970, accountId]
                    )
                    return true
                }
                guard !Task.isCancelled else { return }
                if didUpdate {
                    DarwinNotifier.shared.postDatabaseDidChange()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                isRevertingMailboxMode = true
                settings.mailboxMode = previousMode
                isRevertingMailboxMode = false
                settingsErrorMessage = "Couldn't save mailbox mode: \(error.localizedDescription)"
            }
        }
    }

    private func refreshStorageStats() async {
        storageStats = await SettingsStorageStats.load(
            database: environment.database,
            accountId: environment.accountId,
            attachmentCache: environment.attachmentCache
        )
    }

    private func refreshNotificationStatus() async {
        let notifSettings = await UNUserNotificationCenter.current().notificationSettings()
        notificationAuthStatus = notifSettings.authorizationStatus
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private static let exactTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()
}
