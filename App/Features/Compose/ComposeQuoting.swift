import Foundation
import HTMLRendering
import Storage

extension ComposeViewModel {
    func prefixSubject(_ raw: String, with prefix: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        let lowerPrefix = prefix.lowercased()
        if lower.hasPrefix(lowerPrefix) {
            return trimmed
        }
        if lowerPrefix == "fwd:" && lower.hasPrefix("fw:") {
            return trimmed
        }
        return "\(prefix) \(trimmed)"
    }

    func extractReadableBody(from email: EmailRecord) -> String {
        if let text = email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        if let extracted = email.plainTextExtracted?.trimmingCharacters(in: .whitespacesAndNewlines), !extracted.isEmpty {
            return extracted
        }
        if let html = email.htmlBody, !html.isEmpty {
            let fallback = ComposeHelpers.plainTextFallback(from: html)
            if !fallback.isEmpty {
                return fallback
            }
        }
        return ""
    }

    func formatQuotedReply(source: EmailRecord, bodyText: String) -> String {
        let quotedLines = bodyText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")

        return "\(Self.attribution(of: source))\n\(quotedLines)"
    }

    func formatForwardedBlock(source: EmailRecord, bodyText: String) -> String {
        (Self.forwardedHeader(of: source) + ["", bodyText]).joined(separator: "\n")
    }

    private static func attribution(of source: EmailRecord) -> String {
        let sender = source.parsedFrom.first.map { ThreadFormatting.formattedAddressList([$0]) } ?? "Sender"
        return "On \(shownDate(of: source)), \(sender) wrote:"
    }

    private static func forwardedHeader(of source: EmailRecord) -> [String] {
        var lines = [
            "---------- Forwarded message ----------",
            "From: \(ThreadFormatting.formattedAddressList(source.parsedFrom))",
            "Date: \(shownDate(of: source))",
            "Subject: \(source.subject)",
            "To: \(ThreadFormatting.formattedAddressList(source.parsedTo))",
        ]
        if !source.parsedCc.isEmpty {
            lines.append("Cc: \(ThreadFormatting.formattedAddressList(source.parsedCc))")
        }
        return lines
    }

    private static func shownDate(of source: EmailRecord) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: source.sentAt ?? source.receivedAt))
    }

    // MARK: - Clean Fastmail-Style HTML & Verbatim Quoting Helpers

    /// Wraps inner Squire HTML in a minimal, style-free HTML5 document matching Fastmail Web UI
    /// (zero inline styles on `<body>`, no `margin:0;padding:0`, no hardcoded font/color).
    static func wrapFastmailHTMLDocument(bodyInnerHTML: String) -> String {
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title></title></head><body>\(bodyInnerHTML)</body></html>"
    }

    /// Sanitizes third-party/draft HTML by stripping tracking pixels (`TrackerStripper`),
    /// sanitizing via `HTMLSanitizer(allowDirectRemoteImages: false)` (blocking scripts, event handlers,
    /// dangerous URLs, and remote image leaks), removing `<style>` blocks, optionally stripping nested
    /// `id="qt"` and unattached `cid:` `<img>` tags, and extracting the inner `<body>` contents so it
    /// nests cleanly inside Squire or `<blockquote type="cite" id="qt">`.
    static func sanitizeAndExtractBodyHTML(
        _ rawHTML: String,
        stripCIDImages: Bool = false,
        stripQuoteIds: Bool = false
    ) -> String {
        let trackerStripped = TrackerStripper().strip(rawHTML).html
        let sanitizer = HTMLSanitizer(proxyHost: nil, allowDirectRemoteImages: false)
        let sanitized = sanitizer.sanitize(trackerStripped)
        var cleaned = sanitized.replacingOccurrences(
            of: "<style\\b[^>]*>[\\s\\S]*?</style>",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        if stripQuoteIds {
            cleaned = cleaned.replacingOccurrences(
                of: #"\s+id\s*=\s*(?:"qt"|'qt'|qt\b)"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        if stripCIDImages {
            cleaned = cleaned.replacingOccurrences(
                of: #"<img\b[^>]*\bsrc\s*=\s*(?:"cid:[^"]*"|'cid:[^']*'|cid:[^\s>]+)[^>]*>"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return extractInnerBodyHTML(from: cleaned)
    }

    private static func extractInnerBodyHTML(from html: String) -> String {
        // Extract contents between <body ...> and </body> if present.
        if let openRange = html.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            let afterOpen = html[openRange.upperBound...]
            if let closeRange = afterOpen.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
                return String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return String(afterOpen).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return html.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Converts plain text into clean semantic `<div>` lines without any Markdown parsing.
    static func escapePlainTextToHTML(_ plainText: String) -> String {
        let normalized = plainText.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { line -> String in
            if line.isEmpty {
                return "<div><br></div>"
            }
            return "<div>\(escapeHTML(String(line)))</div>"
        }.joined()
    }

    static func signatureHTML(for identity: IdentityRecord?) -> String {
        guard let identity else { return "" }
        let rawHTML = identity.htmlSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawHTML.isEmpty {
            let inner = sanitizeAndExtractBodyHTML(rawHTML)
            return inner.isEmpty ? "" : "<div data-fm-signature=\"true\">\(inner)</div>"
        }
        let rawText = identity.textSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawText.isEmpty {
            return "<div data-fm-signature=\"true\">\(escapePlainTextToHTML(rawText))</div>"
        }
        return ""
    }

    /// Builds a Fastmail-compatible quoted reply block preserving the original email's sanitized HTML
    /// verbatim inside `<blockquote type="cite" id="qt">` (or HTML-escaped plain text for plain-text emails).
    static func formatQuotedReplyHTML(source: EmailRecord, plainBodyText: String) -> String {
        let quotedInner: String
        if let rawHTML = source.htmlBody, !rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            quotedInner = sanitizeAndExtractBodyHTML(rawHTML, stripCIDImages: true, stripQuoteIds: true)
        } else {
            quotedInner = escapePlainTextToHTML(plainBodyText)
        }
        return "<div>\(escapeHTML(attribution(of: source)))</div><blockquote type=\"cite\" id=\"qt\">\(quotedInner)</blockquote>"
    }

    /// Builds a clean HTML forwarded message block preserving the original email's sanitized HTML verbatim.
    static func formatForwardedHTML(source: EmailRecord, plainBodyText: String) -> String {
        let headersHTML = forwardedHeader(of: source).map { "<div>\(escapeHTML($0))</div>" }.joined()
        let forwardedInner: String
        if let rawHTML = source.htmlBody, !rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            forwardedInner = sanitizeAndExtractBodyHTML(rawHTML, stripCIDImages: true, stripQuoteIds: true)
        } else {
            forwardedInner = escapePlainTextToHTML(plainBodyText)
        }
        return "\(headersHTML)<div><br></div><blockquote type=\"cite\" id=\"qt\">\(forwardedInner)</blockquote>"
    }
}
