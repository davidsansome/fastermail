import Foundation
import JMAPClient
import Observation
import OSLog
import Storage
import SyncEngine
@preconcurrency import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Outcome of attempting to enable push notifications from Settings.
public enum PushEnableOutcome: Equatable, Sendable {
    case enabled
    case denied
}

/// Coordinates Push Notifications (APNs token lifecycle, two-step Cloudflare Worker +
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

    private static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "Push")
    private static var didRegisterProcessBackgroundTasks = false
    private static weak var activeCoordinator: PushAndBackgroundCoordinator?

    /// The currently active coordinator configured by `AppEnvironment.makeLive()`, used by `UIApplicationDelegate`
    /// to forward APNs device tokens, registration errors, and silent push notifications.
    public static var active: PushAndBackgroundCoordinator? { activeCoordinator }

    private weak var environment: AppEnvironment?
    private var scheduler: BackgroundSyncScheduler?
    private var subscriptionManager: PushSubscriptionManager?
    private let actionHandler = NotificationActionHandler()
    private let deliveredNotificationCleaner = DeliveredNotificationCleaner()
    private var notificationDelegateProxy: NotificationCenterDelegateProxy?
    private var didRegisterNotificationCenter = false
    private var lastBackgroundRenewalCheckAt: Date?
    private var activeSyncOrRegisterTask: Task<Void, Never>?
    private var proxyKeyTask: Task<Void, Never>?
    private var proxyKeyRetryTask: Task<Void, Never>?
    private var proxyKeyNotBefore: Date?
    private var proxyKeyFailures = 0
    /// From the start of a sign-out until the next account: no push registration, renewal or key request
    /// may start or go on, as each would leave something of the account behind.
    private var isStoppedForSignOut = false
    private var isUnregistering = false
    private var pendingForceRegistration = false
    private var devBypassSecretProvider: () -> String?
    private var registerForRemoteNotificationsHandler: @MainActor () -> Void
    private var unregisterForRemoteNotificationsHandler: @MainActor () -> Void
    private var authorizationStatusProvider: (@MainActor (UNUserNotificationCenter) async -> UNAuthorizationStatus)?
    private var requestAuthorizationProvider: (@MainActor (UNUserNotificationCenter) async throws -> Bool)?

    public init(
        registerForRemoteNotifications: (@MainActor () -> Void)? = nil,
        unregisterForRemoteNotifications: (@MainActor () -> Void)? = nil,
        authorizationStatusProvider: (@MainActor (UNUserNotificationCenter) async -> UNAuthorizationStatus)? = nil,
        requestAuthorizationProvider: (@MainActor (UNUserNotificationCenter) async throws -> Bool)? = nil
    ) {
        let env = APNsEnvironment.detectCurrent()
        self.healthStatus = PushHealthStatus(apnsEnvironment: env)
        self.devBypassSecretProvider = {
            #if DEBUG
            return ProcessInfo.processInfo.environment["FASTERMAIL_DEV_ATTEST_BYPASS"]
            #else
            return nil
            #endif
        }
        self.registerForRemoteNotificationsHandler = registerForRemoteNotifications ?? {
            #if canImport(UIKit)
            UIApplication.shared.registerForRemoteNotifications()
            #endif
        }
        self.unregisterForRemoteNotificationsHandler = unregisterForRemoteNotifications ?? {
            #if canImport(UIKit)
            UIApplication.shared.unregisterForRemoteNotifications()
            #endif
        }
        self.authorizationStatusProvider = authorizationStatusProvider
        self.requestAuthorizationProvider = requestAuthorizationProvider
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
        // Also pairs a key stored by an earlier build with its deviceId, before anything can replace that.
        if let stored = WorkerProxyKey.load(from: environment.keychain),
           environment.settings.deviceProxyKey.isEmpty
        {
            environment.settings.deviceProxyKey = stored.deviceKey
        }

        Self.activeCoordinator = self
        self.scheduler = BackgroundSyncScheduler {
            let (active, work) = await MainActor.run {
                let active = PushAndBackgroundCoordinator.activeCoordinator
                // The app may be suspended in memory, with the database closed.
                let work = active?.environment?.lifecycle.beginWork("FastermailBackgroundTask", holdsAssertion: false)
                return (active, work)
            }
            return BackgroundSyncSession(
                engine: {
                    // Proactively renew JMAP PushSubscriptions during BGProcessingTask / BGAppRefreshTask wakes.
                    await active?.renewSubscriptionsInBackgroundIfDue()
                    return await MainActor.run { active?.environment?.syncEngine }
                },
                end: {
                    guard let work else { return }
                    await active?.environment?.lifecycle.endWork(work)
                },
                expire: {
                    guard let work else { return }
                    await active?.environment?.lifecycle.expire(work)?.value
                }
            )
        }
    }

    /// Injects a custom `PushSubscriptionManager` (for unit testing or custom worker/auth configurations).
    public func setSubscriptionManager(_ manager: PushSubscriptionManager) {
        self.subscriptionManager = manager
    }

    /// Registers `BGTaskScheduler` tasks (`refresh` and `maintenance`), configures notification
    /// categories (`"EMAIL_NOTIFICATION"`), and attaches `UNUserNotificationCenterDelegate`. The push
    /// subscription check is `bootstrapPushOnAuthenticatedLaunch`, which a restored session gets too.
    public func registerBackgroundTasks() {
        registerNotificationCategoriesAndDelegate()

        if !Self.didRegisterProcessBackgroundTasks {
            Self.didRegisterProcessBackgroundTasks = true
            scheduler?.registerBackgroundTasks()
        }

        Task { @MainActor [weak self] in
            await self?.refreshAuthorizationStatus()
        }
    }

    /// Schedules `BGAppRefreshTask` and `BGProcessingTask` when entering background.
    public func scheduleBackgroundWork(hasUnsentChanges: Bool = false) {
        // Unsent changes ask for the earliest refresh iOS will give; when it runs is up to iOS.
        try? scheduler?.scheduleAppRefresh(earliestBeginDelay: hasUnsentChanges ? 60 : 15 * 60)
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
            let granted: Bool
            if let customRequest = requestAuthorizationProvider {
                granted = try await customRequest(center)
            } else {
                granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
            }
            await refreshAuthorizationStatus(on: center)
            if granted {
                registerForRemoteNotificationsHandler()
            }
            return granted
        } catch {
            await refreshAuthorizationStatus(on: center)
            return false
        }
    }

    /// Enables push notifications cleanly from Settings: requests permission if undetermined,
    /// triggers APNs remote notification registration when authorized, and runs two-step
    /// Worker + JMAP registration if an APNs device token is already available.
    /// If notification permission is denied or declined, reverts `settings.notificationsEnabled`
    /// to `false` and returns `.denied`.
    @discardableResult
    public func enablePushNotifications(
        on center: UNUserNotificationCenter = .current()
    ) async -> PushEnableOutcome {
        registerNotificationCategoriesAndDelegate(on: center)
        await refreshAuthorizationStatus(on: center)

        switch authorizationStatus {
        case .notDetermined:
            let granted = await requestNotificationAuthorization(on: center)
            guard granted else {
                revertNotificationsEnabledAfterDenial()
                return .denied
            }
        case .denied:
            revertNotificationsEnabledAfterDenial()
            return .denied
        case .authorized, .provisional, .ephemeral:
            registerForRemoteNotificationsHandler()
        @unknown default:
            registerForRemoteNotificationsHandler()
        }

        let existingToken = deviceTokenHex
            ?? (try? environment?.keychain.string(forKey: PushKeychainKey.apnsDeviceToken))
        if let existingToken, !existingToken.isEmpty {
            deviceTokenHex = existingToken
            healthStatus.hasDeviceToken = true
            await ensurePushRegisteredAndRenewed(force: true)
        }
        return .enabled
    }

    private func revertNotificationsEnabledAfterDenial() {
        healthStatus.state = .unregistered
        if let env = environment, env.settings.notificationsEnabled {
            env.settings.notificationsEnabled = false
        }
    }

    /// Disables push notifications cleanly from Settings: unregisters from APNs remote
    /// notifications and tears down the Worker channel + JMAP `PushSubscription`s.
    public func disablePushNotifications() async {
        unregisterForRemoteNotificationsHandler()
        await unregisterPushOnSignOut()
    }

    /// Refreshes the cached `authorizationStatus` from `UNUserNotificationCenter`.
    public func refreshAuthorizationStatus(on center: UNUserNotificationCenter = .current()) async {
        if let customProvider = authorizationStatusProvider {
            authorizationStatus = await customProvider(center)
        } else {
            let settings = await center.notificationSettings()
            authorizationStatus = settings.authorizationStatus
        }
    }

    // MARK: - APNs Device Token & Silent Push Handlers

    /// Called by `UIApplicationDelegate.application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    /// Persists the rotated APNs token and runs two-step registration if authenticated.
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
        let needsInitialRegistration = (storedLastRegistered == nil)
        self.deviceTokenHex = normalized
        self.healthStatus.hasDeviceToken = true

        if let env = environment, !isStoppedForSignOut {
            // Store latest iOS-delivered APNs token separately from `lastRegisteredApnsToken`
            // (which `PushSubscriptionManager` writes ONLY after registration succeeds).
            try? env.keychain.setString(normalized, forKey: PushKeychainKey.apnsDeviceToken)
        }

        Self.logger.info("Received APNs device token (rotated: \(rotated), initial: \(needsInitialRegistration))")

        guard environment?.settings.notificationsEnabled ?? true else { return }

        Task { @MainActor [weak self] in
            await self?.ensurePushRegisteredAndRenewed(force: rotated || needsInitialRegistration)
        }
    }

    /// Called by `UIApplicationDelegate.application(_:didFailToRegisterForRemoteNotificationsWithError:)`.
    public func didFailToRegisterForRemoteNotifications(error: Error) {
        Self.logger.error("Failed to register for remote notifications: \(error.localizedDescription, privacy: .public)")
        healthStatus.lastError = error.localizedDescription
        healthStatus.lastCheckedAt = Date()
        if healthStatus.state == .registering {
            healthStatus.state = .failed
        }
    }

    /// Clears notifications whose email has been read here or on another device.
    public func removeNotificationsForReadMail() async {
        guard let environment else { return }
        await deliveredNotificationCleaner.removeNotificationsForReadMail(in: environment.database.reader)
    }

    /// Handles silent background pushes (`aps.content-available == 1`) from
    /// `UIApplicationDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    /// Triggers incremental delta sync via `SyncEngine` while keeping SQLite suspension safe.
    #if canImport(UIKit)
    public func handleRemoteNotification(userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let env = environment, let engine = env.syncEngine else {
            return .noData
        }

        var sync: Task<DeltaSyncResult, any Error>?
        let work = env.lifecycle.beginWork("FastermailPush") { sync?.cancel() }
        let syncing = Task { try await engine.syncNow() }
        sync = syncing
        let result: UIBackgroundFetchResult
        do {
            let delta = try await syncing.value
            env.refreshLocalMetrics()
            // Finish this before returning, as iOS may then suspend the app.
            await removeNotificationsForReadMail()
            let hasChanges =
                delta.emailsCreatedOrUpdated > 0 ||
                delta.emailsDestroyed > 0 ||
                delta.mailboxesUpdated > 0 ||
                delta.mailboxesDestroyed > 0
            result = hasChanges ? .newData : .noData
        } catch {
            result = .failed
        }

        await env.lifecycle.endWork(work)
        return result
    }
    #endif

    // MARK: - Two-Step Registration, Renewal & Live Push Health API (for Settings)

    private enum PushGateAction {
        case register(force: Bool)
        case renew(refreshHealthOnSuccess: Bool, surfaceErrors: Bool)
    }

    /// Runs two-step push registration (or proactive renewal if already active).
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

    /// Refreshes health when a registration exists. Skipped otherwise, because a refresh without a
    /// channel reports `.unregistered` and would erase the error from a failed registration.
    public func refreshPushHealthIfRegistered() async {
        guard !isRegistering else { return }
        switch healthStatus.state {
        case .active, .degraded, .revoked:
            await refreshPushHealth()
        case .unregistered, .registering, .pendingVerification, .failed:
            break
        }
    }

    /// Cleans up JMAP subscriptions and deletes the Worker channel when signing out or disabling push.
    public func unregisterPushOnSignOut() async {
        // Nothing may start while the channel is being deleted: it could register another, and the Worker
        // rejects assertions that arrive out of order.
        isUnregistering = true
        defer { isUnregistering = false }
        pendingForceRegistration = false
        proxyKeyRetryTask?.cancel()
        // Both cancelled before either is waited for, as a key request waits for a registration.
        let keyRequest = proxyKeyTask
        let registration = activeSyncOrRegisterTask
        keyRequest?.cancel()
        registration?.cancel()
        await keyRequest?.value
        await registration?.value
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

    /// Called when the user finishes signing in (`isAuthenticated` transitions to `true`) or on launch
    /// to ensure notification permission, APNs device token delivery, and Worker/JMAP subscriptions are active.
    public func bootstrapPushOnAuthenticatedLaunch(
        on center: UNUserNotificationCenter = .current()
    ) async {
        await refreshAuthorizationStatus(on: center)
        await checkAndRenewOnLaunchIfAuthenticated(on: center)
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

    // MARK: - Image Proxy Key

    public enum ProxyKeyTrigger: Sendable {
        case accountActivated, settingChanged, cameOnline, becameActive, retry
    }

    /// How long to leave a Worker without the route, or a device without App Attest.
    static let proxyKeyUnavailableRetryInterval: TimeInterval = 6 * 60 * 60

    /// If the image proxy is on but this device has no key, asks the Worker for one. Failures back
    /// off; nothing here runs per message.
    public func fetchProxyKeyIfNeeded(_ trigger: ProxyKeyTrigger) async {
        switch trigger {
        case .accountActivated:
            break
        case .settingChanged:
            proxyKeyRetryTask?.cancel()
            proxyKeyFailures = 0
            proxyKeyNotBefore = nil
            environment?.settings.proxyKeyRetryAfter = nil
        case .cameOnline:
            proxyKeyNotBefore = nil
        case .becameActive, .retry:
            break
        }

        if let proxyKeyTask {
            await proxyKeyTask.value
            return
        }
        guard mayStartPushWork, needsProxyKey, let env = environment else { return }
        let now = Date()
        if let notBefore = proxyKeyNotBefore, now < notBefore { return }
        if let notBefore = env.settings.proxyKeyRetryAfter, now < notBefore { return }
        proxyKeyRetryTask?.cancel()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.proxyKeyTask = nil }
            while let registration = self.activeSyncOrRegisterTask {
                await registration.value
            }
            await self.fetchProxyKey()
        }
        proxyKeyTask = task
        await task.value
    }

    /// The first step of a sign-out. Allows no push work until the next account and cancels what is under
    /// way, which ``unregisterPushOnSignOut()`` waits for, so that nothing registers a channel or writes a
    /// key after it.
    public func stopForSignOut() {
        isStoppedForSignOut = true
        pendingForceRegistration = false
        activeSyncOrRegisterTask?.cancel()
        proxyKeyRetryTask?.cancel()
        proxyKeyTask?.cancel()
        proxyKeyNotBefore = nil
        proxyKeyFailures = 0
    }

    /// An account is active again.
    func allowPush() {
        isStoppedForSignOut = false
    }

    private var mayStartPushWork: Bool {
        !isStoppedForSignOut && !isUnregistering
    }

    private var needsProxyKey: Bool {
        guard let env = environment else { return false }
        return env.isAuthenticated && !env.isOffline && env.settings.workerBaseURL != nil
            && ThreadProxyFactory.imageProxy(environment: env) == .unavailable
    }

    private func fetchProxyKey() async {
        // A registration just waited for may have brought the key.
        guard !Task.isCancelled, needsProxyKey, let env = environment, let manager = subscriptionManager,
              let workerBaseURL = env.settings.workerBaseURL else { return }
        do {
            let deviceKey = try await manager.fetchProxyKey(workerBaseURL: workerBaseURL)
            proxyKeyFailures = 0
            env.settings.proxyKeyRetryAfter = nil
            await env.proxyKeyDidChange(deviceKey)
        } catch {
            guard !Task.isCancelled else { return }
            Self.logger.error("Image proxy key request failed: \(error.localizedDescription, privacy: .public)")
            if case PushRegistrationError.workerHTTPFailure(statusCode: 404, _) = error {
                env.settings.proxyKeyRetryAfter = Date().addingTimeInterval(Self.proxyKeyUnavailableRetryInterval)
            } else if case AppAttestProviderError.unsupportedOnDevice = error {
                env.settings.proxyKeyRetryAfter = Date().addingTimeInterval(Self.proxyKeyUnavailableRetryInterval)
            } else {
                scheduleProxyKeyRetry()
            }
        }
    }

    private func scheduleProxyKeyRetry() {
        let delay = min(30 * pow(2, Double(proxyKeyFailures)), 60 * 60)
        proxyKeyFailures += 1
        proxyKeyNotBefore = Date().addingTimeInterval(delay)
        proxyKeyRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.fetchProxyKeyIfNeeded(.retry)
        }
    }

    // MARK: - Private Gated Registration & Renewal Helpers

    private func runGatedPushAction(_ action: PushGateAction) async {
        // One signed request at a time: the Worker rejects an assertion that arrives out of order.
        while let proxyKeyTask {
            await proxyKeyTask.value
        }
        guard mayStartPushWork else { return }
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
        guard mayStartPushWork,
              let env = environment,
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
                guard mayStartPushWork else { return }
                await env.proxyKeyDidChange(result.deviceKey)
                healthStatus = result.healthStatus
                Self.logger.info("Push registration succeeded (state: \(result.healthStatus.state.rawValue, privacy: .public), env: \(result.healthStatus.apnsEnvironment.rawValue, privacy: .public))")
            } catch {
                Self.logger.error("Push registration failed: \(error.localizedDescription, privacy: .public)")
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
                    await env.proxyKeyDidChange(result.deviceKey)
                    healthStatus = result.healthStatus
                } else if refreshHealthOnSuccess {
                    _ = await refreshPushHealth()
                }
            } catch {
                Self.logger.error("Push renewal check failed: \(error.localizedDescription, privacy: .public)")
                if surfaceErrors {
                    healthStatus.lastError = error.localizedDescription
                    healthStatus.lastCheckedAt = Date()
                }
            }
        }
    }

    private func shouldAutoPromptForNotifications(in env: AppEnvironment) -> Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return false
        }
        #if DEBUG
        if let url = env.launchConfiguration.jmapSessionURL,
           let host = url.host?.lowercased(),
           host == "127.0.0.1" || host == "localhost" || host == "::1"
        {
            return false
        }
        #endif
        return true
    }

    private func checkAndRenewOnLaunchIfAuthenticated(
        on center: UNUserNotificationCenter = .current()
    ) async {
        guard let env = environment,
              env.isAuthenticated,
              env.settings.notificationsEnabled
        else {
            return
        }

        switch authorizationStatus {
        case .notDetermined:
            if shouldAutoPromptForNotifications(in: env) {
                Self.logger.info("Notification permission undetermined on authenticated launch; requesting authorization")
                _ = await enablePushNotifications(on: center)
            }
            return
        case .denied:
            Self.logger.info("Notification permission denied in iOS Settings; syncing toggle off")
            revertNotificationsEnabledAfterDenial()
            return
        case .authorized, .provisional, .ephemeral:
            // Always call registerForRemoteNotifications() on launch so iOS delivers any rotated APNs token.
            registerForRemoteNotificationsHandler()
        @unknown default:
            registerForRemoteNotificationsHandler()
        }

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

/// Uses the completion-handler delegate methods, not the `async` ones: Swift calls the completion
/// handler of an `async` implementation on a background thread, and UIKit aborts the app when
/// `didReceive` finishes off the main thread.
private final class NotificationCenterDelegateProxy: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private weak var coordinator: PushAndBackgroundCoordinator?

    init(coordinator: PushAndBackgroundCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // The extension's extra notifications of a batch go to the list only: one banner is enough.
        let isQuiet = notification.request.content.userInfo[NotificationKey.quiet] != nil
        completionHandler(isQuiet ? [.list, .badge] : [.banner, .list, .sound, .badge])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionIdentifier = response.actionIdentifier
        let rawUserInfo = response.notification.request.content.userInfo
        var sendableUserInfo: [String: String] = [:]
        if let emailId = rawUserInfo[NotificationKey.emailId] as? String, !emailId.isEmpty {
            sendableUserInfo[NotificationKey.emailId] = emailId
        }
        if let threadId = rawUserInfo[NotificationKey.threadId] as? String, !threadId.isEmpty {
            sendableUserInfo[NotificationKey.threadId] = threadId
        }
        if let accountId = rawUserInfo[NotificationKey.accountId] as? String, !accountId.isEmpty {
            sendableUserInfo[NotificationKey.accountId] = accountId
        }

        if let openInbox = rawUserInfo[NotificationKey.openInbox] as? String {
            sendableUserInfo[NotificationKey.openInbox] = openInbox
        }

        let userInfo = sendableUserInfo
        // Safe: called exactly once, on the main actor.
        nonisolated(unsafe) let finish = completionHandler
        Task { @MainActor [coordinator] in
            await coordinator?.handleNotificationResponse(
                actionIdentifier: actionIdentifier,
                userInfo: userInfo
            )
            finish()
        }
    }
}
