import Foundation
import Observation
import Storage
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// User-selectable color scheme preference persisted in shared `UserDefaults`.
public enum AppearanceMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case light
    case dark
    case system

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .system: "System"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .light: .light
        case .dark: .dark
        case .system: nil
        }
    }

    #if canImport(UIKit)
    public var uiUserInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .light: .light
        case .dark: .dark
        case .system: .unspecified
        }
    }
    #endif
}

/// Configurable swipe gestures supported by the thread list.
public enum SwipeAction: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case archive
    case delete
    case toggleRead
    case togglePin
    case move
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .archive: "Archive"
        case .delete: "Delete"
        case .toggleRead: "Mark Read / Unread"
        case .togglePin: "Pin / Unpin"
        case .move: "Move"
        case .none: "None"
        }
    }

    public var systemImage: String {
        switch self {
        case .archive: "archivebox"
        case .delete: "trash"
        case .toggleRead: "envelope.open"
        case .togglePin: "pin"
        case .move: "folder"
        case .none: "minus.circle"
        }
    }
}

/// User preferences persisted in the shared App Group `UserDefaults`.
@Observable
@MainActor
public final class AppSettings {
    public enum Keys {
        public static let mailboxMode = "settings.mailboxMode"
        public static let hasManualMailboxModeOverride = "settings.mailboxMode.manualOverride"
        public static let leadingSwipeAction = "settings.leadingSwipeAction"
        public static let trailingSwipeAction = "settings.trailingSwipeAction"
        public static let trailingSecondarySwipeAction = "settings.trailingSecondarySwipeAction"
        public static let undoSendDelaySeconds = "settings.undoSendDelaySeconds"
        public static let trackerBlockingEnabled = "settings.trackerBlockingEnabled"
        public static let imageProxyEnabled = "settings.imageProxyEnabled"
        public static let proxyKeyRetryAfter = "settings.proxyKeyRetryAfter"
        public static let loadRemoteImagesAutomatically = "settings.loadRemoteImagesAutomatically"
        public static let attachmentCacheLimitMB = "settings.attachmentCacheLimitMB"
        public static let workerBaseURL = "settings.workerBaseURL"
        /// Legacy UserDefaults key purged on init/reset; the HMAC secret lives strictly in Keychain (`PushKeychainKey.workerDeviceKey`).
        public static let deviceProxyKey = "settings.deviceProxyKey"
        public static let notificationsEnabled = "settings.notificationsEnabled"
        public static let confirmBeforeDelete = "settings.confirmBeforeDelete"
        public static let preferPlainTextCompose = "settings.preferPlainTextCompose"
        public static let appearanceMode = "settings.appearanceMode"
    }

    public static let undoSendDelayRange: ClosedRange<Int> = 5...20
    public static let attachmentCacheLimitRangeMB: ClosedRange<Int> = 50...2048
    public static let defaultUndoSendDelaySeconds = 10
    public static let defaultAttachmentCacheLimitMB = 500
    public static let defaultWorkerBaseURLString = "https://fastermail-worker.davidsansome.workers.dev"

    private let defaults: UserDefaults
    private var isApplyingDetectedMailboxMode = false

    public private(set) var hasManualMailboxModeOverride: Bool

    public var mailboxMode: MailboxMode {
        didSet {
            defaults.set(mailboxMode.rawValue, forKey: Keys.mailboxMode)
            if !isApplyingDetectedMailboxMode {
                hasManualMailboxModeOverride = true
                defaults.set(true, forKey: Keys.hasManualMailboxModeOverride)
            }
        }
    }

    public var leadingSwipeAction: SwipeAction {
        didSet { defaults.set(leadingSwipeAction.rawValue, forKey: Keys.leadingSwipeAction) }
    }

    public var trailingSwipeAction: SwipeAction {
        didSet { defaults.set(trailingSwipeAction.rawValue, forKey: Keys.trailingSwipeAction) }
    }

    public var trailingSecondarySwipeAction: SwipeAction {
        didSet { defaults.set(trailingSecondarySwipeAction.rawValue, forKey: Keys.trailingSecondarySwipeAction) }
    }

    public var undoSendDelaySeconds: Int {
        didSet {
            let clamped = Self.clamp(undoSendDelaySeconds, to: Self.undoSendDelayRange)
            if clamped != undoSendDelaySeconds {
                undoSendDelaySeconds = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.undoSendDelaySeconds)
        }
    }

    public var trackerBlockingEnabled: Bool {
        didSet { defaults.set(trackerBlockingEnabled, forKey: Keys.trackerBlockingEnabled) }
    }

    public var imageProxyEnabled: Bool {
        didSet { defaults.set(imageProxyEnabled, forKey: Keys.imageProxyEnabled) }
    }

    public var loadRemoteImagesAutomatically: Bool {
        didSet { defaults.set(loadRemoteImagesAutomatically, forKey: Keys.loadRemoteImagesAutomatically) }
    }

    public var attachmentCacheLimitMB: Int {
        didSet {
            let clamped = Self.clamp(attachmentCacheLimitMB, to: Self.attachmentCacheLimitRangeMB)
            if clamped != attachmentCacheLimitMB {
                attachmentCacheLimitMB = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.attachmentCacheLimitMB)
        }
    }

    public var workerBaseURLString: String {
        didSet { defaults.set(workerBaseURLString, forKey: Keys.workerBaseURL) }
    }

    /// In-memory-only mirror for the Worker-derived image proxy HMAC key (or `#if DEBUG` launch arg).
    /// NEVER persisted to `UserDefaults`; the canonical secret lives in Keychain (`PushKeychainKey.workerDeviceKey`).
    public var deviceProxyKey: String = ""

    /// Set when the Worker can't issue this device a proxy key, so it isn't asked at every launch.
    public var proxyKeyRetryAfter: Date? {
        didSet { defaults.set(proxyKeyRetryAfter, forKey: Keys.proxyKeyRetryAfter) }
    }

    public var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Keys.notificationsEnabled) }
    }

    public var confirmBeforeDelete: Bool {
        didSet { defaults.set(confirmBeforeDelete, forKey: Keys.confirmBeforeDelete) }
    }

    public var preferPlainTextCompose: Bool {
        didSet { defaults.set(preferPlainTextCompose, forKey: Keys.preferPlainTextCompose) }
    }

    public var appearanceMode: AppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: Keys.appearanceMode) }
    }

    public init(defaults: UserDefaults? = nil) {
        let resolvedDefaults = defaults
            ?? UserDefaults(suiteName: StorageConstants.appGroupIdentifier)
            ?? .standard
        self.defaults = resolvedDefaults

        self.hasManualMailboxModeOverride = resolvedDefaults.bool(forKey: Keys.hasManualMailboxModeOverride)
        self.mailboxMode = resolvedDefaults.string(forKey: Keys.mailboxMode)
            .flatMap(MailboxMode.init(rawValue:)) ?? .labels
        self.leadingSwipeAction = resolvedDefaults.string(forKey: Keys.leadingSwipeAction)
            .flatMap(SwipeAction.init(rawValue:)) ?? .toggleRead
        self.trailingSwipeAction = resolvedDefaults.string(forKey: Keys.trailingSwipeAction)
            .flatMap(SwipeAction.init(rawValue:)) ?? .archive
        self.trailingSecondarySwipeAction = resolvedDefaults.string(forKey: Keys.trailingSecondarySwipeAction)
            .flatMap(SwipeAction.init(rawValue:)) ?? .delete

        let storedUndo = resolvedDefaults.object(forKey: Keys.undoSendDelaySeconds) as? Int
            ?? Self.defaultUndoSendDelaySeconds
        self.undoSendDelaySeconds = Self.clamp(storedUndo, to: Self.undoSendDelayRange)

        self.trackerBlockingEnabled = resolvedDefaults.object(forKey: Keys.trackerBlockingEnabled) as? Bool ?? true
        self.imageProxyEnabled = resolvedDefaults.object(forKey: Keys.imageProxyEnabled) as? Bool ?? true
        self.loadRemoteImagesAutomatically = resolvedDefaults.object(forKey: Keys.loadRemoteImagesAutomatically) as? Bool ?? true

        let storedCacheMB = resolvedDefaults.object(forKey: Keys.attachmentCacheLimitMB) as? Int
            ?? Self.defaultAttachmentCacheLimitMB
        self.attachmentCacheLimitMB = Self.clamp(storedCacheMB, to: Self.attachmentCacheLimitRangeMB)

        self.workerBaseURLString = resolvedDefaults.string(forKey: Keys.workerBaseURL) ?? Self.defaultWorkerBaseURLString
        // Purge any legacy plaintext secret from UserDefaults; keep strictly in Keychain.
        resolvedDefaults.removeObject(forKey: Keys.deviceProxyKey)
        self.deviceProxyKey = ""
        self.proxyKeyRetryAfter = resolvedDefaults.object(forKey: Keys.proxyKeyRetryAfter) as? Date
        self.notificationsEnabled = resolvedDefaults.object(forKey: Keys.notificationsEnabled) as? Bool ?? true
        self.confirmBeforeDelete = resolvedDefaults.object(forKey: Keys.confirmBeforeDelete) as? Bool ?? false
        self.preferPlainTextCompose = resolvedDefaults.object(forKey: Keys.preferPlainTextCompose) as? Bool ?? false
        self.appearanceMode = resolvedDefaults.string(forKey: Keys.appearanceMode)
            .flatMap(AppearanceMode.init(rawValue:)) ?? .system
    }

    public var attachmentCacheLimitBytes: Int64 {
        Int64(attachmentCacheLimitMB) * 1024 * 1024
    }

    /// Applies a server-detected `MailboxMode` from JMAP capabilities without overwriting
    /// a user's manual `mailboxMode` override on reconnect.
    public func applyDetectedMailboxMode(_ detected: MailboxMode) {
        guard !hasManualMailboxModeOverride else { return }
        isApplyingDetectedMailboxMode = true
        mailboxMode = detected
        isApplyingDetectedMailboxMode = false
    }

    /// Forgets the mailbox mode, detected from or chosen for the account that signed out.
    public func resetAccountSettings() {
        hasManualMailboxModeOverride = false
        applyDetectedMailboxMode(.labels)
        defaults.removeObject(forKey: Keys.mailboxMode)
        defaults.removeObject(forKey: Keys.hasManualMailboxModeOverride)
    }

    private static let signOutPendingKey = "storage.signOutPending"
    private static let cleanupPendingKey = "storage.accountCleanupPending"

    /// Set from the moment a sign-out removes the credentials until nothing of the account is left.
    public var isSignOutPending: Bool {
        get { defaults.bool(forKey: Self.signOutPendingKey) }
        set { defaults.set(newValue, forKey: Self.signOutPendingKey) }
    }

    /// Set while another account's mail is being removed, until its files are gone too.
    public var isAccountCleanupPending: Bool {
        get { defaults.bool(forKey: Self.cleanupPendingKey) }
        set { defaults.set(newValue, forKey: Self.cleanupPendingKey) }
    }

    public var workerBaseURL: URL? {
        let trimmed = workerBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Reject embedded whitespace or control characters.
        guard !trimmed.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7F
        }) else {
            return nil
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.percentEncodedQuery == nil,
              components.fragment == nil,
              components.percentEncodedFragment == nil
        else {
            return nil
        }

        if scheme == "https" {
            return components.url
        }
        #if DEBUG
        if scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return components.url
        }
        #endif
        return nil
    }

    public func resetToDefaults() {
        isApplyingDetectedMailboxMode = true
        mailboxMode = .labels
        isApplyingDetectedMailboxMode = false
        hasManualMailboxModeOverride = false
        defaults.removeObject(forKey: Keys.hasManualMailboxModeOverride)

        leadingSwipeAction = .toggleRead
        trailingSwipeAction = .archive
        trailingSecondarySwipeAction = .delete
        undoSendDelaySeconds = Self.defaultUndoSendDelaySeconds
        trackerBlockingEnabled = true
        imageProxyEnabled = true
        proxyKeyRetryAfter = nil
        loadRemoteImagesAutomatically = true
        attachmentCacheLimitMB = Self.defaultAttachmentCacheLimitMB
        workerBaseURLString = Self.defaultWorkerBaseURLString
        deviceProxyKey = ""
        defaults.removeObject(forKey: Keys.deviceProxyKey)
        notificationsEnabled = true
        confirmBeforeDelete = false
        preferPlainTextCompose = false
        appearanceMode = .system
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
