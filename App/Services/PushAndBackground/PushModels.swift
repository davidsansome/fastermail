import Foundation
import Storage

/// APNs push delivery environment detected at runtime from entitlements/provisioning profile.
public enum APNsEnvironment: String, Codable, Hashable, Sendable {
    case sandbox
    case production

    /// Detects the active APNs environment (`sandbox` vs `production`) at runtime by inspecting
    /// the app's embedded provisioning profile (`aps-environment`), falling back safely on Simulator
    /// or App Store builds where `embedded.mobileprovision` is stripped.
    public static func detectCurrent(bundle: Bundle = .main) -> APNsEnvironment {
        #if targetEnvironment(simulator)
        return .sandbox
        #else
        if let profileURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: profileURL),
           let parsed = parse(fromProvisioningProfileData: data)
        {
            return parsed
        }
        #if DEBUG
        return .sandbox
        #else
        return .production
        #endif
        #endif
    }

    /// Parses `aps-environment` (`development` -> `.sandbox`, `production` -> `.production`)
    /// from an embedded CMS-wrapped `.mobileprovision` plist payload.
    public static func parse(fromProvisioningProfileData data: Data) -> APNsEnvironment? {
        guard let raw = String(data: data, encoding: .isoLatin1),
              let startRange = raw.range(of: "<?xml"),
              let endRange = raw.range(of: "</plist>", range: startRange.lowerBound..<raw.endIndex)
        else {
            return nil
        }
        let xmlSubstring = raw[startRange.lowerBound..<endRange.upperBound]
        guard let plistData = xmlSubstring.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let apsEnv = entitlements["aps-environment"] as? String
        else {
            return nil
        }

        switch apsEnv.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "development", "sandbox":
            return .sandbox
        case "production":
            return .production
        default:
            return nil
        }
    }
}

/// Lifecycle state of the Push Worker + JMAP PushSubscription pipeline.
public enum PushRegistrationState: String, Codable, Hashable, Sendable {
    case unregistered
    case registering
    case pendingVerification
    case active
    case degraded
    case revoked
    case failed
}

/// Live push notification health snapshot exposed to Settings and diagnostics UI.
public struct PushHealthStatus: Codable, Equatable, Sendable {
    public var state: PushRegistrationState
    public var apnsEnvironment: APNsEnvironment
    public var hasDeviceToken: Bool
    public var channelId: String?
    public var deviceId: String?
    public var alertSubscriptionId: String?
    public var syncSubscriptionId: String?
    public var alertExpiresAt: Date?
    public var syncExpiresAt: Date?
    public var sentAlertCount: Int
    public var sentSyncCount: Int
    public var lastAlertAt: Date?
    public var lastSyncAt: Date?
    public var lastApnsStatus: Int?
    public var lastApnsReason: String?
    public var backoffUntil: Date?
    public var lastCheckedAt: Date?
    public var lastError: String?

    public init(
        state: PushRegistrationState = .unregistered,
        apnsEnvironment: APNsEnvironment = .detectCurrent(),
        hasDeviceToken: Bool = false,
        channelId: String? = nil,
        deviceId: String? = nil,
        alertSubscriptionId: String? = nil,
        syncSubscriptionId: String? = nil,
        alertExpiresAt: Date? = nil,
        syncExpiresAt: Date? = nil,
        sentAlertCount: Int = 0,
        sentSyncCount: Int = 0,
        lastAlertAt: Date? = nil,
        lastSyncAt: Date? = nil,
        lastApnsStatus: Int? = nil,
        lastApnsReason: String? = nil,
        backoffUntil: Date? = nil,
        lastCheckedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.state = state
        self.apnsEnvironment = apnsEnvironment
        self.hasDeviceToken = hasDeviceToken
        self.channelId = channelId
        self.deviceId = deviceId
        self.alertSubscriptionId = alertSubscriptionId
        self.syncSubscriptionId = syncSubscriptionId
        self.alertExpiresAt = alertExpiresAt
        self.syncExpiresAt = syncExpiresAt
        self.sentAlertCount = sentAlertCount
        self.sentSyncCount = sentSyncCount
        self.lastAlertAt = lastAlertAt
        self.lastSyncAt = lastSyncAt
        self.lastApnsStatus = lastApnsStatus
        self.lastApnsReason = lastApnsReason
        self.backoffUntil = backoffUntil
        self.lastCheckedAt = lastCheckedAt
        self.lastError = lastError
    }

    public var isHealthy: Bool {
        guard state == .active, lastError == nil else { return false }
        if let backoffUntil, backoffUntil > Date() {
            return false
        }
        return true
    }

    /// Short state name for Settings; `problemDetail` carries the explanation.
    public var statusLabel: String {
        switch state {
        case .degraded:
            return "Problem Detected"
        case .failed:
            return "Registration Failed"
        default:
            return summaryText
        }
    }

    /// The registration error, or the reason Apple gave for rejecting the last delivery.
    public var problemDetail: String? {
        if let lastError, !lastError.isEmpty {
            return lastError
        }
        if let lastApnsStatus, lastApnsStatus != 200 {
            return "Apple rejected the last push (HTTP \(lastApnsStatus)\(lastApnsReason.map { ": \($0)" } ?? ""))."
        }
        return nil
    }

    public var summaryText: String {
        switch state {
        case .unregistered:
            return hasDeviceToken ? "Not Registered" : "Waiting for APNs Token"
        case .registering:
            return "Registering..."
        case .pendingVerification:
            return "Verifying Push Channel..."
        case .active:
            if let backoffUntil, backoffUntil > Date() {
                return "APNs Backoff Active"
            }
            return "Active (\(apnsEnvironment.rawValue.capitalized))"
        case .degraded:
            return lastError ?? "Degraded"
        case .revoked:
            return "Channel Revoked"
        case .failed:
            return lastError ?? "Registration Failed"
        }
    }
}

// MARK: - Cloudflare Worker Wire DTOs (matching cloud/fastermail-worker/src/index.ts & types.ts)

/// Fastmail access handed to the Worker so it can check whether new mail is in the Inbox.
public struct WorkerFastmailCredentials: Codable, Equatable, Sendable {
    public let accountId: String
    public let token: String
}

/// The image proxy key with the deviceId the Worker derived it from. Kept as one Keychain item, as
/// either is useless with another's half.
public struct WorkerProxyKey: Equatable, Sendable {
    public let deviceId: String
    public let deviceKey: String

    public init(deviceId: String, deviceKey: String) {
        self.deviceId = deviceId
        self.deviceKey = deviceKey
    }

    /// The stored pair, or `nil` if there is none that is whole.
    public static func load(from keychain: any KeychainStoring) -> WorkerProxyKey? {
        if let stored = try? keychain.string(forKey: PushKeychainKey.workerProxyKey) {
            let parts = stored.split(separator: "\n").map(String.init)
            return parts.count == 2 ? WorkerProxyKey(deviceId: parts[0], deviceKey: parts[1]) : nil
        }
        // Builds before this item kept the key alone, issued for the id in `workerDeviceId`.
        guard let deviceKey = try? keychain.string(forKey: PushKeychainKey.workerDeviceKey), !deviceKey.isEmpty,
              let deviceId = try? keychain.string(forKey: PushKeychainKey.workerDeviceId), !deviceId.isEmpty
        else {
            return nil
        }
        let pair = WorkerProxyKey(deviceId: deviceId, deviceKey: deviceKey)
        try? pair.store(in: keychain)
        return pair
    }

    public func store(in keychain: any KeychainStoring) throws {
        try keychain.setString("\(deviceId)\n\(deviceKey)", forKey: PushKeychainKey.workerProxyKey)
    }
}

/// `POST /push/proxy-key` body.
public struct WorkerProxyKeyRequest: Codable, Equatable, Sendable {
    public let deviceId: String
}

public struct WorkerProxyKeyResponse: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceKey: String
}

public struct WorkerRegisterRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceToken: String
    public let apnsEnvironment: String
    public let channelType: String
    public let fastmail: WorkerFastmailCredentials?

    public init(
        deviceId: String,
        deviceToken: String,
        apnsEnvironment: APNsEnvironment,
        channelType: String = "dual",
        fastmail: WorkerFastmailCredentials? = nil
    ) {
        self.deviceId = deviceId
        self.deviceToken = deviceToken
        self.apnsEnvironment = apnsEnvironment.rawValue
        self.channelType = channelType
        self.fastmail = fastmail
    }
}

public struct WorkerRegisterResponse: Codable, Equatable, Sendable {
    public let channelId: String
    public let deviceId: String
    public let deviceKey: String
    public let state: String
    public let channelType: String
    public let apnsEnvironment: String
    public let alertUrl: String?
    public let syncUrl: String?
}

public struct WorkerBufferedVerification: Codable, Equatable, Sendable {
    public let kind: String
    public let ciphertextBase64: String
    public let contentEncoding: String?
    public let encryption: String?
    public let cryptoKey: String?
    public let contentType: String?
    public let receivedAt: Double
}

public struct WorkerVerificationPollResponse: Codable, Equatable, Sendable {
    public let channelId: String
    public let state: String
    public let verifications: [WorkerBufferedVerification]
    public let alert: WorkerBufferedVerification?
    public let sync: WorkerBufferedVerification?
}

public struct WorkerActivateRequest: Codable, Equatable, Sendable {
    public let channelId: String
    public let deviceId: String

    public init(channelId: String, deviceId: String) {
        self.channelId = channelId
        self.deviceId = deviceId
    }
}

public struct WorkerActivateResponse: Codable, Equatable, Sendable {
    public let channelId: String
    public let state: String
    public let activatedAt: Double?
}

public struct WorkerChannelStatusResponse: Codable, Equatable, Sendable {
    public let exists: Bool
    public let channelId: String
    public let state: String?
    public let channelType: String?
    public let apnsEnvironment: String?
    public let createdAt: Double?
    public let activatedAt: Double?
    public let sentAlertCount: Int?
    public let sentSyncCount: Int?
    public let lastAlertAt: Double?
    public let lastSyncAt: Double?
    public let pendingSyncCount: Int?
    public let bufferedVerificationCount: Int?
    public let lastApnsStatus: Int?
    public let lastApnsReason: String?
    public let backoffUntil: Double?
}

public struct WorkerAttestChallengeRequest: Codable, Equatable, Sendable {
    public let keyId: String
}

public struct WorkerAttestChallengeResponse: Codable, Equatable, Sendable {
    public let challenge: String
    public let expiresAt: Double
}

public struct WorkerAttestVerifyRequest: Codable, Equatable, Sendable {
    public let keyId: String
    public let challenge: String
    public let attestationObject: String
}

public struct WorkerAttestVerifyResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let keyId: String
    public let deviceId: String
    public let environment: String?
}

// MARK: - JMAP Push Payloads (RFC 8620 §7.1 & §7.2.2)

public struct JMAPPushVerificationPayload: Codable, Equatable, Sendable {
    public let type: String
    public let pushSubscriptionId: String
    public let verificationCode: String

    enum CodingKeys: String, CodingKey {
        case type = "@type"
        case pushSubscriptionId
        case verificationCode
    }
}

public struct JMAPPushStateChangePayload: Codable, Equatable, Sendable {
    public let type: String
    public let changed: [String: [String: String]]

    enum CodingKeys: String, CodingKey {
        case type = "@type"
        case changed
    }
}
