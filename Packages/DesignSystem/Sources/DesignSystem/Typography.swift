import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

/// Dynamic Type-respecting typography scale for Fastermail.
///
/// Every SwiftUI token derives from semantic Dynamic Type text styles so text scales seamlessly
/// with Accessibility Larger Text settings. UIKit mirrors are provided for the 120Hz thread list.
public enum Typography: Sendable {

    // MARK: - Thread List

    /// Sender name for unread threads (semibold/bold for immediate scanability).
    public static var senderUnread: Font {
        .subheadline.weight(.semibold)
    }

    /// Sender name for read threads.
    public static var senderRead: Font {
        .subheadline.weight(.regular)
    }

    /// Convenience helper selecting the unread or read sender font.
    public static func sender(isUnread: Bool) -> Font {
        isUnread ? senderUnread : senderRead
    }

    /// Subject line in thread list for unread threads.
    public static var subjectUnread: Font {
        .subheadline.weight(.medium)
    }

    /// Subject line in thread list for read threads.
    public static var subjectRead: Font {
        .subheadline.weight(.regular)
    }

    /// Convenience helper selecting the unread or read subject font.
    public static func subject(isUnread: Bool) -> Font {
        isUnread ? subjectUnread : subjectRead
    }

    /// Single- or two-line message preview snippet in thread list.
    public static var previewSnippet: Font {
        .footnote.weight(.regular)
    }

    /// Compact tabular timestamp for thread list and message headers.
    public static var timestamp: Font {
        .caption.monospacedDigit()
    }

    // MARK: - Section & Message Headers

    /// Uppercase/compact section header (e.g. "Pinned", "Today", "Earlier", sidebar groups).
    public static var sectionHeader: Font {
        .caption.weight(.semibold)
    }

    /// Full email subject headline in the message viewer.
    public static var messageSubject: Font {
        .title3.weight(.semibold)
    }

    /// Primary sender/participant name inside an expanded message header.
    public static var messageHeaderTitle: Font {
        .subheadline.weight(.semibold)
    }

    /// Field label in expanded message details (e.g. "From", "To", "Cc").
    public static var messageHeaderLabel: Font {
        .caption.weight(.medium)
    }

    /// Field value in expanded message details (addresses, date, security status).
    public static var messageHeaderValue: Font {
        .caption.weight(.regular)
    }

    // MARK: - Pills, Badges & Chrome

    /// Compact label/folder pill text.
    public static var labelPill: Font {
        .caption2.weight(.semibold)
    }

    /// Unread count badge and thread message count indicator.
    public static var badge: Font {
        .caption2.weight(.semibold).monospacedDigit()
    }

    /// Tracker privacy pill text.
    public static var trackerPill: Font {
        .caption2.weight(.medium)
    }

    /// Attachment chip filename.
    public static var attachmentName: Font {
        .footnote.weight(.medium)
    }

    /// Attachment chip size/status metadata.
    public static var attachmentMeta: Font {
        .caption2.monospacedDigit()
    }

    /// Floating undo toast message copy.
    public static var toastMessage: Font {
        .subheadline.weight(.medium)
    }

    /// Floating undo toast action button ("Undo").
    public static var toastAction: Font {
        .subheadline.weight(.semibold)
    }

    /// Offline status banner copy.
    public static var offlineBanner: Font {
        .footnote.weight(.medium)
    }

    /// Empty mailbox state headline.
    public static var emptyStateTitle: Font {
        .headline.weight(.semibold)
    }

    /// Empty mailbox state descriptive body.
    public static var emptyStateBody: Font {
        .subheadline.weight(.regular)
    }

    /// Primary/secondary inline action button label.
    public static var buttonLabel: Font {
        .subheadline.weight(.semibold)
    }

    /// Monospaced caption for hex values, DKIM/headers, or diagnostics.
    public static var monoCaption: Font {
        .caption2.monospaced()
    }

    // MARK: - UIKit Dynamic Type Mirrors (120Hz Thread List)

    #if canImport(UIKit)
    public enum UIKit: Sendable {
        public static var senderUnread: UIFont {
            preferredFont(for: .subheadline, weight: .semibold)
        }

        public static var senderRead: UIFont {
            preferredFont(for: .subheadline, weight: .regular)
        }

        public static func sender(isUnread: Bool) -> UIFont {
            isUnread ? senderUnread : senderRead
        }

        public static var subjectUnread: UIFont {
            preferredFont(for: .subheadline, weight: .medium)
        }

        public static var subjectRead: UIFont {
            preferredFont(for: .subheadline, weight: .regular)
        }

        public static func subject(isUnread: Bool) -> UIFont {
            isUnread ? subjectUnread : subjectRead
        }

        public static var previewSnippet: UIFont {
            preferredFont(for: .footnote, weight: .regular)
        }

        public static var timestamp: UIFont {
            preferredMonospacedDigitFont(for: .caption1, weight: .regular)
        }

        public static var sectionHeader: UIFont {
            preferredFont(for: .caption1, weight: .semibold)
        }

        public static var messageSubject: UIFont {
            preferredFont(for: .title3, weight: .semibold)
        }

        public static var messageHeaderTitle: UIFont {
            preferredFont(for: .subheadline, weight: .semibold)
        }

        public static var messageHeaderLabel: UIFont {
            preferredFont(for: .caption1, weight: .medium)
        }

        public static var messageHeaderValue: UIFont {
            preferredFont(for: .caption1, weight: .regular)
        }

        public static var labelPill: UIFont {
            preferredFont(for: .caption2, weight: .semibold)
        }

        public static var badge: UIFont {
            preferredMonospacedDigitFont(for: .caption2, weight: .semibold)
        }

        private static func preferredFont(
            for style: UIFont.TextStyle,
            weight: UIFont.Weight,
            compatibleWith traitCollection: UITraitCollection? = nil
        ) -> UIFont {
            let resolvedTraits = traitCollection ?? UITraitCollection.current
            let effectiveWeight = adjustedWeight(weight, for: resolvedTraits.legibilityWeight)
            let baseSize = basePointSize(for: style)
            let font = UIFont.systemFont(ofSize: baseSize, weight: effectiveWeight)
            return UIFontMetrics(forTextStyle: style).scaledFont(for: font, compatibleWith: resolvedTraits)
        }

        private static func preferredMonospacedDigitFont(
            for style: UIFont.TextStyle,
            weight: UIFont.Weight,
            compatibleWith traitCollection: UITraitCollection? = nil
        ) -> UIFont {
            let resolvedTraits = traitCollection ?? UITraitCollection.current
            let effectiveWeight = adjustedWeight(weight, for: resolvedTraits.legibilityWeight)
            let baseSize = basePointSize(for: style)
            let monospaced = UIFont.monospacedDigitSystemFont(ofSize: baseSize, weight: effectiveWeight)
            return UIFontMetrics(forTextStyle: style).scaledFont(for: monospaced, compatibleWith: resolvedTraits)
        }

        private static func adjustedWeight(
            _ weight: UIFont.Weight,
            for legibilityWeight: UILegibilityWeight
        ) -> UIFont.Weight {
            guard legibilityWeight == .bold else { return weight }
            switch weight {
            case .ultraLight, .thin, .light, .regular:
                return .semibold
            case .medium:
                return .bold
            case .semibold:
                return .bold
            default:
                return .heavy
            }
        }

        private static func basePointSize(for style: UIFont.TextStyle) -> CGFloat {
            let defaultTraits = UITraitCollection(preferredContentSizeCategory: .large)
            return UIFontDescriptor
                .preferredFontDescriptor(withTextStyle: style, compatibleWith: defaultTraits)
                .pointSize
        }
    }
    #endif
}
