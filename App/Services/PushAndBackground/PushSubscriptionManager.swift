import CryptoKit
import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Errors thrown during two-step push registration and renewal.
public enum PushRegistrationError: Error, Equatable, Sendable, LocalizedError {
    case missingWorkerBaseURL
    case invalidDeviceToken
    case workerHTTPFailure(statusCode: Int, message: String)
    case missingChannelURLs
    case jmapSubscriptionCreateFailed(String)
    case verificationTimeout
    case verificationDecryptionFailed(String)
    case jmapVerificationUpdateFailed(String)
    case renewalFailed(String)
    case invalidWorkerIdentifier(String)
    case insecureWorkerURL
    case channelNotFound

    public var errorDescription: String? {
        switch self {
        case .missingWorkerBaseURL:
            return "Push worker base URL is not configured."
        case .invalidDeviceToken:
            return "Invalid APNs device token."
        case .workerHTTPFailure(let code, let message):
            return "Push worker request failed (HTTP \(code)): \(message)"
        case .missingChannelURLs:
            return "Push worker response did not include alert/sync webhook URLs."
        case .jmapSubscriptionCreateFailed(let reason):
            return "JMAP PushSubscription creation failed: \(reason)"
        case .verificationTimeout:
            return "Timed out waiting for encrypted JMAP PushVerification challenges."
        case .verificationDecryptionFailed(let reason):
            return "Failed to decrypt JMAP PushVerification payload: \(reason)"
        case .jmapVerificationUpdateFailed(let reason):
            return "JMAP PushSubscription verification failed: \(reason)"
        case .renewalFailed(let reason):
            return "JMAP PushSubscription renewal failed: \(reason)"
        case .invalidWorkerIdentifier(let name):
            return "Push worker returned an invalid \(name)."
        case .insecureWorkerURL:
            return "Push worker URL must use HTTPS."
        case .channelNotFound:
            return "No registered push channel exists on this device."
        }
    }
}

/// Configuration for `PushSubscriptionManager` timing and expiry policies.
public struct PushSubscriptionManagerConfiguration: Sendable {
    /// Requested JMAP `PushSubscription.expires` lifetime (default: 7 days).
    public var subscriptionLifetimeSeconds: TimeInterval
    /// Proactively renew JMAP subscriptions when remaining lifetime falls below this threshold (default: 48 hours).
    public var renewalLeadTimeSeconds: TimeInterval
    /// Maximum attempts when polling `GET /push/verification/:channelId`.
    public var verificationPollMaxAttempts: Int
    /// Delay between verification poll attempts.
    public var verificationPollInterval: Duration
    /// Clock provider for deterministic testing.
    public var now: @Sendable () -> Date

    public init(
        subscriptionLifetimeSeconds: TimeInterval = 7 * 24 * 60 * 60,
        renewalLeadTimeSeconds: TimeInterval = 48 * 60 * 60,
        verificationPollMaxAttempts: Int = 15,
        verificationPollInterval: Duration = .milliseconds(500),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.subscriptionLifetimeSeconds = max(300, subscriptionLifetimeSeconds)
        self.renewalLeadTimeSeconds = max(60, renewalLeadTimeSeconds)
        self.verificationPollMaxAttempts = max(1, verificationPollMaxAttempts)
        self.verificationPollInterval = verificationPollInterval
        self.now = now
    }

    public static let `default` = PushSubscriptionManagerConfiguration()
}

/// Outcome of a successful two-step push registration.
public struct PushRegistrationResult: Equatable, Sendable {
    public let channelId: String
    public let deviceId: String
    public let deviceKey: String
    public let alertSubscriptionId: String
    public let syncSubscriptionId: String
    public let alertExpiresAt: Date?
    public let syncExpiresAt: Date?
    public let healthStatus: PushHealthStatus
}

/// Outcome of checking & renewing existing JMAP `PushSubscription`s.
public enum PushRenewalOutcome: Equatable, Sendable {
    case upToDate(alertExpiresAt: Date?, syncExpiresAt: Date?)
    case renewed(alertExpiresAt: Date?, syncExpiresAt: Date?)
    case reRegistered(PushRegistrationResult)
    case skippedNotRegistered
}

/// Manages two-step Push registration, local RFC 8291 `PushVerification` decryption,
/// proactive JMAP subscription renewal, APNs token rotation, and live Worker health status checks.
///
/// What `cloud/fastermail-worker` receives:
/// - The Fastmail token, so it can check that new mail is in the Inbox before alerting. The Worker
///   stores it encrypted and deletes it with the channel.
/// - NEVER email content or the RFC 8291 private/auth secrets.
/// - Stores RFC 8291 keys, `deviceClientId`, and `deviceKey` (for `ImageProxyRewriter`) in the
///   shared App Group Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
public actor PushSubscriptionManager {
    private let keychain: any KeychainStoring
    private let urlSession: URLSession
    private let authProvider: any PushWorkerAuthProviding
    private let configuration: PushSubscriptionManagerConfiguration
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private struct InFlightRegistration {
        let id: UUID
        let token: String
        let forced: Bool
        let task: Task<PushRegistrationResult, Error>
    }

    private var inFlightRegistration: InFlightRegistration?
    private var pendingForceRegistration: (
        token: String,
        workerBaseURL: URL,
        jmapClient: JMAPClient,
        apnsEnvironment: APNsEnvironment
    )?

    public init(
        keychain: any KeychainStoring,
        urlSession: URLSession = .shared,
        authProvider: any PushWorkerAuthProviding,
        configuration: PushSubscriptionManagerConfiguration = .default
    ) {
        self.keychain = keychain
        self.urlSession = urlSession
        self.authProvider = authProvider
        self.configuration = configuration
    }

    // MARK: - Stable Install-Scoped Identifiers & Stored State

    /// Returns the stable install-scoped `deviceClientId` persisted in the shared App Group Keychain,
    /// generating a fresh UUID on first launch.
    public func deviceClientId() throws -> String {
        if let existing = try keychain.string(forKey: PushKeychainKey.deviceClientId),
           !existing.isEmpty
        {
            return existing
        }
        let generated = "fm-\(UUID().uuidString.lowercased())"
        try keychain.setString(generated, forKey: PushKeychainKey.deviceClientId)
        return generated
    }

    /// Returns the persisted per-device HMAC `deviceKey` (base64url) used by `ImageProxyRewriter`.
    public func storedDeviceKey() -> String? {
        WorkerProxyKey.load(from: keychain)?.deviceKey
    }

    /// Returns the persisted `deviceId` confirmed by the Push Worker.
    public func storedWorkerDeviceId() -> String? {
        try? keychain.string(forKey: PushKeychainKey.workerDeviceId)
    }

    // MARK: - Fastmail Credentials for the Worker

    /// The signed-in account's credentials, or nil if it is not on Fastmail's own server, which is
    /// the only one the Worker talks to.
    private func fastmailCredentials() -> WorkerFastmailCredentials? {
        guard let token = try? keychain.string(forKey: AppEnvironment.CredentialKey.apiToken),
              !token.isEmpty,
              let accountId = try? keychain.string(forKey: AppEnvironment.CredentialKey.accountId),
              !accountId.isEmpty
        else {
            return nil
        }
        let fastmailURL = JMAPClientConfiguration.defaultFastmailSessionURL
        let sessionURL = (try? keychain.string(forKey: AppEnvironment.CredentialKey.sessionURL)) ?? fastmailURL.absoluteString
        guard let url = URL(string: sessionURL), url.scheme == "https", url.host() == fastmailURL.host() else {
            return nil
        }
        return WorkerFastmailCredentials(accountId: accountId, token: token)
    }

    /// Whether the current channel was registered with the account's current credentials.
    private func workerHasCurrentCredentials() -> Bool {
        let registered = try? keychain.string(forKey: PushKeychainKey.workerFastmailCredentialsHash)
        return registered == fastmailCredentials().map(Self.hash(of:))
    }

    private static func hash(of credentials: WorkerFastmailCredentials) -> String {
        SHA256.hash(data: Data("\(credentials.accountId)|\(credentials.token)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - Two-Step Push Registration

    /// Executes the full two-step push registration flow:
    /// 1. Loads or generates RFC 8291 keypair (`p256dh` + `auth`) in shared Keychain.
    /// 2. Registers dual push channel with `cloud/fastermail-worker` (`POST /push/register`), storing
    ///    the returned `deviceKey` in shared Keychain for `ImageProxyRewriter`.
    /// 3. Creates two JMAP `PushSubscription`s:
    ///    - `/push/alert/:channelId` (`types: ["EmailDelivery"]`)
    ///    - `/push/sync/:channelId` (`types: ["Email", "Mailbox"]`)
    /// 4. Polls `GET /push/verification/:channelId`, decrypts both `PushVerification` challenges locally
    ///    using `RFC8291Crypto`, and completes `PushSubscription/set { verificationCode }`.
    /// 5. Activates the Worker channel (`POST /push/activate`) and fetches `GET /push/status/:channelId`.
    ///
    /// Automatically cleans up any superseded channel/subscriptions on APNs token rotation or `force == true`.
    /// Serialized inside the actor so concurrent callers share one in-flight registration (or queue
    /// a single pending `force: true` run if a token rotation arrives mid-flight).
    public func registerPush(
        deviceTokenHex rawToken: String,
        workerBaseURL: URL,
        jmapClient: JMAPClient,
        apnsEnvironment: APNsEnvironment = .detectCurrent(),
        force: Bool = false
    ) async throws -> PushRegistrationResult {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidHexDeviceToken(token) else {
            throw PushRegistrationError.invalidDeviceToken
        }
        guard Self.isAllowedWorkerURL(workerBaseURL) else {
            throw PushRegistrationError.insecureWorkerURL
        }
        try Task.checkCancellation()

        if let existing = inFlightRegistration {
            if !force && existing.token == token {
                return try await existing.task.value
            }
            if force && existing.forced && existing.token == token {
                return try await existing.task.value
            }
            // Queue the latest forced / rotated-token request behind the active registration.
            pendingForceRegistration = (token, workerBaseURL, jmapClient, apnsEnvironment)
            _ = try? await existing.task.value
            if Task.isCancelled {
                pendingForceRegistration = nil
                throw CancellationError()
            }

            // After awaiting, if another caller already picked up our pending work, join it;
            // otherwise consume the pending request and execute serially.
            if let next = pendingForceRegistration {
                pendingForceRegistration = nil
                return try await registerPush(
                    deviceTokenHex: next.token,
                    workerBaseURL: next.workerBaseURL,
                    jmapClient: next.jmapClient,
                    apnsEnvironment: next.apnsEnvironment,
                    force: true
                )
            }
            if let running = inFlightRegistration {
                return try await running.task.value
            }
            return try await registerPush(
                deviceTokenHex: token,
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: apnsEnvironment,
                force: true
            )
        }

        let regId = UUID()
        let task = Task<PushRegistrationResult, Error> {
            try await self.performRegisterPush(
                token: token,
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: apnsEnvironment,
                force: force
            )
        }
        inFlightRegistration = InFlightRegistration(id: regId, token: token, forced: force, task: task)
        defer {
            if inFlightRegistration?.id == regId {
                inFlightRegistration = nil
            }
        }
        // The registration is a task of its own, for others to join; cancelling who started it still
        // ends it, and it rolls back.
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performRegisterPush(
        token: String,
        workerBaseURL: URL,
        jmapClient: JMAPClient,
        apnsEnvironment: APNsEnvironment,
        force: Bool
    ) async throws -> PushRegistrationResult {
        // Compare against `lastRegisteredApnsToken` (written ONLY after successful registration),
        // never `apnsDeviceToken` (which the coordinator updates immediately on iOS token delivery),
        // so cold-launch token rotation is always detected even after a prior failed attempt.
        let previousRegisteredToken = try? keychain.string(forKey: PushKeychainKey.lastRegisteredApnsToken)
        let previousEnv = try? keychain.string(forKey: PushKeychainKey.apnsEnvironment)
        let previousChannelId = try? keychain.string(forKey: PushKeychainKey.workerChannelId)
        let previousAlertSubId = try? keychain.string(forKey: PushKeychainKey.jmapAlertSubscriptionId)
        let previousSyncSubId = try? keychain.string(forKey: PushKeychainKey.jmapSyncSubscriptionId)

        let fastmail = fastmailCredentials()

        // If already registered with the exact same APNs token + environment and not forced, check health/renewal instead.
        if !force,
           workerHasCurrentCredentials(),
           previousRegisteredToken == token,
           previousEnv == apnsEnvironment.rawValue,
           let existingChannelId = previousChannelId, Self.isValidWorkerIdentifier(existingChannelId),
           let existingDeviceId = try? keychain.string(forKey: PushKeychainKey.workerDeviceId),
           Self.isValidWorkerIdentifier(existingDeviceId),
           let existingDeviceKey = storedDeviceKey(),
           let existingAlertSubId = previousAlertSubId, !existingAlertSubId.isEmpty,
           let existingSyncSubId = previousSyncSubId, !existingSyncSubId.isEmpty
        {
            let status = await fetchPushHealth(
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: apnsEnvironment
            )
            if status.state == .active,
               status.alertSubscriptionId == existingAlertSubId,
               status.syncSubscriptionId == existingSyncSubId
            {
                return PushRegistrationResult(
                    channelId: existingChannelId,
                    deviceId: existingDeviceId,
                    deviceKey: existingDeviceKey,
                    alertSubscriptionId: existingAlertSubId,
                    syncSubscriptionId: existingSyncSubId,
                    alertExpiresAt: status.alertExpiresAt,
                    syncExpiresAt: status.syncExpiresAt,
                    healthStatus: status
                )
            }
        }

        // Step 1: Ensure stable install-scoped deviceClientId & RFC 8291 keypair in shared Keychain.
        let clientId = try deviceClientId()
        let keyPair = try RFC8291Crypto.loadOrGenerateKeyPair(keychain: keychain)

        // Step 2: Register dual channel with Worker (`POST /push/register`).
        // Keep ALL new channel & subscription state in locals until `postWorkerActivate` succeeds!
        let preferredDeviceId = (try? keychain.string(forKey: PushKeychainKey.workerDeviceId)) ?? clientId
        try Task.checkCancellation()
        // Not to be cut off: the Worker may already have the token, and only the reply names the channel
        // to delete.
        let registerResp = try await Task {
            try await self.postWorkerRegister(
                workerBaseURL: workerBaseURL,
                preferredDeviceId: preferredDeviceId,
                deviceTokenHex: token,
                apnsEnvironment: apnsEnvironment,
                fastmail: fastmail
            )
        }.value

        guard Self.isValidWorkerIdentifier(registerResp.channelId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("channelId")
        }
        guard Self.isValidWorkerIdentifier(registerResp.deviceId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("deviceId")
        }
        guard let alertUrl = registerResp.alertUrl, !alertUrl.isEmpty,
              let syncUrl = registerResp.syncUrl, !syncUrl.isEmpty
        else {
            await Task { try? await self.deleteWorkerChannel(workerBaseURL: workerBaseURL, channelId: registerResp.channelId) }.value
            throw PushRegistrationError.missingChannelURLs
        }

        var createdSubIds: [String] = []
        let alertSubId: String
        let syncSubId: String
        let alertExpiresAt: Date?
        let syncExpiresAt: Date?

        do {
            // Step 3: Create both JMAP PushSubscriptions (alert = EmailDelivery, sync = Email + Mailbox).
            let requestedExpires = configuration.now().addingTimeInterval(configuration.subscriptionLifetimeSeconds)
            // Fastmail rejects a second live subscription with the same `deviceClientId`
            // (`alreadyExists`). The kind keeps alert and sync apart; the per-attempt suffix lets a
            // re-registration create its replacements before the old subscriptions are destroyed.
            let attemptId = UUID().uuidString.prefix(8).lowercased()
            let createPayloads: [String: PushSubscriptionCreate] = [
                "alert": PushSubscriptionCreate(
                    deviceClientId: "\(clientId)-alert-\(attemptId)",
                    url: alertUrl,
                    keys: keyPair.pushKeys,
                    expires: requestedExpires,
                    types: ["EmailDelivery"]
                ),
                "sync": PushSubscriptionCreate(
                    deviceClientId: "\(clientId)-sync-\(attemptId)",
                    url: syncUrl,
                    keys: keyPair.pushKeys,
                    expires: requestedExpires,
                    types: ["Email", "Mailbox"]
                ),
            ]

            try Task.checkCancellation()
            // Likewise: the reply names the subscriptions to destroy.
            let setResp = try await Task { try await jmapClient.setPushSubscriptions(create: createPayloads) }.value
            if let created = setResp.created {
                createdSubIds = created.values.map(\.id)
            }
            try Task.checkCancellation()
            if let notCreated = setResp.notCreated, !notCreated.isEmpty {
                let reason = notCreated.map { "\($0.key): \($0.value.type)" }.sorted().joined(separator: ", ")
                throw PushRegistrationError.jmapSubscriptionCreateFailed(reason)
            }
            guard let alertCreated = setResp.created?["alert"],
                  let syncCreated = setResp.created?["sync"]
            else {
                throw PushRegistrationError.jmapSubscriptionCreateFailed("Missing created alert or sync subscription")
            }

            alertSubId = alertCreated.id
            syncSubId = syncCreated.id
            alertExpiresAt = alertCreated.expires ?? requestedExpires
            syncExpiresAt = syncCreated.expires ?? requestedExpires

            // Step 4: Poll GET /push/verification/:channelId and decrypt both PushVerification challenges locally.
            let verificationCodes = try await pollAndDecryptVerifications(
                workerBaseURL: workerBaseURL,
                channelId: registerResp.channelId,
                deviceId: registerResp.deviceId,
                expectedSubscriptionIds: Set([alertSubId, syncSubId]),
                keyPair: keyPair
            )

            guard let alertCode = verificationCodes[alertSubId],
                  let syncCode = verificationCodes[syncSubId]
            else {
                throw PushRegistrationError.verificationTimeout
            }

            // Step 5: Complete JMAP PushSubscription/set { verificationCode } for both subscriptions.
            let verifySetResp = try await jmapClient.setPushSubscriptions(
                update: [
                    alertSubId: .pushSubscriptionUpdate(verificationCode: alertCode),
                    syncSubId: .pushSubscriptionUpdate(verificationCode: syncCode),
                ]
            )
            if let notUpdated = verifySetResp.notUpdated, !notUpdated.isEmpty {
                let reason = notUpdated.map { "\($0.key): \($0.value.type)" }.sorted().joined(separator: ", ")
                throw PushRegistrationError.jmapVerificationUpdateFailed(reason)
            }

            // Step 6: Activate the Worker channel (POST /push/activate) so real pushes now flow to APNs.
            _ = try await postWorkerActivate(
                workerBaseURL: workerBaseURL,
                channelId: registerResp.channelId,
                deviceId: registerResp.deviceId
            )
            try Task.checkCancellation()
        } catch {
            // Roll back any newly created JMAP subscriptions and new Worker channel so nothing leaks
            // and the previous Keychain state remains intact for retry.
            // In a task of its own, as this one may be cancelled.
            await Task { [createdSubIds] in
                if !createdSubIds.isEmpty {
                    _ = try? await jmapClient.setPushSubscriptions(destroy: createdSubIds)
                }
                try? await self.deleteWorkerChannel(workerBaseURL: workerBaseURL, channelId: registerResp.channelId)
            }.value
            throw error
        }

        // Commit all new channel/subscription metadata to Keychain ONLY after activation succeeds,
        // writing `lastRegisteredApnsToken` last.
        try storeProxyKey(registerResp.deviceKey, deviceId: registerResp.deviceId)
        try keychain.setString(registerResp.channelId, forKey: PushKeychainKey.workerChannelId)
        try keychain.setString(alertUrl, forKey: PushKeychainKey.workerAlertURL)
        try keychain.setString(syncUrl, forKey: PushKeychainKey.workerSyncURL)
        try keychain.setString(alertSubId, forKey: PushKeychainKey.jmapAlertSubscriptionId)
        try keychain.setString(syncSubId, forKey: PushKeychainKey.jmapSyncSubscriptionId)
        try keychain.setString(apnsEnvironment.rawValue, forKey: PushKeychainKey.apnsEnvironment)
        try keychain.setString(token, forKey: PushKeychainKey.apnsDeviceToken)
        if let fastmail {
            try keychain.setString(Self.hash(of: fastmail), forKey: PushKeychainKey.workerFastmailCredentialsHash)
        } else {
            try keychain.delete(forKey: PushKeychainKey.workerFastmailCredentialsHash)
        }
        try keychain.setString(token, forKey: PushKeychainKey.lastRegisteredApnsToken)

        // Best-effort cleanup of superseded JMAP subscriptions & old Worker channel after rotation.
        let obsoleteSubIds = [previousAlertSubId, previousSyncSubId]
            .compactMap { $0 }
            .filter { !$0.isEmpty && $0 != alertSubId && $0 != syncSubId }
        // Even if cancelled by now: the Keychain no longer names these, so nothing else would remove them.
        await Task {
            if !obsoleteSubIds.isEmpty {
                _ = try? await jmapClient.setPushSubscriptions(destroy: obsoleteSubIds)
            }
            if let previousChannelId,
               Self.isValidWorkerIdentifier(previousChannelId),
               previousChannelId != registerResp.channelId
            {
                try? await self.deleteWorkerChannel(workerBaseURL: workerBaseURL, channelId: previousChannelId)
            }
        }.value

        // Step 7: Fetch live push health from GET /push/status/:channelId.
        let health = await fetchPushHealth(
            workerBaseURL: workerBaseURL,
            jmapClient: jmapClient,
            apnsEnvironment: apnsEnvironment
        )

        return PushRegistrationResult(
            channelId: registerResp.channelId,
            deviceId: registerResp.deviceId,
            deviceKey: registerResp.deviceKey,
            alertSubscriptionId: alertSubId,
            syncSubscriptionId: syncSubId,
            alertExpiresAt: alertExpiresAt,
            syncExpiresAt: syncExpiresAt,
            healthStatus: health
        )
    }

    // MARK: - Image Proxy Key

    /// Asks the Worker for this device's image proxy key alone, which needs neither notification
    /// permission nor an APNs token. Returns the key, now stored.
    public func fetchProxyKey(workerBaseURL: URL) async throws -> String {
        guard Self.isAllowedWorkerURL(workerBaseURL) else {
            throw PushRegistrationError.insecureWorkerURL
        }
        // The same choice as registration, so both end up with one id and key.
        let preferredDeviceId = try keychain.string(forKey: PushKeychainKey.workerDeviceId) ?? deviceClientId()
        let response: WorkerProxyKeyResponse = try await postForDevice(
            path: "/push/proxy-key",
            workerBaseURL: workerBaseURL,
            preferredDeviceId: preferredDeviceId
        ) { WorkerProxyKeyRequest(deviceId: $0) }

        guard Self.isValidWorkerIdentifier(response.deviceId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("deviceId")
        }
        guard Base64URL.decode(response.deviceKey)?.count == 32 else {
            throw PushRegistrationError.invalidWorkerIdentifier("deviceKey")
        }
        // Signing out cancels this, then wipes the Keychain.
        try Task.checkCancellation()
        try storeProxyKey(response.deviceKey, deviceId: response.deviceId)
        return response.deviceKey
    }

    private func storeProxyKey(_ deviceKey: String, deviceId: String) throws {
        try WorkerProxyKey(deviceId: deviceId, deviceKey: deviceKey).store(in: keychain)
        try keychain.setString(deviceId, forKey: PushKeychainKey.workerDeviceId)
    }

    // MARK: - Proactive Renewal (App Launch & BGProcessingTask)

    /// Checks `PushSubscription/get` and proactively renews `expires` before lapse, or
    /// re-registers if either subscription has disappeared from the server.
    public func checkAndRenewSubscriptionsIfNeeded(
        workerBaseURL: URL,
        jmapClient: JMAPClient,
        apnsEnvironment: APNsEnvironment = .detectCurrent()
    ) async throws -> PushRenewalOutcome {
        guard Self.isAllowedWorkerURL(workerBaseURL) else {
            throw PushRegistrationError.insecureWorkerURL
        }

        // Wait for any in-flight registration to settle so launch/background renewal never races it.
        if let existing = inFlightRegistration {
            let result = try await existing.task.value
            return .reRegistered(result)
        }

        // If the APNs token rotated or the user signed in with another Fastmail token since the last
        // successful registration, re-register immediately. This also hands the Fastmail token to the
        // Worker for channels registered by app versions that did not send it.
        let currentToken = try? keychain.string(forKey: PushKeychainKey.apnsDeviceToken)
        let lastRegisteredToken = try? keychain.string(forKey: PushKeychainKey.lastRegisteredApnsToken)
        if let currentToken, !currentToken.isEmpty,
           currentToken != lastRegisteredToken || !workerHasCurrentCredentials()
        {
            let result = try await registerPush(
                deviceTokenHex: currentToken,
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: apnsEnvironment,
                force: true
            )
            return .reRegistered(result)
        }

        guard let alertSubId = try? keychain.string(forKey: PushKeychainKey.jmapAlertSubscriptionId),
              let syncSubId = try? keychain.string(forKey: PushKeychainKey.jmapSyncSubscriptionId),
              !alertSubId.isEmpty,
              !syncSubId.isEmpty
        else {
            if let token = currentToken, !token.isEmpty {
                let result = try await registerPush(
                    deviceTokenHex: token,
                    workerBaseURL: workerBaseURL,
                    jmapClient: jmapClient,
                    apnsEnvironment: apnsEnvironment,
                    force: true
                )
                return .reRegistered(result)
            }
            return .skippedNotRegistered
        }

        let getResp = try await jmapClient.getPushSubscriptions(ids: [alertSubId, syncSubId])
        let byId = Dictionary(getResp.list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        guard let alertSub = byId[alertSubId], let syncSub = byId[syncSubId] else {
            // One or both subscriptions expired/disappeared on the JMAP server — re-register cleanly.
            guard let token = try? keychain.string(forKey: PushKeychainKey.apnsDeviceToken), !token.isEmpty else {
                return .skippedNotRegistered
            }
            let result = try await registerPush(
                deviceTokenHex: token,
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: apnsEnvironment,
                force: true
            )
            return .reRegistered(result)
        }

        let now = configuration.now()
        let thresholdDate = now.addingTimeInterval(configuration.renewalLeadTimeSeconds)
        let newExpires = now.addingTimeInterval(configuration.subscriptionLifetimeSeconds)

        var updates: [String: PatchObject] = [:]
        if let exp = alertSub.expires, exp <= thresholdDate {
            updates[alertSubId] = .pushSubscriptionUpdate(expires: newExpires)
        }
        if let exp = syncSub.expires, exp <= thresholdDate {
            updates[syncSubId] = .pushSubscriptionUpdate(expires: newExpires)
        }

        guard !updates.isEmpty else {
            return .upToDate(alertExpiresAt: alertSub.expires, syncExpiresAt: syncSub.expires)
        }

        let updateResp = try await jmapClient.setPushSubscriptions(update: updates)
        if let notUpdated = updateResp.notUpdated, !notUpdated.isEmpty {
            if let token = try? keychain.string(forKey: PushKeychainKey.apnsDeviceToken), !token.isEmpty {
                let result = try await registerPush(
                    deviceTokenHex: token,
                    workerBaseURL: workerBaseURL,
                    jmapClient: jmapClient,
                    apnsEnvironment: apnsEnvironment,
                    force: true
                )
                return .reRegistered(result)
            }
            let reason = notUpdated.map { "\($0.key): \($0.value.type)" }.sorted().joined(separator: ", ")
            throw PushRegistrationError.renewalFailed(reason)
        }

        let finalAlertExp = updates[alertSubId] != nil ? newExpires : alertSub.expires
        let finalSyncExp = updates[syncSubId] != nil ? newExpires : syncSub.expires
        return .renewed(alertExpiresAt: finalAlertExp, syncExpiresAt: finalSyncExp)
    }

    // MARK: - Live Push Health Status (`GET /push/status/:channelId`)

    /// Fetches live channel telemetry from `GET /push/status/:channelId` and combines it with
    /// JMAP subscription expiry metadata for Settings UI.
    public func fetchPushHealth(
        workerBaseURL: URL?,
        jmapClient: JMAPClient?,
        apnsEnvironment: APNsEnvironment = .detectCurrent()
    ) async -> PushHealthStatus {
        let now = configuration.now()
        let storedToken = try? keychain.string(forKey: PushKeychainKey.apnsDeviceToken)
        let channelId = try? keychain.string(forKey: PushKeychainKey.workerChannelId)
        let deviceId = try? keychain.string(forKey: PushKeychainKey.workerDeviceId)
        let alertSubId = try? keychain.string(forKey: PushKeychainKey.jmapAlertSubscriptionId)
        let syncSubId = try? keychain.string(forKey: PushKeychainKey.jmapSyncSubscriptionId)

        var health = PushHealthStatus(
            state: .unregistered,
            apnsEnvironment: apnsEnvironment,
            hasDeviceToken: !(storedToken?.isEmpty ?? true),
            channelId: channelId,
            deviceId: deviceId,
            alertSubscriptionId: alertSubId,
            syncSubscriptionId: syncSubId,
            lastCheckedAt: now
        )

        guard let workerBaseURL,
              Self.isAllowedWorkerURL(workerBaseURL),
              let channelId,
              Self.isValidWorkerIdentifier(channelId)
        else {
            return health
        }

        // Query JMAP subscription expiry if client is available.
        if let jmapClient,
           let alertSubId, !alertSubId.isEmpty,
           let syncSubId, !syncSubId.isEmpty
        {
            if let subResp = try? await jmapClient.getPushSubscriptions(ids: [alertSubId, syncSubId]) {
                let byId = Dictionary(subResp.list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                health.alertExpiresAt = byId[alertSubId]?.expires
                health.syncExpiresAt = byId[syncSubId]?.expires
                if byId[alertSubId] == nil { health.alertSubscriptionId = nil }
                if byId[syncSubId] == nil { health.syncSubscriptionId = nil }
            }
        }

        // Query Worker GET /push/status/:channelId.
        do {
            let statusResp = try await getWorkerStatus(
                workerBaseURL: workerBaseURL,
                channelId: channelId,
                deviceId: deviceId
            )
            if !statusResp.exists {
                health.state = .revoked
                health.lastError = "Push channel was unregistered by APNs or expired."
                return health
            }
            if let envStr = statusResp.apnsEnvironment, let parsedEnv = APNsEnvironment(rawValue: envStr) {
                health.apnsEnvironment = parsedEnv
            }
            health.sentAlertCount = statusResp.sentAlertCount ?? 0
            health.sentSyncCount = statusResp.sentSyncCount ?? 0
            health.lastAlertAt = statusResp.lastAlertAt.map { Date(timeIntervalSince1970: $0 / 1000.0) }
            health.lastSyncAt = statusResp.lastSyncAt.map { Date(timeIntervalSince1970: $0 / 1000.0) }
            health.lastApnsStatus = statusResp.lastApnsStatus
            health.lastApnsReason = statusResp.lastApnsReason
            health.backoffUntil = statusResp.backoffUntil.map { Date(timeIntervalSince1970: $0 / 1000.0) }

            switch statusResp.state {
            case "active":
                if health.alertSubscriptionId == nil || health.syncSubscriptionId == nil {
                    health.state = .degraded
                    health.lastError = "One or more JMAP push subscriptions expired."
                } else if let backoff = health.backoffUntil, backoff > now {
                    health.state = .degraded
                    health.lastError = "APNs rate limit backoff active."
                } else {
                    health.state = .active
                }
            case "pendingVerification":
                health.state = .pendingVerification
            default:
                health.state = .degraded
            }
        } catch PushRegistrationError.workerHTTPFailure(let code, _) where code == 404 || code == 410 {
            health.state = .revoked
            health.lastError = "Push channel no longer exists on Worker."
        } catch {
            health.state = .degraded
            health.lastError = error.localizedDescription
        }

        return health
    }

    // MARK: - Unregister / Cleanup

    /// Tears down JMAP subscriptions and deletes the Worker channel (called on sign-out).
    public func unregister(workerBaseURL: URL?, jmapClient: JMAPClient?) async {
        pendingForceRegistration = nil
        let subIds = [
            try? keychain.string(forKey: PushKeychainKey.jmapAlertSubscriptionId),
            try? keychain.string(forKey: PushKeychainKey.jmapSyncSubscriptionId),
        ].compactMap { $0 }.filter { !$0.isEmpty }

        if let jmapClient, !subIds.isEmpty {
            _ = try? await jmapClient.setPushSubscriptions(destroy: subIds)
        }
        if let workerBaseURL,
           Self.isAllowedWorkerURL(workerBaseURL),
           let channelId = try? keychain.string(forKey: PushKeychainKey.workerChannelId),
           Self.isValidWorkerIdentifier(channelId)
        {
            try? await deleteWorkerChannel(workerBaseURL: workerBaseURL, channelId: channelId)
        }

        for key in [
            PushKeychainKey.workerChannelId,
            PushKeychainKey.workerAlertURL,
            PushKeychainKey.workerSyncURL,
            PushKeychainKey.jmapAlertSubscriptionId,
            PushKeychainKey.jmapSyncSubscriptionId,
            PushKeychainKey.lastRegisteredApnsToken,
            PushKeychainKey.workerFastmailCredentialsHash,
        ] {
            try? keychain.delete(forKey: key)
        }
    }

    // MARK: - Worker HTTP Primitives

    private func executeWithAuthRetry<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch PushRegistrationError.workerHTTPFailure(let code, let message)
            where code == 401 || code == 403
        {
            let shouldRetry = await authProvider.handleAuthFailure(statusCode: code, message: message)
            guard shouldRetry else {
                throw PushRegistrationError.workerHTTPFailure(statusCode: code, message: message)
            }
            return try await operation()
        }
    }

    private func postWorkerRegister(
        workerBaseURL: URL,
        preferredDeviceId: String,
        deviceTokenHex: String,
        apnsEnvironment: APNsEnvironment,
        fastmail: WorkerFastmailCredentials?
    ) async throws -> WorkerRegisterResponse {
        try await postForDevice(
            path: "/push/register",
            workerBaseURL: workerBaseURL,
            preferredDeviceId: preferredDeviceId
        ) { deviceId in
            WorkerRegisterRequest(
                deviceId: deviceId,
                deviceToken: deviceTokenHex,
                apnsEnvironment: apnsEnvironment,
                channelType: "dual",
                fastmail: fastmail
            )
        }
    }

    /// POSTs an authenticated request whose body names this device.
    private func postForDevice<Body: Encodable, Response: Decodable>(
        path: String,
        workerBaseURL: URL,
        preferredDeviceId: String,
        body: (String) -> Body
    ) async throws -> Response {
        try await executeWithAuthRetry {
            let url = Self.endpointURL(base: workerBaseURL, path: path)

            // Note: In App Attest mode, authProvider may supply the server-bound attested deviceId.
            // We compute auth headers against the exact JSON bytes we transmit.
            let initialBody = try encoder.encode(body(preferredDeviceId))
            var auth = try await authProvider.authHeaders(
                for: "POST",
                pathAndQuery: path,
                rawBody: initialBody,
                workerBaseURL: workerBaseURL,
                urlSession: urlSession
            )

            var bodyToSend = initialBody
            if let attestedDeviceId = auth.attestedDeviceId, attestedDeviceId != preferredDeviceId {
                // Re-encode with the server-assigned attested deviceId and re-sign assertion for exact body hash.
                bodyToSend = try encoder.encode(body(attestedDeviceId))
                auth = try await authProvider.authHeaders(
                    for: "POST",
                    pathAndQuery: path,
                    rawBody: bodyToSend,
                    workerBaseURL: workerBaseURL,
                    urlSession: urlSession
                )
            }

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in auth.headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
            request.httpBody = bodyToSend

            let (data, response) = try await urlSession.data(for: request)
            try Self.validateHTTP(response: response, data: data)
            return try decoder.decode(Response.self, from: data)
        }
    }

    private func pollAndDecryptVerifications(
        workerBaseURL: URL,
        channelId: String,
        deviceId: String,
        expectedSubscriptionIds: Set<String>,
        keyPair: RFC8291KeyPair
    ) async throws -> [String: String] {
        guard Self.isValidWorkerIdentifier(channelId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("channelId")
        }
        guard Self.isValidWorkerIdentifier(deviceId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("deviceId")
        }

        var resolvedCodes: [String: String] = [:]
        let path = "/push/verification/\(channelId)"
        let url = Self.endpointURL(base: workerBaseURL, path: path)

        for attempt in 0..<configuration.verificationPollMaxAttempts {
            try Task.checkCancellation()

            let pollResp: WorkerVerificationPollResponse = try await executeWithAuthRetry {
                let auth = try await authProvider.authHeaders(
                    for: "GET",
                    pathAndQuery: path,
                    rawBody: nil,
                    workerBaseURL: workerBaseURL,
                    urlSession: urlSession
                )

                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
                for (header, value) in auth.headers {
                    request.setValue(value, forHTTPHeaderField: header)
                }

                let (data, response) = try await urlSession.data(for: request)
                try Self.validateHTTP(response: response, data: data)
                return try decoder.decode(WorkerVerificationPollResponse.self, from: data)
            }

            var candidates = pollResp.verifications
            if let alert = pollResp.alert { candidates.append(alert) }
            if let sync = pollResp.sync { candidates.append(sync) }

            for item in candidates {
                // Skip undecryptable stale/forged buffered candidates instead of aborting registration.
                guard let decrypted = try? RFC8291Crypto.decrypt(
                    encodedPayload: item.ciphertextBase64,
                    keyPair: keyPair
                ) else {
                    continue
                }

                guard let verification = try? decoder.decode(JMAPPushVerificationPayload.self, from: decrypted),
                      verification.type == "PushVerification",
                      expectedSubscriptionIds.contains(verification.pushSubscriptionId),
                      resolvedCodes[verification.pushSubscriptionId] == nil,
                      !verification.verificationCode.isEmpty
                else {
                    continue
                }
                resolvedCodes[verification.pushSubscriptionId] = verification.verificationCode
            }

            if resolvedCodes.count == expectedSubscriptionIds.count {
                return resolvedCodes
            }

            if attempt + 1 < configuration.verificationPollMaxAttempts {
                try await Task.sleep(for: configuration.verificationPollInterval)
            }
        }

        throw PushRegistrationError.verificationTimeout
    }

    private func postWorkerActivate(
        workerBaseURL: URL,
        channelId: String,
        deviceId: String
    ) async throws -> WorkerActivateResponse {
        guard Self.isValidWorkerIdentifier(channelId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("channelId")
        }
        guard Self.isValidWorkerIdentifier(deviceId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("deviceId")
        }

        return try await executeWithAuthRetry {
            let path = "/push/activate"
            let url = Self.endpointURL(base: workerBaseURL, path: path)
            let body = try encoder.encode(WorkerActivateRequest(channelId: channelId, deviceId: deviceId))
            let auth = try await authProvider.authHeaders(
                for: "POST",
                pathAndQuery: path,
                rawBody: body,
                workerBaseURL: workerBaseURL,
                urlSession: urlSession
            )

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in auth.headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
            request.httpBody = body

            let (data, response) = try await urlSession.data(for: request)
            try Self.validateHTTP(response: response, data: data)
            return try decoder.decode(WorkerActivateResponse.self, from: data)
        }
    }

    private func getWorkerStatus(
        workerBaseURL: URL,
        channelId: String,
        deviceId: String?
    ) async throws -> WorkerChannelStatusResponse {
        guard Self.isValidWorkerIdentifier(channelId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("channelId")
        }
        if let deviceId, !deviceId.isEmpty, !Self.isValidWorkerIdentifier(deviceId) {
            throw PushRegistrationError.invalidWorkerIdentifier("deviceId")
        }

        return try await executeWithAuthRetry {
            let path = "/push/status/\(channelId)"
            let url = Self.endpointURL(base: workerBaseURL, path: path)
            let auth = try await authProvider.authHeaders(
                for: "GET",
                pathAndQuery: path,
                rawBody: nil,
                workerBaseURL: workerBaseURL,
                urlSession: urlSession
            )

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            if let deviceId, !deviceId.isEmpty {
                request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
            }
            for (header, value) in auth.headers {
                request.setValue(value, forHTTPHeaderField: header)
            }

            let (data, response) = try await urlSession.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                return WorkerChannelStatusResponse(
                    exists: false,
                    channelId: channelId,
                    state: nil,
                    channelType: nil,
                    apnsEnvironment: nil,
                    createdAt: nil,
                    activatedAt: nil,
                    sentAlertCount: nil,
                    sentSyncCount: nil,
                    lastAlertAt: nil,
                    lastSyncAt: nil,
                    pendingSyncCount: nil,
                    bufferedVerificationCount: nil,
                    lastApnsStatus: nil,
                    lastApnsReason: nil,
                    backoffUntil: nil
                )
            }
            try Self.validateHTTP(response: response, data: data)
            return try decoder.decode(WorkerChannelStatusResponse.self, from: data)
        }
    }

    private func deleteWorkerChannel(workerBaseURL: URL, channelId: String) async throws {
        guard Self.isValidWorkerIdentifier(channelId) else {
            throw PushRegistrationError.invalidWorkerIdentifier("channelId")
        }

        try await executeWithAuthRetry {
            let path = "/push/channel/\(channelId)"
            let url = Self.endpointURL(base: workerBaseURL, path: path)
            let auth = try await authProvider.authHeaders(
                for: "DELETE",
                pathAndQuery: path,
                rawBody: nil,
                workerBaseURL: workerBaseURL,
                urlSession: urlSession
            )

            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            for (header, value) in auth.headers {
                request.setValue(value, forHTTPHeaderField: header)
            }

            let (data, response) = try await urlSession.data(for: request)
            try Self.validateHTTP(response: response, data: data)
        }
    }

    private static func endpointURL(base: URL, path: String) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        let existingPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = existingPath.isEmpty ? cleanPath : "/\(existingPath)\(cleanPath)"
        return components.url ?? base.appendingPathComponent(cleanPath)
    }

    private static func validateHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw PushRegistrationError.workerHTTPFailure(statusCode: -1, message: "Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let bodyMessage: String
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? String
            {
                bodyMessage = err
            } else {
                bodyMessage = String(data: data, encoding: .utf8) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            }
            throw PushRegistrationError.workerHTTPFailure(statusCode: http.statusCode, message: bodyMessage)
        }
    }

    /// Validates Worker `channelId` / `deviceId` strictly against `^[A-Za-z0-9_-]{1,128}$`
    /// to prevent path traversal (`../`) or URL manipulation before interpolation or persistence.
    public static func isValidWorkerIdentifier(_ value: String) -> Bool {
        let count = value.unicodeScalars.count
        guard count >= 1 && count <= 128 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z") ||
            (scalar >= "a" && scalar <= "z") ||
            (scalar >= "0" && scalar <= "9") ||
            scalar == "_" ||
            scalar == "-"
        }
    }

    private static func isAllowedWorkerURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty
        else {
            return false
        }
        if scheme == "https" {
            return true
        }
        #if DEBUG
        if scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return true
        }
        #endif
        return false
    }

    private static func isValidHexDeviceToken(_ token: String) -> Bool {
        guard token.count >= 64 && token.count <= 256 && token.count.isMultiple(of: 2) else {
            return false
        }
        return token.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") ||
            (scalar >= "a" && scalar <= "f") ||
            (scalar >= "A" && scalar <= "F")
        }
    }
}
