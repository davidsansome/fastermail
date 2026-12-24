import Foundation
import GRDB
import HTMLRendering
import JMAPClient
import Network
import Observation
import OSLog
import Storage
import SwiftUI
import SyncEngine
@preconcurrency import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Errors surfaced during authentication or environment initialization.
public enum AppAuthError: LocalizedError, Sendable {
    case emptyToken
    case invalidSessionURL
    case missingMailAccount
    /// Another account's unsent work is still stored; signing in would destroy it.
    case unsentWorkOfAnotherAccount(String)

    public var errorDescription: String? {
        switch self {
        case .emptyToken:
            return "Please enter your Fastmail API token."
        case .invalidSessionURL:
            return "The custom JMAP session URL is not valid."
        case .missingMailAccount:
            return "This Fastmail token does not grant access to a mail account."
        case .unsentWorkOfAnotherAccount(let warning):
            return "Mail of another account is still on this device. \(warning) Signing in deletes this for good."
        }
    }
}

/// Top-level shared dependency container and application lifecycle coordinator.
///
/// Designed for instant cold startup: when credentials exist in Keychain (or `#if DEBUG`
/// launch arguments), opens SQLite immediately and displays cached mail with zero blocking
/// network awaits while `SyncEngine` syncs and listens in the background.
@Observable
@MainActor
public final class AppEnvironment {
    public enum CredentialKey {
        public static let apiToken = "fastmail.apiToken"
        public static let sessionURL = "fastmail.sessionURL"
        public static let accountId = "fastmail.accountId"
        public static let accountEmail = "fastmail.accountEmail"
        public static let accountDisplayName = "fastmail.accountDisplayName"
    }

    public let database: AppGroupDatabase
    public let keychain: any KeychainStoring
    public let attachmentCache: AttachmentDiskCache
    public let webViewPool: WebViewPool
    public let settings: AppSettings
    public let router: AppRouter
    public let launchConfiguration: LaunchConfiguration
    public let pushCoordinator: PushAndBackgroundCoordinator

    public private(set) var jmapClient: JMAPClient?
    public private(set) var syncEngine: SyncEngine?
    public private(set) var accountId: String?
    public private(set) var accountEmail: String?
    public private(set) var accountDisplayName: String?

    public private(set) var isAuthenticated: Bool = false
    public private(set) var isConnecting: Bool = false
    public private(set) var isSigningOut: Bool = false
    /// `true` only during a fresh sign-in (or uncached debug auto-login) while waiting for
    /// mailboxes and the first Inbox message(s) to land in SQLite. Stays `false` on cached
    /// relaunches so cold startup remains instant with zero loading blocker.
    public private(set) var isAwaitingInitialInboxLoad: Bool = false
    /// Subtle live progress subtitle displayed on `InitialSyncLoadingView` during initial sync.
    public private(set) var initialSyncStatusText: String = "Syncing messages…"
    public private(set) var authErrorMessage: String?
    /// Non-nil in Release builds if opening the shared App Group database failed (surfaces fatal error UI instead of silent in-memory fallback).
    public private(set) var fatalStorageErrorMessage: String?
    /// Non-nil if compiling the WebKit default-deny content rule list failed.
    public private(set) var contentRuleErrorMessage: String?

    public private(set) var isOffline: Bool = false
    public private(set) var queuedOutboxCount: Int = 0
    public private(set) var syncStatus: SyncStatus = .idle {
        didSet {
            var failure: String?
            if case .failed(let message) = syncStatus {
                failure = message
            }
            if syncFailure != failure {
                syncFailure = failure
            }
        }
    }
    /// Why the last sync failed. Apart from `syncStatus` for the screens that show only this, which would
    /// otherwise be drawn again at every step of every sync.
    public private(set) var syncFailure: String?
    public private(set) var unreadCount: Int = 0
    private var badgedCount: Int?
    /// The count the icon is still to be given; one update at a time, so that the latest wins.
    private var nextBadge: Int?
    private var badgeTask: Task<Void, Never>?
    public private(set) var lastSuccessfulNSEWriteAt: Date?

    private static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "AppEnvironment")

    private var hasStarted = false
    /// A notification tapped before the stored session was restored, opened once the account is active.
    private var pendingNotificationThread: (threadId: String, accountId: String)?
    private let jmapURLSession: URLSession
    private let writeBadge: @MainActor (Int) async throws -> Void
    private var isInBackground: Bool { lifecycle.isSceneAway }
    /// Says when the database may be open in the background, and winds the app down.
    @ObservationIgnored private(set) lazy var lifecycle = BackgroundLifecycle(host: makeLifecycleHost())
    private var isReportingFailures = false
    private var isReportDueAgain = false
    private var offeredFailureIds: Set<String> = []
    @ObservationIgnored private var metricsTask: Task<Void, Never>?
    /// What can be told now, whether or not whoever asked for it still means to. Follows the database.
    @ObservationIgnored private var untoldOutcomes = UntoldOutcomes()
    private var backgroundSyncTask: Task<Void, Never>?
    private var statusStreamTask: Task<Void, Never>?
    private var statusStreamReadyTask: Task<Void, Never>?
    private var contentRuleTask: Task<Void, Never>?
    private var contentRuleGeneration: UInt64 = 0
    /// The Keychain can't be read yet, e.g. before the first unlock: neither signed in nor signed out.
    public private(set) var isAwaitingKeychain = false
    /// Another account's mail is to be looked for once the device is unlocked.
    private var isAccountCleanupDeferred = false
    private let isProtectedDataAvailable: @MainActor () -> Bool
    /// Removal of data left on the device, started at launch.
    private(set) var launchCleanupTask: Task<Void, Never>?
    /// The day, time zone and format that dates are shown by. Replaced by tests.
    @ObservationIgnored var dates = CurrentDates()
    /// Replaced by tests, which mustn't clear the app's own.
    @ObservationIgnored var searchHistory = SearchHistoryStore.shared
    /// The app's temporary directory, emptied at sign-out. `nil` in tests, which share it.
    private let temporaryDirectory: URL?
    private var pathMonitor: NWPathMonitor?
    private var reachabilityTask: Task<Void, Never>?
    private let pathMonitorQueue = DispatchQueue(
        label: "com.davidsansome.fastermail.network-monitor",
        qos: .utility
    )

    public init(
        database: AppGroupDatabase,
        keychain: any KeychainStoring,
        attachmentCache: AttachmentDiskCache,
        webViewPool: WebViewPool? = nil,
        settings: AppSettings? = nil,
        router: AppRouter? = nil,
        launchConfiguration: LaunchConfiguration = .fromProcessInfo(),
        pushCoordinator: PushAndBackgroundCoordinator? = nil,
        fatalStorageErrorMessage: String? = nil,
        jmapURLSession: URLSession = .shared,
        temporaryDirectory: URL? = nil,
        isProtectedDataAvailable: (@MainActor () -> Bool)? = nil,
        writeBadge: @escaping @MainActor (Int) async throws -> Void = {
            try await UNUserNotificationCenter.current().setBadgeCount($0)
        }
    ) {
        self.writeBadge = writeBadge
        self.isProtectedDataAvailable = isProtectedDataAvailable ?? {
            #if canImport(UIKit)
            UIApplication.shared.isProtectedDataAvailable
            #else
            true
            #endif
        }
        self.database = database
        self.keychain = keychain
        self.attachmentCache = attachmentCache
        self.webViewPool = webViewPool ?? WebViewPool(maxPoolSize: 4)
        self.settings = settings ?? AppSettings()
        self.router = router ?? AppRouter()
        self.launchConfiguration = launchConfiguration
        self.pushCoordinator = pushCoordinator ?? PushAndBackgroundCoordinator()
        self.fatalStorageErrorMessage = fatalStorageErrorMessage
        self.jmapURLSession = jmapURLSession
        self.temporaryDirectory = temporaryDirectory
    }

    /// Creates the default production/simulator environment backed by the App Group container.
    public static func makeLive(
        launchConfiguration: LaunchConfiguration = .fromProcessInfo()
    ) -> AppEnvironment {
        let settings = AppSettings()

        #if DEBUG
        if launchConfiguration.resetLocalCache {
            Self.wipeLocalStorageForDebugReset()
            settings.resetToDefaults()
        }
        #endif

        let (database, storageError) = Self.openDefaultDatabase()
        let keychain = Self.makeResilientKeychain()
        let cache = Self.openDefaultAttachmentCache(maxBytes: settings.attachmentCacheLimitBytes)

        let env = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: cache,
            settings: settings,
            router: AppRouter(),
            launchConfiguration: launchConfiguration,
            fatalStorageErrorMessage: storageError,
            temporaryDirectory: FileManager.default.temporaryDirectory
        )
        env.pushCoordinator.configure(environment: env)
        return env
    }

    // MARK: - Startup & Lifecycle

    /// Performs instant, non-blocking startup: wires network monitoring,
    /// WebView content rules, and restores an existing session immediately from SQLite.
    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        startNetworkMonitor()
        #if canImport(UIKit)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeLaunchWork() }
        }
        // The scene phase may say so before the application does (`isActive`).
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportOutboxFailures() }
        }
        #endif
        pushCoordinator.registerBackgroundTasks()

        #if DEBUG
        if launchConfiguration.disableAnimations {
            UIView.setAnimationsEnabled(false)
        }
        if let proxyURL = launchConfiguration.imageProxyBaseURL {
            settings.workerBaseURLString = proxyURL.absoluteString
        }
        if let proxyKey = launchConfiguration.deviceProxyKey {
            settings.deviceProxyKey = proxyKey
        }
        #endif

        Task { @MainActor [weak self] in
            await self?.reconfigureContentRuleList()
            self?.webViewPool.prewarm(count: 2)
        }

        #if DEBUG
        if let debugToken = launchConfiguration.apiToken {
            let sessionURL = launchConfiguration.jmapSessionURL ?? JMAPClientConfiguration.defaultFastmailSessionURL
            bootAuthenticatedFromDebugArgs(apiToken: debugToken, sessionURL: sessionURL)
            return
        }
        #endif

        restoreStoredSessionIfPresent()
    }

    /// Connects a new account from Onboarding: validates the token via JMAP session discovery,
    /// persists credentials & account metadata, transitions to authenticated state, and begins syncing.
    ///
    /// - Parameter discardingUnsentWork: the user has agreed to lose another account's unsent work.
    public func connect(
        apiToken rawToken: String,
        customSessionURL: URL? = nil,
        discardingUnsentWork: Bool = false
    ) async throws {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            authErrorMessage = AppAuthError.emptyToken.localizedDescription
            throw AppAuthError.emptyToken
        }

        let sessionURL = customSessionURL ?? JMAPClientConfiguration.defaultFastmailSessionURL
        isConnecting = true
        authErrorMessage = nil
        defer { isConnecting = false }

        let client = JMAPClient(sessionURL: sessionURL, bearerToken: token, urlSession: jmapURLSession)
        do {
            let session = try await client.discoverSession(forceRefresh: true)
            guard let mailAccountId = session.primaryMailAccountId else {
                authErrorMessage = AppAuthError.missingMailAccount.localizedDescription
                throw AppAuthError.missingMailAccount
            }

            let accountInfo = session.accounts[mailAccountId]
            let displayName = accountInfo?.name.isEmpty == false ? (accountInfo?.name ?? session.username) : session.username
            let email = session.username

            // A new sign-in starts with nothing of a signed-out account, even if removing it failed. What
            // was never signed out of is kept if it is this account's; only a sign-out, or signing in as
            // somebody else, may lose what wasn't sent.
            if !isAuthenticated {
                await launchCleanupTask?.value
                let keptAccountId = settings.isSignOutPending ? nil : mailAccountId
                if let keptAccountId, !discardingUnsentWork {
                    let unsent = try await UnsentWork.ofAccounts(otherThan: keptAccountId, in: database)
                    if let warning = unsent.warning {
                        throw AppAuthError.unsentWorkOfAnotherAccount(warning)
                    }
                }
                let removesMail = try keptAccountId.map { try database.hasRows(otherThan: $0) } ?? true
                try await database.eraseAccounts(keeping: keptAccountId)
                if removesMail {
                    attachmentCache.removeAll()
                }
                settings.isAccountCleanupPending = false
                try await database.allowAccountRows()
            }

            try persistAccountAndCredentials(
                token: token,
                sessionURL: sessionURL,
                accountId: mailAccountId,
                email: email,
                displayName: displayName,
                session: session
            )
            // Not before: until they are replaced, the old credentials may still be in the Keychain.
            settings.isSignOutPending = false

            let hasCachedData = hasCachedInitialData(for: mailAccountId)
            if !hasCachedData {
                initialSyncStatusText = "Syncing mailboxes…"
                isAwaitingInitialInboxLoad = true
            } else {
                isAwaitingInitialInboxLoad = false
            }

            activateAccount(
                accountId: mailAccountId,
                email: email,
                displayName: displayName,
                sessionURL: sessionURL,
                client: client
            )
            isAwaitingKeychain = false

            startLiveSync()
        } catch {
            // Asked about, not an error to show.
            if case AppAuthError.unsentWorkOfAnotherAccount = error {} else {
                authErrorMessage = error.localizedDescription
            }
            throw error
        }
    }

    /// How long a sign-out waits for unsent changes to go out before asking about them.
    static let signOutSendBudget: Duration = .seconds(8)

    /// Sends what it can ahead of a sign-out, and returns what signing out would destroy, or `nil` if
    /// that can't be told.
    public func sendBeforeSignOut() async -> UnsentWork? {
        guard let engine = syncEngine else { return UnsentWork() }
        let work = lifecycle.beginWork("FastermailSignOutSend")
        let liveSync = backgroundSyncTask
        backgroundSyncTask = nil
        liveSync?.cancel()
        await liveSync?.value
        // Also saves what Compose is still debouncing.
        await engine.stopForBackground(within: Self.signOutSendBudget)
        let unsent = try? await engine.unsentWork()
        engine.resumeSending()
        startLiveSync()
        await lifecycle.endWork(work)
        return unsent
    }

    /// Signs out of the current account: unregisters Push subscriptions & Worker channel, stops the
    /// engine for good, wipes the Keychain, then removes the account's data from the device.
    public func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        // Before the first wait: no push work may start or go on from here.
        pushCoordinator.stopForSignOut()
        if let accountId {
            ThreadDocumentRenderCache.retireAccount(accountId)
        }
        ThreadDocumentRenderCache.clearAllCaches()
        // Ends a wind-down, so nothing more is sent for this account, and keeps the database open.
        let teardown = await lifecycle.beginTeardown()

        // 1. Tear down JMAP PushSubscriptions and Worker channel BEFORE wiping Keychain / JMAP client.
        await pushCoordinator.unregisterPushOnSignOut()

        // 2. Cancel and await any in-flight sync so it cannot race sign-out teardown.
        let activeSync = backgroundSyncTask
        backgroundSyncTask = nil
        activeSync?.cancel()
        await activeSync?.value

        metricsTask?.cancel()
        metricsTask = nil
        statusStreamTask?.cancel()
        statusStreamTask = nil
        statusStreamReadyTask?.cancel()
        statusStreamReadyTask = nil

        // Forgotten before the wait, so that nothing starts it again meanwhile.
        let engine = syncEngine
        syncEngine = nil
        await engine?.shutDown()
        await jmapClient?.shutDown()

        // 3. Wipe Keychain credentials and clear cached proxy key.
        // Signed out from here, whatever happens next: a launch finishes the job.
        settings.isSignOutPending = true
        let areCredentialsRemoved = wipeCredentials()
        settings.deviceProxyKey = ""
        await eraseLocalData()

        jmapClient = nil
        accountId = nil
        accountEmail = nil
        accountDisplayName = nil
        isAuthenticated = false
        isAwaitingInitialInboxLoad = false
        initialSyncStatusText = "Syncing messages…"
        syncStatus = .idle
        unreadCount = 0
        badgedCount = nil
        nextBadge = nil
        queuedOutboxCount = 0
        offeredFailureIds = []
        untoldOutcomes = UntoldOutcomes()
        lastSuccessfulNSEWriteAt = nil
        authErrorMessage = areCredentialsRemoved
            ? nil
            : "Your API token couldn't be removed from the Keychain. Restart Fastermail to try again."
        router.selectedDestination = nil
        router.selectedThreadID = nil
        pendingNotificationThread = nil
        router.composeContext = nil
        router.pendingMailtoContext = nil
        router.presentedAttachment = nil
        router.activeUndoBanner = nil
        // Clear again after all async teardown finishes so no in-flight render/warm-up
        // that completed during sign-out can leave stale entries behind.
        ThreadDocumentRenderCache.clearAllCaches()
        await reconfigureContentRuleList()
        await lifecycle.endWork(teardown)
    }

    private var hasNoStoredToken: Bool {
        do {
            return try keychain.string(forKey: CredentialKey.apiToken)?.isEmpty != false
        } catch {
            return false
        }
    }

    /// Returns whether the API token is gone.
    @discardableResult
    private func wipeCredentials() -> Bool {
        do {
            try keychain.deleteAll()
        } catch {
            Self.logger.error("Failed to wipe the Keychain: \(error.localizedDescription, privacy: .public)")
            for key in [
                CredentialKey.apiToken, CredentialKey.accountId, CredentialKey.sessionURL,
                CredentialKey.accountEmail, CredentialKey.accountDisplayName,
                PushKeychainKey.rfc8291PrivateKey, PushKeychainKey.rfc8291AuthSecret,
                PushKeychainKey.workerDeviceKey, PushKeychainKey.workerProxyKey, PushKeychainKey.workerChannelId,
                PushKeychainKey.workerAlertURL, PushKeychainKey.workerSyncURL,
                PushKeychainKey.workerFastmailCredentialsHash, PushKeychainKey.jmapAlertSubscriptionId,
                PushKeychainKey.jmapSyncSubscriptionId, PushKeychainKey.lastRegisteredApnsToken,
            ] {
                try? keychain.delete(forKey: key)
            }
            // Failing that, an empty token signs nobody in.
            if !hasNoStoredToken {
                try? keychain.setString("", forKey: CredentialKey.apiToken)
            }
        }
        return hasNoStoredToken
    }

    /// Removes everything of the signed-out account from the device. Repeating it does no harm, so every
    /// launch without credentials does, in case it was cut short.
    private func eraseLocalData() async {
        var isDatabaseErased = false
        do {
            try await database.eraseAccounts(keeping: nil)
            isDatabaseErased = true
        } catch {
            // Tried again at the next launch or sign-in.
            Self.logger.error("Failed to erase the database: \(error.localizedDescription, privacy: .public)")
        }
        attachmentCache.removeAll()
        searchHistory.removeAll()
        settings.resetAccountSettings()
        // Compose uploads, `.eml` attachments, downloads and shared files.
        if let temporaryDirectory {
            await Task.detached {
                let fm = FileManager.default
                for item in (try? fm.contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: nil)) ?? [] {
                    try? fm.removeItem(at: item)
                }
            }.value
        }
        URLCache.shared.removeAllCachedResponses()
        let notifications = UNUserNotificationCenter.current()
        notifications.removeAllPendingNotificationRequests()
        notifications.removeAllDeliveredNotifications()
        try? await notifications.setBadgeCount(0)
        if isDatabaseErased {
            settings.isAccountCleanupPending = false
            if hasNoStoredToken {
                settings.isSignOutPending = false
            }
        }
    }

    /// Opens the thread of a tapped notification, waiting for the session if the tap launched the app.
    /// Ignores notifications that belong to a different account.
    public func openThreadFromNotification(threadId: String, accountId payloadAccountId: String) {
        guard let accountId else {
            pendingNotificationThread = (threadId, payloadAccountId)
            return
        }
        guard payloadAccountId == accountId else { return }
        // A tap can arrive before the scene becomes active; opening marks the thread read, which
        // needs a writable database.
        lifecycle.appIsReturning()
        // Uncover the thread. An open compose sheet stays, so no draft is interrupted.
        router.isSettingsPresented = false
        router.isSearchPresented = false
        router.presentedAttachment = nil
        router.selectedThreadID = threadId
    }

    /// The "more new messages" notification was tapped. A tap that launched the app needs nothing: it
    /// starts in the Inbox.
    public func openInboxFromNotification(accountId payloadAccountId: String) {
        guard payloadAccountId == accountId else { return }
        // A tap can arrive before the scene becomes active, and the list reads the database at once.
        lifecycle.appIsReturning()
        router.isSettingsPresented = false
        router.isSearchPresented = false
        router.presentedAttachment = nil
        router.selectedThreadID = nil
        router.selectDestination(nil)
        // Picks the Inbox mailbox, so that the sidebar shows it selected.
        refreshLocalMetrics()
    }

    /// Handles incoming deep-link URLs (`mailto:`) while respecting authentication state.
    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        router.handleURL(url, isAuthenticated: isAuthenticated)
    }

    /// Handles SwiftUI `scenePhase` transitions so SQLite WAL/SHM locks are released cleanly in background
    /// (preventing `0xdead10cc` termination) and resumed immediately on foreground return. The phase is the
    /// app's, so it is `.background` only once every window is; each window reports it.
    public func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .background:
            offeredFailureIds = []
            lifecycle.sceneDidEnterBackground()

        case .active:
            // Nothing is waited for: a change still being sent finishes behind the UI.
            lifecycle.sceneDidBecomeActive()
            // A notification may have set the icon meanwhile, so it is set again even to the same count.
            badgedCount = nil
            refreshLocalMetrics()
            reportOutboxFailures()
            resumeLaunchWork()
            if isAuthenticated {
                startLiveSync()
                Task { await pushCoordinator.fetchProxyKeyIfNeeded(.becameActive) }
            }

        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func makeLifecycleHost() -> BackgroundLifecycle.Host {
        BackgroundLifecycle.Host(
            isAppInBackground: {
                #if canImport(UIKit)
                UIApplication.shared.applicationState == .background
                #else
                false
                #endif
            },
            timeRemaining: {
                #if canImport(UIKit)
                UIApplication.shared.backgroundTimeRemaining
                #else
                .greatestFiniteMagnitude
                #endif
            },
            beginAssertion: { name, onExpiry in
                #if canImport(UIKit)
                let assertion = BackgroundAssertion(name: name, onExpiry: onExpiry)
                return { assertion.end() }
                #else
                return {}
                #endif
            },
            stopSyncing: { [weak self] budget in
                let liveSync = self?.backgroundSyncTask
                self?.backgroundSyncTask = nil
                liveSync?.cancel()
                await liveSync?.value
                return await self?.syncEngine?.stopForBackground(within: budget) ?? false
            },
            abandonSyncing: { [weak self] in
                self?.backgroundSyncTask?.cancel()
                return self?.syncEngine?.abandonForExpiry()
            },
            resumeSending: { [weak self] in self?.syncEngine?.resumeSending() },
            openDatabase: { [database] in database.resume() },
            readDatabaseAgain: { [database] in database.refreshExternalChanges() },
            closeDatabase: { [database] in database.suspend() },
            scheduleBackgroundWork: { [pushCoordinator] hasUnsent in
                pushCoordinator.scheduleBackgroundWork(hasUnsentChanges: hasUnsent)
            }
        )
    }

    /// Triggers an explicit foreground sync (e.g., pull-to-refresh or Retry on OfflineBannerView).
    public func triggerSync() async {
        await statusStreamReadyTask?.value
        guard let engine = syncEngine else { return }
        let needsBootstrap = accountId.map { !hasCompletedBootstrap(for: $0) } ?? false
        if needsBootstrap {
            syncStatus = .bootstrapping(completed: 0, total: 0)
        } else {
            syncStatus = .syncing(nil)
        }
        do {
            if needsBootstrap {
                _ = try await engine.bootstrap()
                refreshLocalMetrics()
                isAwaitingInitialInboxLoad = false
            } else {
                // What it changes is followed by `startMetricsObservation`, without reading here on the main actor.
                _ = try await engine.syncNow()
            }
        } catch is CancellationError {
            // Stopped, e.g. by going to the background.
        } catch {
            syncStatus = isOffline ? .offline : .failed(error.localizedDescription)
            isAwaitingInitialInboxLoad = false
        }
    }

    /// Called when the Worker has issued this device's proxy key, which is already in the Keychain.
    func proxyKeyDidChange(_ deviceKey: String) async {
        // The rule list first: pages redrawn for the new key load their images at once.
        await reconfigureContentRuleList()
        settings.deviceProxyKey = deviceKey
    }

    /// Rebuilds and applies the default-deny `WKContentRuleList` to `webViewPool`.
    /// Serialized via a single owned `contentRuleTask` + monotonic generation counter so latest-wins
    /// even when multiple rapid edits/toggles trigger concurrent compiles.
    public func reconfigureContentRuleList() async {
        contentRuleGeneration &+= 1
        let generation = contentRuleGeneration
        contentRuleTask?.cancel()

        let builder = ThreadProxyFactory.imageProxy(environment: self).contentRuleListBuilder
        let task = Task { @MainActor [weak self] in
            do {
                let ruleList = try await builder.compile()
                guard let self, !Task.isCancelled, self.contentRuleGeneration == generation else {
                    return
                }
                self.webViewPool.updateContentRuleList(ruleList)
                self.contentRuleErrorMessage = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.contentRuleGeneration == generation else {
                    return
                }
                Self.logger.error("Failed to compile WKContentRuleList: \(error.localizedDescription, privacy: .public)")
                self.contentRuleErrorMessage = error.localizedDescription
            }
        }
        contentRuleTask = task
        // A later call supersedes this one, so wait for whichever installs the rule list.
        var awaited = task
        while true {
            await awaited.value
            guard let latest = contentRuleTask, latest != awaited else { return }
            awaited = latest
        }
    }

    private struct LocalMetricsSnapshot: Equatable, Sendable {
        let unread: Int
        let queued: Int
        let nseAt: Double?
        let inboxId: String?
        let hasInboxThread: Bool
        let untoldOutcomes: UntoldOutcomes
    }

    /// Refreshes Inbox unread count, pending outbox count, NSE timestamp, default destination,
    /// and initial-load readiness from SQLite.
    public func refreshLocalMetrics() {
        guard let accountId else { return }
        let snapshot = try? database.reader.read { db in
            try Self.fetchLocalMetrics(accountId: accountId, in: db)
        }

        if let snapshot {
            applyLocalMetrics(snapshot)
        }
    }

    private nonisolated static func fetchLocalMetrics(accountId: String, in db: Database) throws -> LocalMetricsSnapshot {
        let inbox = try fetchInboxMailbox(accountId: accountId, in: db)
        let queued = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM pending_mutations WHERE accountId = ? AND state IN ('queued', 'inFlight', 'needsReconcile')",
            arguments: [accountId]
        ) ?? 0
        let nseAt = try Double.fetchOne(
            db,
            sql: "SELECT lastSuccessfulNSEWriteAt FROM accounts WHERE accountId = ?",
            arguments: [accountId]
        )
        var hasInboxThread = false
        if let inboxId = inbox?.id {
            hasInboxThread = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM thread_mailbox_summaries WHERE accountId = ? AND mailboxId = ? LIMIT 1",
                arguments: [accountId, inboxId]
            ) != nil
        }
        return LocalMetricsSnapshot(
            unread: try inbox.flatMap {
                try MailboxCounts.load(accountId: accountId, of: [$0], in: db)[$0.id]?.unreadCount
            } ?? 0,
            queued: queued,
            nseAt: nseAt,
            inboxId: inbox?.id,
            hasInboxThread: hasInboxThread,
            untoldOutcomes: try MutationOutbox.untoldOutcomes(accountId: accountId, in: db)
        )
    }

    /// A banner shown now would sit behind a sheet.
    var isBannerCovered: Bool {
        router.composeContext != nil || router.isSettingsPresented || router.isSearchPresented
            || router.presentedAttachment != nil
    }

    /// Tells the user about outbox failures, if there are any and a banner can be seen now. Call it whenever
    /// either may have become true: what can be told has changed, the app is active again, a banner or sheet
    /// has gone, or a hold has ended. During a report it is noted, and done after.
    func reportOutboxFailures() {
        guard !untoldOutcomes.isEmpty, isActive, !isBannerCovered, router.activeUndoBanner == nil,
              let engine = syncEngine
        else { return }
        guard !isReportingFailures else {
            isReportDueAgain = true
            return
        }
        isReportingFailures = true
        Task { @MainActor [weak self] in
            defer {
                if let self {
                    isReportingFailures = false
                    // It may have read what there was before the one now to be told.
                    if isReportDueAgain {
                        isReportDueAgain = false
                        reportOutboxFailures()
                    }
                }
            }
            guard let failures = try? await engine.unreportedFailures(),
                  let self, self.syncEngine === engine, self.isActive, !self.isBannerCovered
            else { return }
            await self.showFailureBanner(for: failures, engine: engine)
        }
    }

    /// For who is about to ask for a send, its undo or a reschedule, and shows how it went (`tellOutcome`).
    func makeOutcomeHold(on engine: SyncEngine) -> OutcomeHold {
        OutcomeHold(on: engine.outbox) { [weak self] in
            Task { @MainActor in self?.reportOutboxFailures() }
        }
    }

    /// Shows how the operation of `hold` went if that can be seen. Otherwise the banner does, once it can,
    /// unless nothing was recorded for it to tell.
    func tellOutcome(of hold: OutcomeHold, isOnScreen: Bool = true, show: () -> Void) async {
        if !isActive || isBannerCovered || !isOnScreen {
            guard (try? await hold.isAnythingUntold()) == false else { return }
        }
        show()
        try? await hold.callerHasTold()
    }

    private var isActive: Bool {
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return false }
        #endif
        return !isInBackground
    }

    private func editDraftAction(_ draftId: String?) -> (@MainActor @Sendable () -> Void)? {
        guard let draftId else { return nil }
        return { [weak self] in self?.router.presentCompose(.editDraft(localDraftId: draftId)) }
    }

    private func showFailureBanner(for failures: [OutboxFailure], engine: SyncEngine) async {
        // Never replace a banner; this runs again once it has gone.
        guard router.activeUndoBanner == nil else { return }

        func wasOffered(_ failure: OutboxFailure) -> Bool {
            offeredFailureIds.isSuperset(of: failure.ids)
        }

        // The user is waiting to hear how an undo went.
        if let result = failures.first(where: { $0.undo != nil }), let undo = result.undo {
            switch undo {
            case .canceled:
                router.showUndoBanner(
                    message: "Send canceled. It is in your drafts.",
                    systemImage: "arrow.uturn.backward",
                    undoTitle: "Edit Draft",
                    duration: 10,
                    onUndo: editDraftAction(result.draftId)
                )
            case .alreadySent:
                router.showUndoBanner(message: "Already sent", systemImage: "checkmark.circle", duration: 5)
            case .cancelFailed:
                router.showUndoBanner(
                    message: "Couldn't cancel the send. It may still go out.",
                    systemImage: "exclamationmark.triangle",
                    duration: 10
                )
            }
            try? await engine.acknowledgeFailures(ids: result.ids)
            return
        }

        if let failure = failures.first(where: { $0.unconfirmedSubject != nil }) {
            // Kept short so that the end of the message is not cut off.
            let subject = failure.unconfirmedSubject.flatMap {
                $0.isEmpty ? nil : "“\($0.count > 40 ? $0.prefix(39) + "…" : $0[...])”"
            } ?? "your email"
            router.showUndoBanner(
                message: "Couldn't confirm that \(subject) was sent."
                    + (failure.isLocalOnly ? "" : " It's still in Drafts."),
                systemImage: "exclamationmark.triangle",
                undoTitle: "Edit Draft",
                duration: 30,
                onUndo: editDraftAction(failure.draftId)
            )
            try? await engine.acknowledgeFailures(ids: failure.ids)
            return
        }

        if let failure = failures.first(where: { $0.unavailableSender != nil && !wasOffered($0) }),
           let address = failure.unavailableSender {
            router.showUndoBanner(
                message: "Email not sent. \(SyncEngineError.senderUnavailable(address).localizedDescription)",
                systemImage: "exclamationmark.triangle",
                undoTitle: "Edit Draft",
                duration: 30,
                onUndo: editDraftAction(failure.draftId)
            )
            if failure.isLocalOnly {
                offeredFailureIds.formUnion(failure.ids)
            } else {
                try? await engine.acknowledgeFailures(ids: failure.ids)
            }
            return
        }

        if let failure = failures.first(where: { $0.isLocalOnly && !wasOffered($0) }), let draftId = failure.draftId {
            // Left unacknowledged: it is offered again next session until the draft is saved, sent or discarded.
            offeredFailureIds.formUnion(failure.ids)
            router.showUndoBanner(
                message: failure.isUnsentEmail ? "Email not sent." : "A draft could not be saved.",
                systemImage: "exclamationmark.triangle",
                undoTitle: "Edit Draft",
                duration: 30
            ) { [weak self] in
                self?.router.presentCompose(.editDraft(localDraftId: draftId))
            }
            return
        }

        let saved = failures.filter { !$0.isLocalOnly }
        let unmentioned = saved.filter { !wasOffered($0) }
        if !unmentioned.isEmpty {
            router.showUndoBanner(
                message: unmentioned.contains { $0.isUnsentEmail }
                    ? "Email not sent. It is still in your drafts."
                    : "A change could not be saved.",
                systemImage: "exclamationmark.triangle",
                duration: 10
            )
        }
        // Drafts offered above and saved since need no second mention.
        if !saved.isEmpty {
            try? await engine.acknowledgeFailures(ids: saved.flatMap(\.ids))
        }
    }

    private func setIconBadge(_ count: Int) {
        nextBadge = count
        guard badgeTask == nil else { return }
        badgeTask = Task {
            while let count = nextBadge {
                nextBadge = nil
                try? await writeBadge(count)
            }
            badgeTask = nil
        }
    }

    private func applyLocalMetrics(_ snapshot: LocalMetricsSnapshot) {
        if untoldOutcomes != snapshot.untoldOutcomes {
            untoldOutcomes = snapshot.untoldOutcomes
            reportOutboxFailures()
        }
        // This runs after every write, so only what differs is assigned.
        if unreadCount != snapshot.unread {
            unreadCount = snapshot.unread
        }
        // The icon's badge says what the app says; a notification sets it while the app is not running.
        if snapshot.inboxId != nil, badgedCount != snapshot.unread {
            badgedCount = snapshot.unread
            setIconBadge(snapshot.unread)
        }
        if queuedOutboxCount != snapshot.queued {
            queuedOutboxCount = snapshot.queued
        }
        let nseAt = snapshot.nseAt.map { Date(timeIntervalSince1970: $0) }
        if lastSuccessfulNSEWriteAt != nseAt {
            lastSuccessfulNSEWriteAt = nseAt
        }
        if router.selectedDestination == nil, let inboxId = snapshot.inboxId {
            router.selectedDestination = .mailbox(id: inboxId)
        }
        if isAwaitingInitialInboxLoad {
            if snapshot.inboxId != nil, snapshot.hasInboxThread {
                isAwaitingInitialInboxLoad = false
            } else if snapshot.inboxId != nil, initialSyncStatusText == "Syncing mailboxes…" {
                initialSyncStatusText = "Syncing messages…"
            }
        }
    }

    private nonisolated static func fetchInboxMailbox(accountId: String, in db: Database) throws -> MailboxRecord? {
        if let byRole = try MailboxRecord.fetchOne(
            db,
            sql: "SELECT * FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
            arguments: [accountId, StorageConstants.MailboxRole.inbox]
        ) {
            return byRole
        }
        return try MailboxRecord.fetchOne(
            db,
            sql: "SELECT * FROM mailboxes WHERE accountId = ? AND LOWER(name) = ? LIMIT 1",
            arguments: [accountId, StorageConstants.MailboxRole.inbox]
        )
    }

    private func hasCompletedBootstrap(for accountId: String) -> Bool {
        (try? database.reader.read { db -> Bool in
            let token = try String.fetchOne(
                db,
                sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, SyncDataType.email.rawValue]
            )
            return token != nil && !token!.isEmpty
        }) ?? false
    }

    private func hasCachedInitialData(for accountId: String) -> Bool {
        (try? database.reader.read { db -> Bool in
            guard let inbox = try Self.fetchInboxMailbox(accountId: accountId, in: db) else {
                return false
            }
            let hasThread = (try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM thread_mailbox_summaries WHERE accountId = ? AND mailboxId = ? LIMIT 1",
                arguments: [accountId, inbox.id]
            )) != nil
            if hasThread {
                return true
            }
            let token = try String.fetchOne(
                db,
                sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, SyncDataType.email.rawValue]
            )
            return token != nil && !token!.isEmpty
        }) ?? false
    }

    // MARK: - Private Session Restoration & Background Sync

    /// Does what launch had to put off while the device was locked.
    func resumeLaunchWork() {
        if isAwaitingKeychain {
            let work = lifecycle.beginWork("FastermailRestore")
            restoreStoredSessionIfPresent()
            Task { await lifecycle.endWork(work) }
        } else if isAccountCleanupDeferred {
            removeOtherAccounts()
        }
    }

    private func restoreStoredSessionIfPresent() {
        // Signed out by the user, even if the Keychain would not give up the credentials.
        let isSignOutPending = settings.isSignOutPending
        var storedToken: String?
        var storedId: String?
        if !isSignOutPending {
            do {
                storedToken = try keychain.string(forKey: CredentialKey.apiToken)
                storedId = try keychain.string(forKey: CredentialKey.accountId)
            } catch {
                // Unreadable says nothing about being signed out. Tried again once it may be readable.
                isAwaitingKeychain = true
                return
            }
        }
        guard let token = storedToken, !token.isEmpty, let storedAccountId = storedId, !storedAccountId.isEmpty else {
            // Erasing waits for the device to be unlocked: deleting by mistake is far worse than late.
            guard isProtectedDataAvailable() else {
                isAwaitingKeychain = true
                return
            }
            isAwaitingKeychain = false
            isAuthenticated = false
            // Signed out. Finishes a sign-out that was cut short, and cleans up after earlier versions,
            // which left the mail behind.
            launchCleanupTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let work = await lifecycle.beginTeardown()
                if isSignOutPending {
                    wipeCredentials()
                }
                await eraseLocalData()
                await lifecycle.endWork(work)
            }
            return
        }
        isAwaitingKeychain = false

        let storedURLString = try? keychain.string(forKey: CredentialKey.sessionURL)
        let sessionURL = storedURLString.flatMap(URL.init(string:)) ?? JMAPClientConfiguration.defaultFastmailSessionURL
        let storedEmail = (try? keychain.string(forKey: CredentialKey.accountEmail)) ?? ""
        let storedName = (try? keychain.string(forKey: CredentialKey.accountDisplayName)) ?? storedEmail

        let storedAccountRecord = try? database.reader.read { db in
            try AccountRecord.fetchOne(
                db,
                sql: "SELECT * FROM accounts WHERE accountId = ?",
                arguments: [storedAccountId]
            )
        }
        let seededSession = storedAccountRecord.flatMap(Self.makeSeededSession(from:))

        let db = database
        let acctId = storedAccountId
        let sessURL = sessionURL
        let persistRefreshedSession: @Sendable (JMAPSession) -> Void = { refreshed in
            Task.detached(priority: .utility) {
                try? await db.writer.write { db in
                    let existing = try AccountRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM accounts WHERE accountId = ?",
                        arguments: [acctId]
                    )
                    let updated = SyncRecordMapper.accountRecord(
                        from: refreshed,
                        accountId: acctId,
                        sessionUrl: sessURL,
                        existing: existing
                    )
                    try updated.save(db)
                }
            }
        }

        let client = JMAPClient(
            sessionURL: sessionURL,
            bearerToken: token,
            urlSession: jmapURLSession,
            initialSession: seededSession,
            onSessionRefreshed: persistRefreshedSession
        )
        // Subsequent launches open cached SQLite immediately with zero loading blocker.
        isAwaitingInitialInboxLoad = false
        activateAccount(
            accountId: storedAccountId,
            email: storedEmail,
            displayName: storedName,
            sessionURL: sessionURL,
            client: client
        )
        // Before anything downloads.
        removeOtherAccounts()

        if seededSession != nil {
            Task(priority: .utility) {
                await client.refreshSessionInBackground()
            }
        }

        startLiveSync()
    }

    /// Removes what another account left, which an earlier version could on signing in again.
    private func removeOtherAccounts() {
        guard let accountId else { return }
        guard isProtectedDataAvailable() else {
            isAccountCleanupDeferred = true
            return
        }
        isAccountCleanupDeferred = false
        // Only reads, so that an ordinary launch takes no write lock. A removal cut short after the rows
        // went has left none to find, so it is also remembered.
        guard settings.isAccountCleanupPending || (try? database.hasRows(otherThan: accountId)) == true else { return }
        settings.isAccountCleanupPending = true
        attachmentCache.removeAll()
        let work = lifecycle.beginWork("FastermailAccountCleanup")
        launchCleanupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await database.eraseAccounts(keeping: accountId)
                settings.isAccountCleanupPending = false
            } catch {
                // Tried again at the next launch.
                Self.logger.error("Failed to remove another account's mail: \(error.localizedDescription, privacy: .public)")
            }
            await lifecycle.endWork(work)
        }
    }

    /// Reconstructs a cold-launch `JMAPSession` from a persisted `AccountRecord` so initial
    /// `Email/get` and attachment downloads can execute immediately without waiting on `GET /jmap/session`.
    public nonisolated static func makeSeededSession(from account: AccountRecord) -> JMAPSession? {
        guard let apiUrl = account.apiUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiUrl.isEmpty,
              URL(string: apiUrl) != nil,
              let downloadUrl = account.downloadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !downloadUrl.isEmpty,
              let uploadUrl = account.uploadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uploadUrl.isEmpty,
              let eventSourceUrl = account.eventSourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !eventSourceUrl.isEmpty
        else {
            return nil
        }

        let coreCap = StorageJSON.decode(CoreCapability.self, from: account.limitsJson) ?? CoreCapability()
        let coreCapJSON: JSONValue = [
            "maxSizeUpload": .int(coreCap.maxSizeUpload),
            "maxConcurrentUpload": .int(Int64(coreCap.maxConcurrentUpload)),
            "maxSizeRequest": .int(coreCap.maxSizeRequest),
            "maxConcurrentRequests": .int(Int64(coreCap.maxConcurrentRequests)),
            "maxCallsInRequest": .int(Int64(coreCap.maxCallsInRequest)),
            "maxObjectsInGet": .int(Int64(coreCap.maxObjectsInGet)),
            "maxObjectsInSet": .int(Int64(coreCap.maxObjectsInSet)),
            "collationAlgorithms": .array(coreCap.collationAlgorithms.map { .string($0) }),
        ]

        // `capabilitiesJson` may be either `[String: JSONValue]` (from `persistAccountAndCredentials`)
        // or `[String: Bool]` (from `SyncRecordMapper.accountRecord`). Support both seamlessly.
        var supportsContacts = false
        var capabilities: [String: JSONValue] = [
            JMAPCapability.core: coreCapJSON,
            JMAPCapability.mail: .object([:]),
            JMAPCapability.submission: .object([:]),
        ]
        if let rawCaps = StorageJSON.decode([String: JSONValue].self, from: account.capabilitiesJson) {
            for (key, value) in rawCaps {
                if case .bool(let flag) = value {
                    if flag {
                        if key == JMAPCapability.contacts { supportsContacts = true }
                        if capabilities[key] == nil {
                            capabilities[key] = .object([:])
                        }
                    }
                } else {
                    if key == JMAPCapability.contacts { supportsContacts = true }
                    if key != JMAPCapability.core {
                        capabilities[key] = value
                    }
                }
            }
        }
        if supportsContacts {
            capabilities[JMAPCapability.contacts] = capabilities[JMAPCapability.contacts] ?? .object([:])
        }

        let maxDelayedSend: Int = {
            if let limits = StorageJSON.decode([String: Int64].self, from: account.limitsJson),
               let delayed = limits["maxDelayedSend"], delayed > 0
            {
                return Int(delayed)
            }
            return 0
        }()

        var mailCapDict: [String: JSONValue] = [:]
        if account.parsedMailboxMode == .folders {
            mailCapDict["maxMailboxesPerEmail"] = .int(1)
        }
        var submissionCapDict: [String: JSONValue] = [:]
        if maxDelayedSend > 0 {
            submissionCapDict["maxDelayedSend"] = .int(Int64(maxDelayedSend))
        }

        var accountCapabilities: [String: JSONValue] = [
            JMAPCapability.mail: .object(mailCapDict),
            JMAPCapability.submission: .object(submissionCapDict),
        ]
        var primaryAccounts: [String: String] = [
            JMAPCapability.mail: account.accountId,
            JMAPCapability.submission: account.accountId,
        ]
        if supportsContacts {
            accountCapabilities[JMAPCapability.contacts] = .object([:])
            primaryAccounts[JMAPCapability.contacts] = account.accountId
        }

        let resolvedUsername = account.username.isEmpty ? account.email : account.username
        let resolvedName = account.displayName.isEmpty ? resolvedUsername : account.displayName

        return JMAPSession(
            capabilities: capabilities,
            accounts: [
                account.accountId: JMAPAccount(
                    name: resolvedName,
                    isPersonal: true,
                    isReadOnly: false,
                    accountCapabilities: accountCapabilities
                )
            ],
            primaryAccounts: primaryAccounts,
            username: resolvedUsername,
            apiUrl: apiUrl,
            downloadUrl: downloadUrl,
            uploadUrl: uploadUrl,
            eventSourceUrl: eventSourceUrl,
            state: ""
        )
    }

    #if DEBUG
    private func bootAuthenticatedFromDebugArgs(apiToken: String, sessionURL: URL) {
        let existingAccount = try? database.reader.read { db in
            try AccountRecord.fetchOne(db, sql: "SELECT * FROM accounts ORDER BY updatedAt DESC LIMIT 1")
        }

        let initialAccountId = existingAccount?.accountId ?? "acc-1"
        let initialEmail = existingAccount?.email ?? "debug@fastermail.local"
        let initialName = existingAccount?.displayName ?? "Debug Account"

        try? keychain.setString(apiToken, forKey: CredentialKey.apiToken)
        try? keychain.setString(sessionURL.absoluteString, forKey: CredentialKey.sessionURL)
        try? keychain.setString(initialAccountId, forKey: CredentialKey.accountId)

        let client = JMAPClient(sessionURL: sessionURL, bearerToken: apiToken)
        let hasCachedData = existingAccount != nil && hasCachedInitialData(for: initialAccountId)
        if !hasCachedData {
            initialSyncStatusText = "Syncing mailboxes…"
            isAwaitingInitialInboxLoad = true
        } else {
            isAwaitingInitialInboxLoad = false
        }
        activateAccount(
            accountId: initialAccountId,
            email: initialEmail,
            displayName: initialName,
            sessionURL: sessionURL,
            client: client
        )

        backgroundSyncTask?.cancel()
        backgroundSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let session = try await client.discoverSession(forceRefresh: true)
                if let resolvedId = session.primaryMailAccountId {
                    let displayName = session.accounts[resolvedId]?.name ?? session.username
                    try? self.persistAccountAndCredentials(
                        token: apiToken,
                        sessionURL: sessionURL,
                        accountId: resolvedId,
                        email: session.username,
                        displayName: displayName,
                        session: session
                    )
                    if resolvedId != self.accountId {
                        self.router.selectedDestination = nil
                        self.activateAccount(
                            accountId: resolvedId,
                            email: session.username,
                            displayName: displayName,
                            sessionURL: sessionURL,
                            client: client
                        )
                    } else {
                        self.accountEmail = session.username
                        self.accountDisplayName = displayName
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.syncStatus = self.isOffline ? .offline : .failed(error.localizedDescription)
                self.isAwaitingInitialInboxLoad = false
                // Sync and listen all the same; the engine retries.
            }

            self.startLiveSync()
        }
    }
    #endif

    private func activateAccount(
        accountId: String,
        email: String,
        displayName: String,
        sessionURL: URL,
        client: JMAPClient
    ) {
        if self.accountId != accountId {
            if let previous = self.accountId {
                ThreadDocumentRenderCache.retireAccount(previous)
            }
            ThreadDocumentRenderCache.clearAllCaches()
        }
        ThreadDocumentRenderCache.admitAccount(accountId)
        self.accountId = accountId
        self.accountEmail = email
        self.accountDisplayName = displayName
        self.jmapClient = client
        pushCoordinator.allowPush()

        let rollingWindowSeconds: TimeInterval
        #if DEBUG
        if let customDays = launchConfiguration.rollingWindowDays {
            rollingWindowSeconds = TimeInterval(customDays) * 24 * 60 * 60
        } else if Self.isLoopbackURL(sessionURL) {
            // Local FakeJMAPServer fixtures use a fixed deterministic seed clock (2026-03-15)
            // with older-pagination fixtures 120-140 days earlier. A 365-day debug loopback
            // window includes recent fixtures while keeping 120+ day fixtures paginated on demand.
            rollingWindowSeconds = 365 * 24 * 60 * 60
        } else {
            rollingWindowSeconds = 90 * 24 * 60 * 60
        }
        #else
        rollingWindowSeconds = 90 * 24 * 60 * 60
        #endif

        let config = SyncEngineConfiguration(
            rollingWindowSeconds: rollingWindowSeconds,
            defaultUndoSendDelaySeconds: settings.undoSendDelaySeconds
        )
        let engine = SyncEngine(
            accountId: accountId,
            client: client,
            database: database,
            attachmentCache: attachmentCache,
            configuration: config
        )
        self.syncEngine = engine
        startStatusStreamObservation(for: engine)
        updateEngineReachability()

        self.isAuthenticated = true
        refreshLocalMetrics()
        // They may have been read before there was an engine to ask.
        reportOutboxFailures()
        startMetricsObservation(for: accountId)
        router.promotePendingMailtoIfPossible(isAuthenticated: true)
        if let pending = pendingNotificationThread {
            pendingNotificationThread = nil
            openThreadFromNotification(threadId: pending.threadId, accountId: pending.accountId)
        }

        Task { await pushCoordinator.fetchProxyKeyIfNeeded(.accountActivated) }
    }

    private func persistAccountAndCredentials(
        token: String,
        sessionURL: URL,
        accountId: String,
        email: String,
        displayName: String,
        session: JMAPSession
    ) throws {
        try keychain.setString(token, forKey: CredentialKey.apiToken)
        try keychain.setString(sessionURL.absoluteString, forKey: CredentialKey.sessionURL)
        try keychain.setString(accountId, forKey: CredentialKey.accountId)
        try keychain.setString(email, forKey: CredentialKey.accountEmail)
        try keychain.setString(displayName, forKey: CredentialKey.accountDisplayName)

        let now = Date().timeIntervalSince1970
        let detectedMode: MailboxMode = (session.mailCapability(for: accountId)?.maxMailboxesPerEmail == 1)
            ? .folders
            : .labels
        // Respect any manual user override of mailboxMode on reconnect.
        settings.applyDetectedMailboxMode(detectedMode)
        let effectiveMode = settings.mailboxMode

        let record = AccountRecord(
            accountId: accountId,
            displayName: displayName,
            email: email,
            username: session.username,
            sessionUrl: sessionURL.absoluteString,
            apiUrl: session.apiUrl,
            downloadUrl: session.downloadUrl,
            uploadUrl: session.uploadUrl,
            eventSourceUrl: session.eventSourceUrl,
            capabilitiesJson: StorageJSON.encode(session.capabilities),
            limitsJson: SyncRecordMapper.limitsJson(from: session, accountId: accountId),
            mailboxMode: effectiveMode.rawValue,
            createdAt: now,
            updatedAt: now
        )

        try database.writer.write { db in
            try record.save(db)
        }
    }

    /// Has the engine keep synced and listening; it retries by itself until stopped.
    func startLiveSync() {
        backgroundSyncTask?.cancel()
        #if canImport(UIKit)
        // A launch in the background syncs through the handler that caused it.
        guard UIApplication.shared.applicationState != .background else { return }
        #endif
        backgroundSyncTask = Task { @MainActor [weak self] in
            await self?.statusStreamReadyTask?.value
            guard !Task.isCancelled else { return }
            await self?.syncEngine?.startListening()
        }
    }

    private func startStatusStreamObservation(for engine: SyncEngine) {
        statusStreamTask?.cancel()
        statusStreamReadyTask?.cancel()

        let (readyStream, readyContinuation) = AsyncStream.makeStream(of: Void.self)
        statusStreamReadyTask = Task { @MainActor in
            for await _ in readyStream {
                break
            }
        }

        statusStreamTask = Task { @MainActor [weak self, engine] in
            defer { readyContinuation.finish() }
            let stream = await engine.statusUpdates()
            guard !Task.isCancelled, self?.syncEngine === engine else { return }
            var iterator = stream.makeAsyncIterator()
            // Consume and apply the initial replayed status before signaling readiness
            // so subsequent bootstrap/sync launches never race the initial replay.
            if let initialStatus = await iterator.next() {
                guard !Task.isCancelled, let env = self, env.syncEngine === engine else { return }
                env.applyEngineStatus(initialStatus)
            }
            readyContinuation.finish()
            while let newStatus = await iterator.next() {
                guard !Task.isCancelled, let env = self, env.syncEngine === engine else { break }
                env.applyEngineStatus(newStatus)
            }
        }
    }

    private func applyEngineStatus(_ newStatus: SyncStatus) {
        // The end of a sync, or a failure, ends the initial loading screen (even for a genuinely empty Inbox).
        if !isInBackground {
            switch newStatus {
            case .failed:
                isAwaitingInitialInboxLoad = false
            case .idle, .listening:
                switch syncStatus {
                case .bootstrapping, .syncing:
                    // Only the first sync has a screen waiting on this: later ones are followed.
                    if isAwaitingInitialInboxLoad {
                        refreshLocalMetrics()
                        isAwaitingInitialInboxLoad = false
                    }
                case .idle, .listening, .offline, .failed:
                    break
                }
            case .bootstrapping, .syncing, .offline:
                break
            }
        }
        if isOffline {
            switch newStatus {
            case .idle, .listening, .failed:
                syncStatus = .offline
                return
            case .offline:
                syncStatus = .offline
                return
            case .bootstrapping, .syncing:
                break
            }
        }
        if case .bootstrapping(let completed, let total) = newStatus {
            handleBootstrapProgress(completed: completed, total: total)
        } else {
            syncStatus = newStatus
        }
    }

    private func handleBootstrapProgress(completed: Int, total: Int) {
        syncStatus = .bootstrapping(completed: completed, total: total)
        if total > 0 {
            let unit = total == 1 ? "message" : "messages"
            if completed > 0 {
                initialSyncStatusText = "Synced \(completed) of \(total) \(unit)…"
            } else {
                initialSyncStatusText = "Syncing \(total) \(unit)…"
            }
        } else {
            initialSyncStatusText = "Syncing messages…"
        }
        if isAwaitingInitialInboxLoad, completed > 0 {
            refreshLocalMetrics()
        }
    }

    // MARK: - Observers (GRDB, Darwin, Network)

    deinit {
        metricsTask?.cancel()
    }

    private func startMetricsObservation(for accountId: String) {
        metricsTask?.cancel()
        metricsTask = Task { @MainActor [weak self, reader = database.reader] in
            // `refreshLocalMetrics` applies these too, so none is dropped as a repeat.
            await follow(reader, isDuplicate: { _, _ in false }) { db in
                try Self.fetchLocalMetrics(accountId: accountId, in: db)
            } onChange: { snapshot in
                self?.applyLocalMetrics(snapshot)
            }
        }
    }

    private func updateEngineReachability() {
        // One delivery at a time, each reading the latest value, so an older one can't land last.
        let previous = reachabilityTask
        reachabilityTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, let engine = self.syncEngine else { return }
            await engine.setNetworkAvailable(!self.isOffline)
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in
                self?.networkDidChange(isOffline: offline)
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    func networkDidChange(isOffline offline: Bool) {
        let cameOnline = isOffline && !offline
        isOffline = offline
        if cameOnline {
            Task { await pushCoordinator.fetchProxyKeyIfNeeded(.cameOnline) }
        }
        // The engine syncs and reconnects by itself when the network returns.
        updateEngineReachability()
        if offline {
            syncStatus = .offline
            isAwaitingInitialInboxLoad = false
        }
    }

    // MARK: - Resilient Storage Helpers

    private static func openDefaultDatabase() -> (AppGroupDatabase, String?) {
        do {
            return (try AppGroupDatabase.openMainApp(), nil)
        } catch {
            #if DEBUG
            logger.warning("App Group DB open failed in DEBUG (\(error.localizedDescription, privacy: .public)); falling back to Application Support / in-memory.")
            let fallbackDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let fallbackURL = fallbackDir
                .appendingPathComponent("Fastermail", isDirectory: true)
                .appendingPathComponent(StorageConstants.databaseFileName)
            if let db = try? AppGroupDatabase.openMainApp(at: fallbackURL) {
                return (db, nil)
            }
            return (try! AppGroupDatabase.openInMemory(), nil)
            #else
            logger.fault("Failed to open shared App Group database in Release: \(error.localizedDescription, privacy: .public)")
            let message = "Unable to open the shared mail database (\(error.localizedDescription)). Please restart the app or verify available storage."
            // Surface fatal error screen in FastermailApp rather than silently presenting an empty in-memory mailbox.
            return (try! AppGroupDatabase.openInMemory(), message)
            #endif
        }
    }

    private static func openDefaultAttachmentCache(maxBytes: Int64) -> AttachmentDiskCache {
        let cacheRoot: URL
        if let container = try? AppGroupDatabase.appGroupContainerURL() {
            cacheRoot = container.appendingPathComponent("AttachmentCache", isDirectory: true)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            cacheRoot = caches.appendingPathComponent("FastermailAttachments", isDirectory: true)
        }
        if let cache = try? AttachmentDiskCache(rootDirectory: cacheRoot, maxBytes: maxBytes) {
            return cache
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastermailAttachments-\(UUID().uuidString)", isDirectory: true)
        return try! AttachmentDiskCache(rootDirectory: tempRoot, maxBytes: maxBytes)
    }

    private static func makeResilientKeychain() -> any KeychainStoring {
        let shared = SharedKeychain()
        #if DEBUG
        // Probe shared access group; unsigned simulator runs may return errSecMissingEntitlement (-34018).
        do {
            _ = try shared.data(forKey: "__probe__")
            return shared
        } catch StorageError.keychainError(status: -34018) {
            logger.warning("Shared Keychain access group unavailable (-34018) in DEBUG; falling back to app-private Keychain.")
            return SharedKeychain(accessGroup: nil)
        } catch {
            return shared
        }
        #else
        return shared
        #endif
    }

    #if DEBUG
    private static func isLoopbackURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private static func wipeLocalStorageForDebugReset() {
        try? SharedKeychain().deleteAll()
        try? SharedKeychain(accessGroup: nil).deleteAll()

        let fm = FileManager.default
        if let container = try? AppGroupDatabase.appGroupContainerURL() {
            try? fm.removeItem(at: container.appendingPathComponent("Database", isDirectory: true))
            try? fm.removeItem(at: container.appendingPathComponent("AttachmentCache", isDirectory: true))
        }
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: appSupport.appendingPathComponent("Fastermail", isDirectory: true))
        }
    }
    #endif
}
