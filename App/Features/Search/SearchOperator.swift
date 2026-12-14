import Foundation

/// Quick operator filter chips supported by Fastermail's local FTS5 & JMAP hybrid search.
enum SearchOperatorChip: String, CaseIterable, Identifiable, Sendable {
    case from
    case to
    case subject
    case hasAttachment = "has:attachment"
    case isUnread = "is:unread"
    case isPinned = "is:pinned"
    case inMailbox = "in"

    var id: String { rawValue }

    var token: String {
        switch self {
        case .from: "from:"
        case .to: "to:"
        case .subject: "subject:"
        case .hasAttachment: "has:attachment"
        case .isUnread: "is:unread"
        case .isPinned: "is:pinned"
        case .inMailbox: "in:"
        }
    }

    var displayLabel: String {
        token
    }

    var systemImage: String {
        switch self {
        case .from: "person"
        case .to: "arrow.up.right"
        case .subject: "text.alignleft"
        case .hasAttachment: "paperclip"
        case .isUnread: "envelope.badge"
        case .isPinned: "pin"
        case .inMailbox: "folder"
        }
    }

    /// Whether this operator is a standalone boolean flag (toggles on/off) vs prefix awaiting user text.
    var isStandaloneFlag: Bool {
        switch self {
        case .hasAttachment, .isUnread, .isPinned:
            return true
        case .from, .to, .subject, .inMailbox:
            return false
        }
    }

    var accessibilityID: String {
        "search.chip.\(rawValue)"
    }

    /// Returns `true` when this operator is currently present in `query`.
    func isActive(in query: String) -> Bool {
        let lower = query.lowercased()
        if isStandaloneFlag {
            return lower
                .split(whereSeparator: \.isWhitespace)
                .contains { $0 == token }
        } else {
            return lower
                .split(whereSeparator: \.isWhitespace)
                .contains { $0.hasPrefix(token) }
        }
    }

    /// Applies this operator chip cleanly to `query`.
    /// Standalone flags toggle on/off; value prefixes insert a clean token ready for typing.
    func apply(to query: String) -> String {
        let trimmedEnd = query.replacingOccurrences(
            of: "\\s+$",
            with: "",
            options: .regularExpression
        )

        if isStandaloneFlag {
            let parts = query.split(whereSeparator: \.isWhitespace).map(String.init)
            if parts.contains(where: { $0.lowercased() == token }) {
                let remaining = parts.filter { $0.lowercased() != token }
                return remaining.joined(separator: " ")
            }
            if trimmedEnd.isEmpty {
                return "\(token) "
            }
            return "\(trimmedEnd) \(token) "
        } else {
            // Avoid inserting duplicate trailing prefix if user tapped twice.
            if trimmedEnd.lowercased().hasSuffix(token) {
                return trimmedEnd
            }
            if trimmedEnd.isEmpty {
                return token
            }
            return "\(trimmedEnd) \(token)"
        }
    }
}
