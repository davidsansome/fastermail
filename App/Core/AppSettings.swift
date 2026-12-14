import Foundation
import Observation
import Storage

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
        public static let leadingSwipeAction = "settings.leadingSwipeAction"
        public static let trailingSwipeAction = "settings.trailingSwipeAction"
        public static let trailingSecondarySwipeAction = "settings.trailingSecondarySwipeAction"
        public static let undoSendDelaySeconds = "settings.undoSendDelaySeconds"
        public static let trackerBlockingEnabled = "settings.trackerBlockingEnabled"
        public static let imageProxyEnabled = "settings.imageProxyEnabled"
        public static let loadRemoteImagesAutomatically = "settings.loadRemoteImagesAutomatically"
        public static let attachmentCacheLimitMB = "settings.attachmentCacheLimitMB"
        public static let workerBaseURL = "settings.workerBaseURL"
        public static let deviceProxyKey = "settings.deviceProxyKey"
        public static let notificationsEnabled = "settings.notificationsEnabled"
        public static let confirmBeforeDelete = "settings.confirmBeforeDelete"
        public static let preferPlainTextCompose = "settings.preferPlainTextCompose"
    }

    public static let undoSendDelayRange: ClosedRange<Int> = 5...20
    public static let attachmentCacheLimitRangeMB: ClosedRange<Int> = 50...5000
    public static let defaultUndoSendDelaySeconds = 10
    public static let defaultAttachmentCacheLimitMB = 500

    private let defaults: UserDefaults

    public var mailboxMode: MailboxMode {
        didSet { defaults.set(mailboxMode.rawValue, forKey: Keys.mailboxMode) }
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

    public var deviceProxyKey: String {
        didSet { defaults.set(deviceProxyKey, forKey: Keys.deviceProxyKey) }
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

    public init(defaults: UserDefaults? = nil) {
        let resolvedDefaults = defaults
            ?? UserDefaults(suiteName: StorageConstants.appGroupIdentifier)
            ?? .standard
        self.defaults = resolvedDefaults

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

        self.workerBaseURLString = resolvedDefaults.string(forKey: Keys.workerBaseURL) ?? ""
        self.deviceProxyKey = resolvedDefaults.string(forKey: Keys.deviceProxyKey) ?? ""
        self.notificationsEnabled = resolvedDefaults.object(forKey: Keys.notificationsEnabled) as? Bool ?? true
        self.confirmBeforeDelete = resolvedDefaults.object(forKey: Keys.confirmBeforeDelete) as? Bool ?? false
        self.preferPlainTextCompose = resolvedDefaults.object(forKey: Keys.preferPlainTextCompose) as? Bool ?? false
    }

    public var attachmentCacheLimitBytes: Int64 {
        Int64(attachmentCacheLimitMB) * 1024 * 1024
    }

    public var workerBaseURL: URL? {
        let trimmed = workerBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    public func resetToDefaults() {
        mailboxMode = .labels
        leadingSwipeAction = .toggleRead
        trailingSwipeAction = .archive
        trailingSecondarySwipeAction = .delete
        undoSendDelaySeconds = Self.defaultUndoSendDelaySeconds
        trackerBlockingEnabled = true
        imageProxyEnabled = true
        loadRemoteImagesAutomatically = true
        attachmentCacheLimitMB = Self.defaultAttachmentCacheLimitMB
        workerBaseURLString = ""
        deviceProxyKey = ""
        notificationsEnabled = true
        confirmBeforeDelete = false
        preferPlainTextCompose = false
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
