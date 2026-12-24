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
    public var selectedThreadID: String? {
        // Reset on every change, so a thread opened from search or a notification never inherits
        // the list's Trash/Spam scope. `openThreadFromList` sets it afterwards.
        didSet {
            threadSourceDestination = nil
            openingHeader = nil
        }
    }
    /// The list the open thread was picked from, or `nil` if it was opened any other way (or from the default Inbox).
    public private(set) var threadSourceDestination: SidebarDestination?
    /// What the list row showed of the thread last picked from it, for its header while it loads.
    private(set) var openingHeader: ThreadOpeningHeader?
    public var columnVisibility: NavigationSplitViewVisibility = .all
    public var isSidebarDrawerOpen: Bool = false

    public var composeContext: ComposeContext?
    /// Queued `mailto:` compose context received while unauthenticated or while another compose sheet is active.
    public var pendingMailtoContext: ComposeContext?
    public var presentedAttachment: AttachmentPresentation?
    public var isSearchPresented: Bool = false
    public var isSettingsPresented: Bool = false
    public var activeUndoBanner: UndoBannerState?
    /// The open conversation while it is being archived: see `archiveOpenThread`.
    @ObservationIgnored var archivingThreadId: String?

    public init(selectedDestination: SidebarDestination? = nil) {
        self.selectedDestination = selectedDestination
    }

    public func openSidebarDrawer() {
        isSidebarDrawerOpen = true
    }

    public func closeSidebarDrawer() {
        isSidebarDrawerOpen = false
    }

    public func toggleSidebarDrawer() {
        isSidebarDrawerOpen.toggle()
    }

    public func selectDestination(_ destination: SidebarDestination?, closeDrawer: Bool = true) {
        let didChange = selectedDestination != destination
        selectedDestination = destination
        if didChange {
            selectedThreadID = nil
        }
        if closeDrawer {
            isSidebarDrawerOpen = false
        }
    }

    func openThreadFromList(_ threadId: String, header: ThreadOpeningHeader? = nil) {
        selectedThreadID = threadId
        openingHeader = header
        threadSourceDestination = selectedDestination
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

    /// Promotes any queued `mailto:` context once the user is authenticated and no compose sheet is active.
    public func promotePendingMailtoIfPossible(isAuthenticated: Bool) {
        guard isAuthenticated, composeContext == nil, let pending = pendingMailtoContext else {
            return
        }
        pendingMailtoContext = nil
        composeContext = pending
    }

    /// Parses incoming `mailto:` URLs (RFC 6068) into `composeContext`.
    /// - Strips CR/LF/NUL and ASCII control characters to prevent header injection.
    /// - Performs quote-aware recipient splitting and validates mailbox syntax.
    /// - Caps recipient counts and field lengths.
    /// - Queues into `pendingMailtoContext` instead of clobbering an active `composeContext`
    ///   or presenting while unauthenticated.
    @discardableResult
    public func handleURL(_ url: URL, isAuthenticated: Bool = true) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "mailto" else {
            return false
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }

        var toList = Self.parseAndValidateAddresses(components.path)
        var ccList: [String] = []
        var bccList: [String] = []
        var subject: String?
        var body: String?

        if let queryItems = components.queryItems {
            for item in queryItems {
                guard let value = item.value else { continue }
                switch item.name.lowercased() {
                case "to":
                    toList.append(contentsOf: Self.parseAndValidateAddresses(value))
                case "cc":
                    ccList.append(contentsOf: Self.parseAndValidateAddresses(value))
                case "bcc":
                    bccList.append(contentsOf: Self.parseAndValidateAddresses(value))
                case "subject":
                    if subject == nil {
                        subject = Self.sanitizeHeaderField(value, maxLength: Self.maxSubjectLength)
                    }
                case "body":
                    if body == nil {
                        body = Self.sanitizeBodyField(value, maxLength: Self.maxBodyLength)
                    }
                default:
                    break
                }
            }
        }

        let parsedContext = ComposeContext.mailto(
            to: Array(Self.deduplicatePreservingOrder(toList).prefix(Self.maxRecipientsPerField)),
            cc: Array(Self.deduplicatePreservingOrder(ccList).prefix(Self.maxRecipientsPerField)),
            bcc: Array(Self.deduplicatePreservingOrder(bccList).prefix(Self.maxRecipientsPerField)),
            subject: subject ?? "",
            body: body ?? ""
        )

        guard isAuthenticated else {
            pendingMailtoContext = parsedContext
            return true
        }

        if composeContext != nil {
            // Never silently clobber an active draft; queue the incoming mailto safely.
            pendingMailtoContext = parsedContext
            showUndoBanner(
                message: "New mailto link queued",
                systemImage: "envelope.badge",
                undoTitle: "Open",
                duration: 6.0,
                onUndo: { [weak self] in
                    guard let self, let pending = self.pendingMailtoContext else { return }
                    self.pendingMailtoContext = nil
                    self.composeContext = pending
                }
            )
            return true
        }

        composeContext = parsedContext
        return true
    }

    private static let maxRecipientsPerField = 50
    private static let maxAddressLength = 320
    private static let maxSubjectLength = 998
    private static let maxBodyLength = 65_536

    private static func sanitizeHeaderField(_ raw: String, maxLength: Int) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength))
        for scalar in raw.unicodeScalars {
            // Strip CR, LF, NUL, and all ASCII C0/DEL control characters.
            if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            }
            scalars.append(scalar)
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespaces)
        if cleaned.count > maxLength {
            return String(cleaned.prefix(maxLength))
        }
        return cleaned
    }

    private static func sanitizeBodyField(_ raw: String, maxLength: Int) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(normalized.unicodeScalars.count, maxLength))
        for scalar in normalized.unicodeScalars {
            // Allow LF and TAB in message bodies; strip NUL and all other C0/DEL control characters.
            if scalar == "\n" || scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F) {
                scalars.append(scalar)
            }
        }
        let cleaned = String(scalars)
        if cleaned.count > maxLength {
            return String(cleaned.prefix(maxLength))
        }
        return cleaned
    }

    /// Quote-aware comma splitting that preserves commas inside quoted display names
    /// (e.g. `"Doe, Jane" <jane@example.com>, bob@example.com`), strips control chars,
    /// and validates mailbox address syntax.
    private static func parseAndValidateAddresses(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in raw {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == "," && !inQuotes {
                parts.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            parts.append(current)
        }

        return parts.compactMap { candidate -> String? in
            // Reject header-injection payloads containing CR/LF/NUL inside a recipient before sanitization.
            if candidate.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
                return nil
            }
            let cleaned = sanitizeHeaderField(candidate, maxLength: maxAddressLength)
            guard !cleaned.isEmpty, isValidRecipient(cleaned) else {
                return nil
            }
            return cleaned
        }
    }

    private static func isValidRecipient(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maxAddressLength else { return false }

        let addrSpec: String
        if let openIdx = value.lastIndex(of: "<"), value.hasSuffix(">") {
            let start = value.index(after: openIdx)
            let end = value.index(before: value.endIndex)
            guard start < end else { return false }
            addrSpec = String(value[start..<end]).trimmingCharacters(in: .whitespaces)
        } else {
            addrSpec = value
        }

        // Bare email address must have no whitespace, no colons, no angle brackets, and exactly one '@'.
        guard !addrSpec.isEmpty,
              !addrSpec.contains(":"),
              !addrSpec.contains("<"),
              !addrSpec.contains(">"),
              !addrSpec.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        else {
            return false
        }

        let pieces = addrSpec.split(separator: "@", omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return false }
        let local = pieces[0]
        let domain = pieces[1]
        guard !local.isEmpty, local.count <= 64,
              !domain.isEmpty, domain.count <= 255,
              !domain.hasPrefix("."), !domain.hasSuffix("."),
              !domain.contains("..")
        else {
            return false
        }
        return true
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
