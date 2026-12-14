import Foundation

/// Structured errors thrown by Fastermail's local storage layer.
public enum StorageError: Error, Equatable, Sendable, LocalizedError {
    /// The App Group container URL could not be resolved by FileManager.
    case appGroupContainerUnavailable(String)

    /// The on-disk SQLite `PRAGMA user_version` does not match the version expected
    /// by this process (for example, an extension opening a database before the main
    /// app has run migrations, or after the main app upgraded the schema).
    case schemaVersionMismatch(expected: Int, found: Int)

    /// An attachment blob identifier failed validation (empty or contains path traversal).
    case invalidAttachmentBlobID(String)

    /// A single attachment exceeds the configured cache capacity.
    case attachmentTooLarge(size: Int64, maxBytes: Int64)

    /// An underlying Security.framework Keychain error.
    case keychainError(status: Int32)

    /// A record failed semantic validation prior to persistence.
    case invalidRecord(String)

    /// The extension database was marked terminally expired (e.g. `serviceExtensionTimeWillExpire`)
    /// and refuses further access so WAL/SHM locks can never be reopened.
    case databaseTerminallyExpired

    public var errorDescription: String? {
        switch self {
        case .appGroupContainerUnavailable(let groupID):
            return "App Group container unavailable for identifier '\(groupID)'."
        case .schemaVersionMismatch(let expected, let found):
            return "SQLite schema version mismatch: expected user_version \(expected), found \(found)."
        case .invalidAttachmentBlobID(let blobID):
            return "Invalid attachment blob identifier '\(blobID)'."
        case .attachmentTooLarge(let size, let maxBytes):
            return "Attachment size (\(size) bytes) exceeds cache cap (\(maxBytes) bytes)."
        case .keychainError(let status):
            return "Keychain operation failed with OSStatus \(status)."
        case .invalidRecord(let reason):
            return "Invalid storage record: \(reason)."
        case .databaseTerminallyExpired:
            return "Extension database has terminally expired and cannot be reopened."
        }
    }
}
