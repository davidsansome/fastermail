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
                    let plain = decodeHTMLEntities(String(rawSnippet[cursor..<openRange.lowerBound]))
                    appendSegment(plain, highlighted: false, baseFont: baseFont, baseColor: baseColor, to: &result)
                }

                let afterOpen = openRange.upperBound
                if let closeRange = rawSnippet.range(of: closeTag, options: [.caseInsensitive], range: afterOpen..<end) {
                    let marked = decodeHTMLEntities(String(rawSnippet[afterOpen..<closeRange.lowerBound]))
                    appendSegment(marked, highlighted: true, baseFont: baseFont, baseColor: baseColor, to: &result)
                    cursor = closeRange.upperBound
                } else {
                    let remainder = decodeHTMLEntities(String(rawSnippet[afterOpen..<end]))
                    appendSegment(remainder, highlighted: true, baseFont: baseFont, baseColor: baseColor, to: &result)
                    cursor = end
                }
            } else {
                let remainder = decodeHTMLEntities(String(rawSnippet[cursor..<end]))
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

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var decoded = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        // Strip any stray non-mark HTML tags cleanly if a server returned escaped/mixed markup.
        if decoded.contains("<") && decoded.contains(">") {
            decoded = decoded.replacingOccurrences(of: "</?mark>", with: "", options: [.regularExpression, .caseInsensitive])
        }
        return decoded
    }
}
