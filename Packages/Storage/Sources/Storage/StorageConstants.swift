import Foundation
@_exported import GRDB

/// Shared identifiers and well-known constants for Fastermail's storage layer.
public enum StorageConstants: Sendable {
    public static let bundleIdentifier = "com.davidsansome.fastermail"
    public static let appGroupIdentifier = "group.com.davidsansome.fastermail"
    public static let databaseFileName = "fastermail.sqlite"
    public static let dbDidChangeNotificationName = "com.davidsansome.fastermail.dbDidChange"

    /// Default byte limit for the attachment disk cache (500 MB).
    public static let defaultAttachmentCacheMaxBytes: Int64 = 500 * 1024 * 1024

    /// Built-in virtual mailbox IDs used in `thread_mailbox_summaries`.
    public enum SmartView: Sendable {
        public static let unread = "smart:unread"
        public static let pinned = "smart:pinned"
        public static let attachments = "smart:attachments"

        public static let all: [String] = [unread, pinned, attachments]
    }

    /// Standard JMAP mailbox roles (RFC 8621).
    public enum MailboxRole: Sendable {
        public static let inbox = "inbox"
        public static let archive = "archive"
        public static let trash = "trash"
        public static let junk = "junk"
        public static let drafts = "drafts"
        public static let sent = "sent"
        public static let scheduled = "scheduled"
    }
}
