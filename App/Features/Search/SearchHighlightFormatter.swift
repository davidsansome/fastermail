import DesignSystem
import Foundation
import Storage
import SwiftUI

/// Converts JMAP `SearchSnippet` `<mark>` markup (and local search terms) into styled `AttributedString`s.
enum SearchHighlightFormatter {
    /// Renders a server `SearchSnippet` containing `<mark>...</mark>` tags (plus HTML entities),
    /// or falls back to local case-insensitive term highlighting when no server snippet is available.
    static func attributedText(
        serverSnippet: String?,
        fallbackText: String,
        localTerms: [String],
        baseFont: Font,
        baseColor: Color
    ) -> AttributedString {
        if let serverSnippet, !serverSnippet.isEmpty {
            return parseMarkedSnippet(serverSnippet, baseFont: baseFont, baseColor: baseColor)
        }
        return highlightLocalTerms(
            in: fallbackText,
            terms: localTerms,
            baseFont: baseFont,
            baseColor: baseColor
        )
    }

    /// Parses `<mark>...</mark>` spans returned by RFC 8621 `SearchSnippet/get` into bold/accent runs.
    static func parseMarkedSnippet(
        _ rawSnippet: String,
        baseFont: Font,
        baseColor: Color
    ) -> AttributedString {
        var result = AttributedString()
        var cursor = rawSnippet.startIndex
        let end = rawSnippet.endIndex
        let openTag = "<mark>"
        let closeTag = "</mark>"

        while cursor < end {
            if let openRange = rawSnippet.range(of: openTag, options: [.caseInsensitive], range: cursor..<end) {
                if cursor < openRange.lowerBound {
                    let rawPlain = stripRawMarkTags(String(rawSnippet[cursor..<openRange.lowerBound]))
                    let plain = decodeHTMLEntities(rawPlain)
                    appendSegment(plain, highlighted: false, baseFont: baseFont, baseColor: baseColor, to: &result)
                }

                let afterOpen = openRange.upperBound
                if let closeRange = rawSnippet.range(of: closeTag, options: [.caseInsensitive], range: afterOpen..<end) {
                    let rawMarked = stripRawMarkTags(String(rawSnippet[afterOpen..<closeRange.lowerBound]))
                    let marked = decodeHTMLEntities(rawMarked)
                    appendSegment(marked, highlighted: true, baseFont: baseFont, baseColor: baseColor, to: &result)
                    cursor = closeRange.upperBound
                } else {
                    let rawRemainder = stripRawMarkTags(String(rawSnippet[afterOpen..<end]))
                    let remainder = decodeHTMLEntities(rawRemainder)
                    appendSegment(remainder, highlighted: true, baseFont: baseFont, baseColor: baseColor, to: &result)
                    cursor = end
                }
            } else {
                let rawRemainder = stripRawMarkTags(String(rawSnippet[cursor..<end]))
                let remainder = decodeHTMLEntities(rawRemainder)
                appendSegment(remainder, highlighted: false, baseFont: baseFont, baseColor: baseColor, to: &result)
                cursor = end
            }
        }

        return result
    }

    /// Applies case-insensitive bold/accent highlighting for instant local FTS5 results before server snippets arrive.
    static func highlightLocalTerms(
        in text: String,
        terms: [String],
        baseFont: Font,
        baseColor: Color
    ) -> AttributedString {
        var attributed = AttributedString(text)
        attributed.font = baseFont
        attributed.foregroundColor = baseColor

        let cleanedTerms = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }

        guard !cleanedTerms.isEmpty, !text.isEmpty else {
            return attributed
        }

        for term in cleanedTerms {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex)
            {
                if let lower = AttributedString.Index(range.lowerBound, within: attributed),
                   let upper = AttributedString.Index(range.upperBound, within: attributed)
                {
                    attributed[lower..<upper].font = baseFont.bold()
                    attributed[lower..<upper].foregroundColor = ThemePalette.accent
                    attributed[lower..<upper].backgroundColor = ThemePalette.accentSubtle
                }
                searchStart = range.upperBound
            }
        }

        return attributed
    }

    /// Extracts highlightable text terms from a raw search query (free text + subject/from/to terms).
    static func highlightTerms(from rawQuery: String) -> [String] {
        let parsed = SearchQueryParser.parse(rawQuery)
        var terms: [String] = []
        terms.append(contentsOf: parsed.freeTextTerms.map(\.value))
        terms.append(contentsOf: parsed.subjectTerms.map(\.value))
        return terms
    }

    private static func appendSegment(
        _ text: String,
        highlighted: Bool,
        baseFont: Font,
        baseColor: Color,
        to result: inout AttributedString
    ) {
        guard !text.isEmpty else { return }
        var segment = AttributedString(text)
        if highlighted {
            segment.font = baseFont.bold()
            segment.foregroundColor = ThemePalette.accent
            segment.backgroundColor = ThemePalette.accentSubtle
        } else {
            segment.font = baseFont
            segment.foregroundColor = baseColor
        }
        result.append(segment)
    }

    /// Strips any stray raw `<mark>` / `</mark>` markup BEFORE HTML entity decoding so
    /// literal `&lt;mark&gt;` text inside an email is preserved verbatim after decoding.
    private static func stripRawMarkTags(_ raw: String) -> String {
        guard raw.contains("<") && raw.contains(">") else { return raw }
        return raw.replacingOccurrences(of: "</?mark>", with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// Single-pass left-to-right HTML entity decoder supporting named entities, decimal
    /// numeric character references (`&#8217;`), and hexadecimal references (`&#x2014;`).
    /// Decoding in one pass guarantees double-encoded input like `&amp;lt;` decodes once to `&lt;`.
    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        var result = String()
        result.reserveCapacity(text.count)

        var index = text.startIndex
        let end = text.endIndex

        while index < end {
            if text[index] == "&" {
                let bodyStart = text.index(after: index)
                let maxScanEnd = text.index(bodyStart, offsetBy: 16, limitedBy: end) ?? end
                var scan = bodyStart
                var semicolonIndex: String.Index?

                while scan < maxScanEnd {
                    let ch = text[scan]
                    if ch == ";" {
                        semicolonIndex = scan
                        break
                    }
                    if ch == "&" || ch.isWhitespace {
                        break
                    }
                    scan = text.index(after: scan)
                }

                if let semi = semicolonIndex,
                   let decoded = decodeEntityBody(text[bodyStart..<semi])
                {
                    result.append(decoded)
                    index = text.index(after: semi)
                    continue
                }
            }

            result.append(text[index])
            index = text.index(after: index)
        }

        return result
    }

    private static func decodeEntityBody(_ body: Substring) -> String? {
        guard !body.isEmpty else { return nil }

        if body.first == "#" {
            let digits = body.dropFirst()
            guard !digits.isEmpty else { return nil }

            let codePoint: UInt32?
            if let first = digits.first, first == "x" || first == "X" {
                let hex = digits.dropFirst()
                codePoint = hex.isEmpty ? nil : UInt32(hex, radix: 16)
            } else {
                codePoint = UInt32(digits, radix: 10)
            }

            guard let value = codePoint else { return nil }
            if value == 0 {
                return "\u{FFFD}"
            }
            guard let scalar = UnicodeScalar(value) else { return nil }
            return String(scalar)
        }

        switch body {
        case "amp", "AMP": return "&"
        case "lt", "LT": return "<"
        case "gt", "GT": return ">"
        case "quot", "QUOT": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "ndash": return "–"
        case "mdash": return "—"
        case "lsquo": return "‘"
        case "rsquo": return "’"
        case "ldquo": return "“"
        case "rdquo": return "”"
        case "hellip": return "…"
        case "copy", "COPY": return "©"
        case "reg", "REG": return "®"
        case "trade": return "™"
        case "bull": return "•"
        case "middot": return "·"
        default: return nil
        }
    }
}
