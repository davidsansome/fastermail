import Foundation
import JMAPClient
import Observation
import Storage
import SyncEngine
@preconcurrency import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Coordinates Push Notifications (APNs token lifecycle, two-step zero-knowledge Cloudflare Worker +
/// JMAP `PushSubscription` registration, interactive notification categories/actions, silent push
/// sync, and live push health for Settings) and `BGTaskScheduler` background sync tasks.
@Observable
@MainActor
public final class PushAndBackgroundCoordinator {
    /// Live push notification health snapshot observable by Settings and diagnostics UI.
    public private(set) var healthStatus: PushHealthStatus
    /// Current `UNUserNotificationCenter` authorization status.
    public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    /// Latest hex-encoded APNs device token delivered by iOS.
    public private(set) var deviceTokenHex: String?
    /// True while two-step push registration or renewal is actively in flight.
    public private(set) var isRegistering: Bool = false

    private static var didRegisterProcessBackgroundTasks = false
    private static weak var activeCoordinator: PushAndBackgroundCoordinator?

    private weak var environment: AppEnvironment?
    private var scheduler: BackgroundSyncScheduler?
    private var subscriptionManager: PushSubscriptionManager?
    private let actionHandler = NotificationActionHandler()
    private var notificationDelegateProxy: NotificationCenterDelegateProxy?
    private var didRegisterNotificationCenter = false
    private var lastBackgroundRenewalCheckAt: Date?
    private var activeSyncOrRegisterTask: Task<Void, Never>?
    private var pendingForceRegistration = false
    private var devBypassSecretProvider: () -> String?

    public init() {
        let env = APNsEnvironment.detectCurrent()
        self.healthStatus = PushHealthStatus(apnsEnvironment: env)
        self.devBypassSecretProvider = {
            #if DEBUG
            return ProcessInfo.processInfo.environment["FASTERMAIL_DEV_ATTEST_BYPASS"]
            #else
            return nil
            #endif
        }
    }

    /// Configures dependencies from `AppEnvironment` (called immediately by `AppEnvironment.makeLive()`).
    public func configure(environment: AppEnvironment) {
        self.environment = environment

        let authProvider = AppAttestWorkerAuthProvider(
            keychain: environment.keychain,
            devBypassSecret: devBypassSecretProvider()
        )
        self.subscriptionManager = PushSubscriptionManager(
            keychain: environment.keychain,
            authProvider: authProvider
        )

        if let storedToken = try? environment.keychain.string(forKey: PushKeychainKey.apnsDeviceToken),
           !storedToken.isEmpty
        {
            self.deviceTokenHex = storedToken
            self.healthStatus.hasDeviceToken = true
        }
        if let storedDeviceKey = try? environment.keychain.string(forKey: PushKeychainKey.workerDeviceKey),
           !storedDeviceKey.isEmpty,
           environment.settings.deviceProxyKey.isEmpty
        {
            environment.settings.deviceProxyKey = storedDeviceKey
        }

        Self.activeCoordinator = self
        self.scheduler = BackgroundSyncScheduler {
            let active = await MainActor.run { PushAndBackgroundCoordinator.activeCoordinator }
            // Proactively renew JMAP PushSubscriptions during BGProcessingTask / BGAppRefreshTask wakes.
            await active?.renewSubscriptionsInBackgroundIfDue()
            return await MainActor.run {
                active?.environment?.syncEngine
            }
        }
    }

    /// Injects a custom `PushSubscriptionManager` (for unit testing or custom worker/auth configurations).
    public func setSubscriptionManager(_ manager: PushSubscriptionManager) {
        self.subscriptionManager = manager
    }

    /// Registers `BGTaskScheduler` tasks (`refresh` and `maintenance`), configures notification
    /// categories (`"EMAIL_NOTIFICATION"`), attaches `UNUserNotificationCenterDelegate`, and triggers
    /// a proactive launch-time push subscription health/renewal check.
    public func registerBackgroundTasks() {
        registerNotificationCategoriesAndDelegate()

        if !Self.didRegisterProcessBackgroundTasks {
            Self.didRegisterProcessBackgroundTasks = true
            scheduler?.registerBackgroundTasks()
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshAuthorizationStatus()
            await self.checkAndRenewOnLaunchIfAuthenticated()
        }
    }

    /// Schedules `BGAppRefreshTask` and `BGProcessingTask` when entering background.
    public func scheduleBackgroundWork() {
        try? scheduler?.scheduleAppRefresh()
        try? scheduler?.scheduleMaintenance()
    }

    /// Submits an iOS 26 `BGContinuedProcessingTask` for initial 90-day bootstrap sync.
    public func scheduleInitialBootstrapIfNeeded(accountId: String) {
        if #available(iOS 26.0, *) {
            try? scheduler?.registerAndSubmitInitialBootstrap(accountId: accountId)
        }
    }

    // MARK: - Notification Authorization & Categories

    /// Registers the `"EMAIL_NOTIFICATION"` category (Archive, Mark Read, Delete with `.authenticationRequired`)
    /// and sets our delegate on `center`.
    public func registerNotificationCategoriesAndDelegate(
        on center: UNUserNotificationCenter = .current()
    ) {
        guard !didRegisterNotificationCenter else { return }
        didRegisterNotificationCenter = true

        EmailNotificationCategory.registerCategories(on: center)
        let proxy = NotificationCenterDelegateProxy(coordinator: self)
        self.notificationDelegateProxy = proxy
        center.delegate = proxy
    }

    /// Requests alert/badge/sound authorization from the user and registers for APNs remote notifications.
    @discardableResult
    public func requestNotificationAuthorization(
        on center: UNUserNotificationCenter = .current()
    ) async -> Bool {
        registerNotificationCategoriesAndDelegate(on: center)
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
            await refreshAuthorizationStatus(on: center)
            #if canImport(UIKit)
            if granted {
                UIApplication.shared.registerForRemoteNotifications()
            }
            #endif
            return granted
        } catch {
            await refreshAuthorizationStatus(on: center)
            return false
        }
    }

    /// Refreshes the cached `authorizationStatus` from `UNUserNotificationCenter`.
    public func refreshAuthorizationStatus(on center: UNUserNotificationCenter = .current()) async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    // MARK: - APNs Device Token & Silent Push Handlers

    /// Called by `UIApplicationDelegate.application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    /// Persists the rotated APNs token and runs two-step zero-knowledge registration if authenticated.
    public func didRegisterForRemoteNotifications(deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        didRegisterForRemoteNotifications(deviceTokenHex: hex)
    }

    /// Hex-string convenience entry point for APNs token registration and rotation.
    public func didRegisterForRemoteNotifications(deviceTokenHex hex: String) {
        let normalized = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        let storedLastRegistered = try? environment?.keychain.string(forKey: PushKeychainKey.lastRegisteredApnsToken)
        let rotated = (self.deviceTokenHex != nil && self.deviceTokenHex != normalized)
            || (storedLastRegistered != nil && storedLastRegistered != normalized)
        self.deviceTokenHex = normalized
        self.healthStatus.hasDeviceToken = true

        if let env = environment {
            // Store latest iOS-delivered APNs token separately from `lastRegisteredApnsToken`
            // (which `PushSubscriptionManager` writes ONLY after registration succeeds).
            try? env.keychain.setString(normalized, forKey: PushKeychainKey.apnsDeviceToken)
        }

        Task { @MainActor [weak self] in
            await self?.ensurePushRegisteredAndRenewed(force: rotated)
        }
    }

    /// Called by `UIApplicationDelegate.application(_:didFailToRegisterForRemoteNotificationsWithError:)`.
    public func didFailToRegisterForRemoteNotifications(error: Error) {
        healthStatus.lastError = error.localizedDescription
        if healthStatus.state == .registering {
            healthStatus.state = .failed
        }
    }

    /// Handles silent background pushes (`aps.content-available == 1`) from
    /// `UIApplicationDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    /// Triggers incremental delta sync via `SyncEngine` while keeping SQLite suspension safe.
    #if canImport(UIKit)
    public func handleRemoteNotification(userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let env = environment, let engine = env.syncEngine else {
            return .noData
        }

        let startedInBackground = UIApplication.shared.applicationState == .background
        if startedInBackground {
            env.database.resume()
        }
        defer {
            // Re-check applicationState at exit: NEVER suspend the DB if the user foregrounded the app mid-sync!
            if UIApplication.shared.applicationState == .background {
                env.database.suspend()
            }
        }

        do {
            let delta = try await engine.syncNow()
            env.refreshLocalMetrics()
            let hasChanges =
                delta.emailsCreatedOrUpdated > 0 ||
                delta.emailsDestroyed > 0 ||
                delta.mailboxesUpdated > 0 ||
                delta.mailboxesDestroyed > 0
            return hasChanges ? .newData : .noData
        } catch {
            return .failed
        }
    }
    #endif

    // MARK: - Two-Step Registration, Renewal & Live Push Health API (for Settings)

    private enum PushGateAction {
        case register(force: Bool)
        case renew(refreshHealthOnSuccess: Bool, surfaceErrors: Bool)
    }

    /// Runs two-step zero-knowledge push registration (or proactive renewal if already active).
    /// Serialized through one gated coordinator path with a pending `force` flag so token
    /// rotations arriving mid-flight are never dropped.
    public func ensurePushRegisteredAndRenewed(force: Bool = false) async {
        await runGatedPushAction(.register(force: force))
    }

    /// Fetches fresh live push health from `GET /push/status/:channelId` and JMAP `PushSubscription/get`.
    @discardableResult
    public func refreshPushHealth() async -> PushHealthStatus {
        guard let env = environment, let manager = subscriptionManager else {
            return healthStatus
        }
        let status = await manager.fetchPushHealth(
            workerBaseURL: env.settings.workerBaseURL,
            jmapClient: env.jmapClient,
            apnsEnvironment: APNsEnvironment.detectCurrent()
        )
        healthStatus = status
        return status
    }

    /// Cleans up JMAP subscriptions and deletes the Worker channel when signing out or disabling push.
    public func unregisterPushOnSignOut() async {
        pendingForceRegistration = false
        if let activeTask = activeSyncOrRegisterTask {
            activeTask.cancel()
            await activeTask.value
        }
        lastBackgroundRenewalCheckAt = nil

        guard let env = environment, let manager = subscriptionManager else { return }
        await manager.unregister(workerBaseURL: env.settings.workerBaseURL, jmapClient: env.jmapClient)
        env.settings.deviceProxyKey = ""
        healthStatus = PushHealthStatus(
            state: .unregistered,
            apnsEnvironment: APNsEnvironment.detectCurrent(),
            hasDeviceToken: !(deviceTokenHex?.isEmpty ?? true)
        )
    }

    /// Handles an interactive notification response (Archive, Mark Read, Delete, or tap-to-open).
    public func handleNotificationResponse(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) async {
        guard let env = environment else { return }
        await actionHandler.handle(
            actionIdentifier: actionIdentifier,
            userInfo: userInfo,
            environment: env
        )
    }

    // MARK: - Private Gated Registration & Renewal Helpers

    private func runGatedPushAction(_ action: PushGateAction) async {
        if let existingTask = activeSyncOrRegisterTask {
            if case .register(let force) = action, force {
                pendingForceRegistration = true
            }
            await existingTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isRegistering = true
            defer {
                self.isRegistering = false
                self.activeSyncOrRegisterTask = nil
            }

            await self.executePushAction(action)

            while self.pendingForceRegistration && !Task.isCancelled {
                self.pendingForceRegistration = false
                await self.executePushAction(.register(force: true))
            }
        }
        activeSyncOrRegisterTask = task
        await task.value
    }

    private func executePushAction(_ action: PushGateAction) async {
        guard let env = environment,
              env.isAuthenticated,
              env.settings.notificationsEnabled,
              let jmapClient = env.jmapClient,
              let workerBaseURL = env.settings.workerBaseURL,
              let manager = subscriptionManager
        else {
            return
        }

        switch action {
        case .register(let force):
            let token = deviceTokenHex ?? (try? env.keychain.string(forKey: PushKeychainKey.apnsDeviceToken))
            guard let token, !token.isEmpty else {
                healthStatus.hasDeviceToken = false
                return
            }

            healthStatus.state = .registering
            healthStatus.lastError = nil

            do {
                let result = try await manager.registerPush(
                    deviceTokenHex: token,
                    workerBaseURL: workerBaseURL,
                    jmapClient: jmapClient,
                    apnsEnvironment: APNsEnvironment.detectCurrent(),
                    force: force
                )
                // Keep in-memory settings mirror synced with Keychain without persisting to UserDefaults.
                env.settings.deviceProxyKey = result.deviceKey
                healthStatus = result.healthStatus
            } catch {
                healthStatus.state = .failed
                healthStatus.lastError = error.localizedDescription
                healthStatus.lastCheckedAt = Date()
            }

        case .renew(let refreshHealthOnSuccess, let surfaceErrors):
            do {
                let outcome = try await manager.checkAndRenewSubscriptionsIfNeeded(
                    workerBaseURL: workerBaseURL,
                    jmapClient: jmapClient,
                    apnsEnvironment: APNsEnvironment.detectCurrent()
                )
                if case .reRegistered(let result) = outcome {
                    env.settings.deviceProxyKey = result.deviceKey
                    healthStatus = result.healthStatus
                } else if refreshHealthOnSuccess {
                    _ = await refreshPushHealth()
                }
            } catch {
                if surfaceErrors {
                    healthStatus.lastError = error.localizedDescription
                    healthStatus.lastCheckedAt = Date()
                }
            }
        }
    }

    private func checkAndRenewOnLaunchIfAuthenticated() async {
        await runGatedPushAction(.renew(refreshHealthOnSuccess: true, surfaceErrors: true))
    }

    private func renewSubscriptionsInBackgroundIfDue() async {
        let now = Date()
        if let lastCheck = lastBackgroundRenewalCheckAt,
           now.timeIntervalSince(lastCheck) < 60 * 60
        {
            return
        }
        lastBackgroundRenewalCheckAt = now
        await runGatedPushAction(.renew(refreshHealthOnSuccess: false, surfaceErrors: false))
    }
}

// MARK: - UNUserNotificationCenterDelegate Bridge

private final class NotificationCenterDelegateProxy: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private weak var coordinator: PushAndBackgroundCoordinator?

    init(coordinator: PushAndBackgroundCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound, .badge]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let actionIdentifier = response.actionIdentifier
        let rawUserInfo = response.notification.request.content.userInfo
        var sendableUserInfo: [String: String] = [:]
        if let emailId = rawUserInfo["emailId"] as? String, !emailId.isEmpty {
            sendableUserInfo["emailId"] = emailId
        }
        if let threadId = rawUserInfo["threadId"] as? String, !threadId.isEmpty {
            sendableUserInfo["threadId"] = threadId
        }
        if let accountId = rawUserInfo["accountId"] as? String, !accountId.isEmpty {
            sendableUserInfo["accountId"] = accountId
        }

        if let coordinator {
            await coordinator.handleNotificationResponse(
                actionIdentifier: actionIdentifier,
                userInfo: sendableUserInfo
            )
        }
    }
}
