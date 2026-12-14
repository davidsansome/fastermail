import Foundation
import MIMEParser
import Observation
import Storage
import SwiftUI

/// Built-in smart views backed by `thread_mailbox_summaries` virtual mailbox IDs.
public enum SmartView: String, CaseIterable, Identifiable, Hashable, Sendable {
    case unread
    case pinned
    case attachments

    public var id: String { rawValue }

    public var mailboxId: String {
        switch self {
        case .unread: StorageConstants.SmartView.unread
        case .pinned: StorageConstants.SmartView.pinned
        case .attachments: StorageConstants.SmartView.attachments
        }
    }

    public var title: String {
        switch self {
        case .unread: "Unread"
        case .pinned: "Pinned"
        case .attachments: "Attachments"
        }
    }

    public var systemImage: String {
        switch self {
        case .unread: "envelope.badge"
        case .pinned: "pin"
        case .attachments: "paperclip"
        }
    }
}

/// Primary sidebar destination selected in the 3-column navigation shell.
public enum SidebarDestination: Hashable, Sendable {
    case mailbox(id: String)
    case smartView(SmartView)
    case savedSearch(id: String)
    case scheduled

    public var displayFallbackTitle: String {
        switch self {
        case .mailbox: "Mailbox"
        case .smartView(let smart): smart.title
        case .savedSearch: "Saved Search"
        case .scheduled: "Scheduled"
        }
    }
}

/// Reason a compose sheet was opened.
public enum ComposeMode: Hashable, Sendable {
    case new
    case reply(emailId: String)
    case replyAll(emailId: String)
    case forward(emailId: String)
    case editDraft(localDraftId: String?, serverEmailId: String?)
    case mailto
}

/// Payload passed into `ComposeSheetView`.
public struct ComposeContext: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let mode: ComposeMode
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var body: String
    public var threadId: String?
    public var inReplyToEmailId: String?

    public init(
        id: UUID = UUID(),
        mode: ComposeMode = .new,
        to: [String] = [],
        cc: [String] = [],
        bcc: [String] = [],
        subject: String = "",
        body: String = "",
        threadId: String? = nil,
        inReplyToEmailId: String? = nil
    ) {
        self.id = id
        self.mode = mode
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.threadId = threadId
        self.inReplyToEmailId = inReplyToEmailId
    }

    public static func new() -> ComposeContext {
        ComposeContext(mode: .new)
    }

    public static func reply(emailId: String, threadId: String? = nil) -> ComposeContext {
        ComposeContext(mode: .reply(emailId: emailId), threadId: threadId, inReplyToEmailId: emailId)
    }

    public static func replyAll(emailId: String, threadId: String? = nil) -> ComposeContext {
        ComposeContext(mode: .replyAll(emailId: emailId), threadId: threadId, inReplyToEmailId: emailId)
    }

    public static func forward(emailId: String, threadId: String? = nil) -> ComposeContext {
        ComposeContext(mode: .forward(emailId: emailId), threadId: threadId, inReplyToEmailId: emailId)
    }

    public static func editDraft(
        localDraftId: String? = nil,
        serverEmailId: String? = nil,
        threadId: String? = nil
    ) -> ComposeContext {
        ComposeContext(
            mode: .editDraft(localDraftId: localDraftId, serverEmailId: serverEmailId),
            threadId: threadId
        )
    }

    public static func mailto(
        to: [String],
        cc: [String] = [],
        bcc: [String] = [],
        subject: String = "",
        body: String = ""
    ) -> ComposeContext {
        ComposeContext(
            mode: .mailto,
            to: to,
            cc: cc,
            bcc: bcc,
            subject: subject,
            body: body
        )
    }
}

/// Presentation model for `AttachmentViewerSheet` (QuickLook, PDF, images, or nested `.eml`).
public struct AttachmentPresentation: Identifiable, Sendable {
    public let id: UUID
    public let blobId: String
    public let filename: String
    public let mimeType: String
    public let size: Int64
    public let localURL: URL?
    public let parsedEmail: ParsedEmail?

    public init(
        id: UUID = UUID(),
        blobId: String,
        filename: String,
        mimeType: String,
        size: Int64,
        localURL: URL? = nil,
        parsedEmail: ParsedEmail? = nil
    ) {
        self.id = id
        self.blobId = blobId
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.localURL = localURL
        self.parsedEmail = parsedEmail
    }

    public var isEmbeddedEmail: Bool {
        parsedEmail != nil
            || mimeType.lowercased() == "message/rfc822"
            || filename.lowercased().hasSuffix(".eml")
    }
}

/// Global floating toast state rendered via `UndoToastView` across the entire app shell.
public struct UndoBannerState: Identifiable, Sendable {
    public let id: UUID
    public let message: String
    public let systemImage: String?
    public let undoTitle: String
    public let duration: TimeInterval
    public let onUndo: (@MainActor @Sendable () -> Void)?

    public init(
        id: UUID = UUID(),
        message: String,
        systemImage: String? = nil,
        undoTitle: String = "Undo",
        duration: TimeInterval = 5.0,
        onUndo: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.message = message
        self.systemImage = systemImage
        self.undoTitle = undoTitle
        self.duration = max(duration, 0.5)
        self.onUndo = onUndo
    }
}

/// Shared navigation, sheet presentation, deep-link, and global toast state.
@Observable
@MainActor
public final class AppRouter {
    public var selectedDestination: SidebarDestination?
    public var selectedThreadID: String?
    public var columnVisibility: NavigationSplitViewVisibility = .all

    public var composeContext: ComposeContext?
    public var presentedAttachment: AttachmentPresentation?
    public var isSearchPresented: Bool = false
    public var isSettingsPresented: Bool = false
    public var activeUndoBanner: UndoBannerState?

    public init(selectedDestination: SidebarDestination? = nil) {
        self.selectedDestination = selectedDestination
    }

    public func presentCompose(_ context: ComposeContext) {
        composeContext = context
    }

    public func presentAttachment(_ attachment: AttachmentPresentation) {
        presentedAttachment = attachment
    }

    public func showUndoBanner(
        message: String,
        systemImage: String? = nil,
        undoTitle: String = "Undo",
        duration: TimeInterval = 5.0,
        onUndo: (@MainActor @Sendable () -> Void)? = nil
    ) {
        activeUndoBanner = UndoBannerState(
            message: message,
            systemImage: systemImage,
            undoTitle: undoTitle,
            duration: duration,
            onUndo: onUndo
        )
    }

    public func dismissUndoBanner() {
        activeUndoBanner = nil
    }

    /// Parses incoming `mailto:` URLs (RFC 6068) into `composeContext`.
    /// Supports comma-separated recipients in both the path and `to` query item, plus `cc`, `bcc`, `subject`, and `body`.
    @discardableResult
    public func handleURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "mailto" else {
            return false
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }

        var toList = Self.splitAddresses(components.path)
        var ccList: [String] = []
        var bccList: [String] = []
        var subject = ""
        var body = ""

        if let queryItems = components.queryItems {
            for item in queryItems {
                guard let value = item.value else { continue }
                switch item.name.lowercased() {
                case "to":
                    toList.append(contentsOf: Self.splitAddresses(value))
                case "cc":
                    ccList.append(contentsOf: Self.splitAddresses(value))
                case "bcc":
                    bccList.append(contentsOf: Self.splitAddresses(value))
                case "subject":
                    subject = value
                case "body":
                    body = value
                default:
                    break
                }
            }
        }

        composeContext = ComposeContext.mailto(
            to: Self.deduplicatePreservingOrder(toList),
            cc: Self.deduplicatePreservingOrder(ccList),
            bcc: Self.deduplicatePreservingOrder(bccList),
            subject: subject,
            body: body
        )
        return true
    }

    private static func splitAddresses(_ raw: String) -> [String] {
        raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func deduplicatePreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            let key = item.lowercased()
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }
}
