import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine

/// Full Settings sheet covering Account, Notifications, Mailbox Mode, Swipe Gestures,
/// Sending & Privacy, Offline Cache & Storage, and Appearance.
public struct SettingsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var storageStats: SettingsStorageStats = .empty
    @State private var isSignOutConfirmationPresented: Bool = false
    @State private var isPreparingSignOut = false
    /// `nil` if it couldn't be told.
    @State private var unsentWork: UnsentWork?
    @State private var isClearCacheConfirmationPresented: Bool = false
    @State private var isSyncingNow: Bool = false
    @State private var cacheTrimTask: Task<Void, Never>?
    @State private var hasPendingCacheTrim: Bool = false
    @State private var pushToggleTask: Task<Void, Never>?
    @State private var pendingPushToggleDesiredState: Bool?
    @State private var lastAppliedPushState: Bool?
    @State private var isNotificationsDeniedAlertPresented: Bool = false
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
                notificationsSection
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
                Button(unsentWork?.isEmpty == true ? "Sign Out" : "Delete and Sign Out", role: .destructive) {
                    Task {
                        await environment.signOut()
                        dismiss()
                    }
                }
            } message: {
                if unsentWork == nil {
                    Text("Couldn't check for unsent mail. Anything not yet sent or saved will be deleted for good.")
                } else if let warning = unsentWork?.warning {
                    Text("\(warning) Signing out deletes this from your device for good.")
                } else {
                    Text("All mail is removed from this device. You will need your Fastmail API token to sign back in. Preferences are kept.")
                }
            }
            .overlay {
                if environment.isSigningOut {
                    ProgressView("Signing Out…")
                        .padding(DesignMetrics.spacingLG)
                        .background(ThemePalette.backgroundElevated, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("settings.signingOut")
                }
            }
            // Nothing may race the send that comes before a sign-out.
            .disabled(isPreparingSignOut || environment.isSigningOut)
            .interactiveDismissDisabled(isPreparingSignOut || environment.isSigningOut)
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
            .alert("Notifications Disabled", isPresented: $isNotificationsDeniedAlertPresented) {
                Button("Cancel", role: .cancel) {}
                #if canImport(UIKit)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                #endif
            } message: {
                Text("Allow notifications for Fastermail in iOS Settings to enable push alerts.")
            }
            .task(id: environment.accountId) {
                await followStorageStats()
            }
            .task {
                lastAppliedPushState = settings.notificationsEnabled
                await refreshStorageStats()
                await environment.pushCoordinator.refreshPushHealthIfRegistered()
            }
            .onDisappear {
                let pendingTrim = hasPendingCacheTrim
                hasPendingCacheTrim = false
                let targetCacheBytes = settings.attachmentCacheLimitBytes
                let env = environment
                if pendingTrim {
                    Task { @MainActor in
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
                isPreparingSignOut = true
                Task {
                    unsentWork = await environment.sendBeforeSignOut()
                    isPreparingSignOut = false
                    isSignOutConfirmationPresented = true
                }
            } label: {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.subheadline)
                        .frame(width: 22)
                    Text("Sign Out")
                        .font(.subheadline.weight(.medium))
                    if isPreparingSignOut {
                        Spacer()
                        ProgressView()
                    }
                }
                .foregroundStyle(ThemePalette.destructive)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPreparingSignOut)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.signOutButton")
        } header: {
            sectionHeader("Account")
        }
    }

    // MARK: - 2. Notifications

    private var notificationsSection: some View {
        @Bindable var bindableSettings = settings

        return Section {
            Toggle(isOn: $bindableSettings.notificationsEnabled) {
                Label {
                    Text("Push Notifications")
                        .font(.subheadline)
                        .foregroundStyle(ThemePalette.textPrimary)
                } icon: {
                    Image(systemName: "bell.badge")
                        .foregroundStyle(ThemePalette.accent)
                }
            }
            .tint(ThemePalette.accent)
            .onChange(of: settings.notificationsEnabled) { oldValue, newValue in
                guard oldValue != newValue else { return }
                handlePushToggle(enabled: newValue)
            }
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityIdentifier("settings.notificationsToggle")

            if settings.notificationsEnabled {
                pushStatusRow
            }
        } header: {
            sectionHeader("Notifications")
        }
    }

    private var pushStatusRow: some View {
        let health = environment.pushCoordinator.healthStatus

        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Status") {
                Text(health.statusLabel)
                    .foregroundStyle(health.isHealthy ? ThemePalette.textSecondary : Color.orange)
            }
            .font(.subheadline)
            .foregroundStyle(ThemePalette.textPrimary)

            if let detail = health.problemDetail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .textSelection(.enabled)
            }
        }
        .listRowBackground(ThemePalette.backgroundElevated)
        .accessibilityIdentifier("settings.pushStatus")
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
                title: "Left",
                directionSymbol: "arrow.left",
                selection: $bindableSettings.trailingSwipeAction,
                identifier: "settings.trailingPrimarySwipePicker"
            )

            swipePickerRow(
                title: "Left Secondary",
                directionSymbol: "arrow.left.to.line",
                selection: $bindableSettings.trailingSecondarySwipeAction,
                identifier: "settings.trailingSecondarySwipePicker"
            )

            swipePickerRow(
                title: "Right",
                directionSymbol: "arrow.right",
                selection: $bindableSettings.leadingSwipeAction,
                identifier: "settings.leadingSwipePicker"
            )

            // Live color-coded swipe summary strip
            HStack(spacing: DesignMetrics.spacingSM) {
                swipePreviewBadge(label: "Right", action: settings.leadingSwipeAction)
                Spacer(minLength: 0)
                swipePreviewBadge(label: "Left", action: settings.trailingSwipeAction)
                swipePreviewBadge(label: "Left Secondary", action: settings.trailingSecondarySwipeAction)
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
        directionSymbol: String,
        selection: Binding<SwipeAction>,
        identifier: String
    ) -> some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            swipeDirectionBadge(symbol: directionSymbol, action: selection.wrappedValue)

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

    private func swipeDirectionBadge(symbol: String, action: SwipeAction) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                .fill(swipeColor(for: action))
                .frame(width: 28, height: 28)

            Image(systemName: symbol)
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
                    Text("Routes remote images through a privacy proxy to hide your IP.")
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
            }
            .tint(ThemePalette.accent)
            .onChange(of: settings.imageProxyEnabled) { _, _ in
                Task {
                    await environment.reconfigureContentRuleList()
                    await environment.pushCoordinator.fetchProxyKeyIfNeeded(.settingChanged)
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

    // MARK: - 7. Appearance

    private var appearanceSection: some View {
        Section {
            HStack(spacing: DesignMetrics.spacingMD) {
                ForEach(AppearanceMode.allCases) { mode in
                    appearanceOptionButton(for: mode)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesignMetrics.spacingSM)
            .listRowBackground(ThemePalette.backgroundElevated)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.appearancePicker")
        } header: {
            sectionHeader("Appearance")
        }
    }

    private func appearanceOptionButton(for mode: AppearanceMode) -> some View {
        let isSelected = settings.appearanceMode == mode

        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                settings.appearanceMode = mode
            }
        } label: {
            VStack(spacing: DesignMetrics.spacingSM) {
                ZStack(alignment: .bottomTrailing) {
                    appearancePreviewSquare(for: mode)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: 96)
                        .clipShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .strokeBorder(
                                    isSelected ? ThemePalette.accent : ThemePalette.borderSubtle,
                                    lineWidth: isSelected ? 2.5 : 1
                                )
                        )

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(ThemePalette.accent, ThemePalette.backgroundElevated)
                            .padding(5)
                            .accessibilityHidden(true)
                    }
                }

                Text(mode.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? ThemePalette.accent : ThemePalette.textPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("settings.appearance.\(mode.rawValue)")
    }

    @ViewBuilder
    private func appearancePreviewSquare(for mode: AppearanceMode) -> some View {
        switch mode {
        case .light:
            appearanceMockCanvas(isDark: false)
        case .dark:
            appearanceMockCanvas(isDark: true)
        case .system:
            GeometryReader { proxy in
                let halfWidth = proxy.size.width / 2
                ZStack(alignment: .leading) {
                    appearanceMockCanvas(isDark: true)
                    appearanceMockCanvas(isDark: false)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .mask(
                            Rectangle()
                                .frame(width: halfWidth, height: proxy.size.height)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        )
                    Rectangle()
                        .fill(ThemePalette.borderSubtle)
                        .frame(width: 1, height: proxy.size.height)
                        .offset(x: halfWidth - 0.5)
                }
            }
        }
    }

    private func appearanceMockCanvas(isDark: Bool) -> some View {
        let bg = isDark
            ? Color(red: 0.10, green: 0.11, blue: 0.14)
            : Color(red: 0.95, green: 0.96, blue: 0.98)
        let card = isDark
            ? Color(red: 0.16, green: 0.17, blue: 0.21)
            : Color.white
        let primaryLine = isDark
            ? Color(red: 0.85, green: 0.87, blue: 0.91)
            : Color(red: 0.20, green: 0.23, blue: 0.29)
        let secondaryLine = isDark
            ? Color(red: 0.45, green: 0.48, blue: 0.55)
            : Color(red: 0.68, green: 0.71, blue: 0.77)
        let accentDot = isDark
            ? Color(red: 0.36, green: 0.62, blue: 1.0)
            : Color(red: 0.14, green: 0.44, blue: 0.95)

        return ZStack {
            bg
            VStack(spacing: 6) {
                // Mini top bar
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(primaryLine.opacity(0.7))
                        .frame(width: 24, height: 4)
                    Spacer()
                    Circle()
                        .fill(accentDot)
                        .frame(width: 6, height: 6)
                }

                // Mini message card 1
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(accentDot)
                            .frame(width: 5, height: 5)
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(primaryLine)
                            .frame(height: 4)
                    }
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(secondaryLine)
                        .frame(height: 3.5)
                        .padding(.trailing, 10)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(card))

                // Mini message card 2
                VStack(alignment: .leading, spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(primaryLine.opacity(0.75))
                        .frame(height: 4)
                        .padding(.trailing, 8)
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(secondaryLine)
                        .frame(height: 3.5)
                        .padding(.trailing, 16)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(card))
            }
            .padding(8)
        }
        .accessibilityHidden(true)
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
        case .syncing(let progress):
            if let progress, progress.total > 0 {
                let suffix = progress.hasMore ? "+" : ""
                return "Syncing (\(progress.completed) / \(progress.total)\(suffix))"
            }
            return "Syncing changes…"
        case .bootstrapping(let completed, let total):
            if total > 0 {
                return "Initial sync (\(completed) / \(total))"
            }
            return "Bootstrapping mailbox…"
        case .offline:
            return "Offline — showing cached mail"
        case .failed(_, needsSignIn: true):
            return "Sign-in expired"
        case .failed(let reason, _):
            return "Sync error: \(reason)"
        }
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

    private func handlePushToggle(enabled: Bool) {
        if enabled == lastAppliedPushState && pendingPushToggleDesiredState == nil && pushToggleTask == nil {
            return
        }
        pendingPushToggleDesiredState = enabled
        guard pushToggleTask == nil else { return }

        pushToggleTask = Task {
            defer { pushToggleTask = nil }
            while let desired = pendingPushToggleDesiredState {
                pendingPushToggleDesiredState = nil
                if desired == lastAppliedPushState {
                    continue
                }
                if desired {
                    let outcome = await environment.pushCoordinator.enablePushNotifications()
                    if outcome == .denied {
                        lastAppliedPushState = false
                        isNotificationsDeniedAlertPresented = true
                    } else {
                        lastAppliedPushState = true
                    }
                } else {
                    await environment.pushCoordinator.disablePushNotifications()
                    lastAppliedPushState = false
                }
            }
        }
    }

    private func persistMailboxMode(_ mode: MailboxMode, previousMode: MailboxMode) {
        guard let accountId = environment.accountId else { return }
        let database = environment.database
        mailboxModeTask?.cancel()
        mailboxModeTask = Task {
            do {
                try await database.writer.write { db in
                    let existing = try String.fetchOne(
                        db,
                        sql: "SELECT mailboxMode FROM accounts WHERE accountId = ?",
                        arguments: [accountId]
                    )
                    guard existing != mode.rawValue else { return }
                    try db.execute(
                        sql: "UPDATE accounts SET mailboxMode = ?, updatedAt = ? WHERE accountId = ?",
                        arguments: [mode.rawValue, Date().timeIntervalSince1970, accountId]
                    )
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

    /// The counts of stored mail are what changes while Settings is open.
    private func followStorageStats() async {
        let accountId = environment.accountId ?? ""
        await follow(environment.database.reader) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails WHERE accountId = ?", arguments: [accountId]) ?? 0
        } onChange: { _ in
            await refreshStorageStats()
        }
    }

    private func refreshStorageStats() async {
        storageStats = await SettingsStorageStats.load(
            database: environment.database,
            accountId: environment.accountId,
            attachmentCache: environment.attachmentCache
        )
    }
}
