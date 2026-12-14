import Foundation

/// Result of compiling a user-composed message with ``MarkdownToEmailHTML``.
public struct EmailComposedBody: Sendable, Equatable {
    /// Clean plain-text representation suitable for `text/plain`.
    public let plainText: String
    /// Inline-styled email HTML suitable for `text/html`, or `nil` when the input has no
    /// Markdown formatting (keeping pure plain-text emails lightweight).
    public let html: String?

    public init(plainText: String, html: String?) {
        self.plainText = plainText
        self.html = html
    }
}

/// Fast, zero-dependency plain-text + Markdown-to-email-HTML compiler.
///
/// Supports:
/// - ATX headings (`#` through `######`)
/// - Bold (`**text**`, `__text__`) and italic (`*text*`, `_text_`)
/// - Inline code (`` `code` ``) and fenced code blocks (```` ```...``` ````)
/// - Inline links (`[label](https://...)`) with strict URL scheme validation
/// - Blockquotes (`> ...`, including nested `>> ...`) and quoted-reply styling
/// - Unordered lists (`- `, `* `, `+ `) and ordered lists (`1. `)
/// - Lightweight plain-text fast path returning `html == nil` when no Markdown syntax is present
public struct MarkdownToEmailHTML: Sendable, Equatable {
    public let fontFamily: String
    public let textColor: String
    public let linkColor: String
    public let quoteBorderColor: String
    public let quoteTextColor: String
    public let codeBackgroundColor: String

    public init(
        fontFamily: String = "-apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif",
        textColor: String = "#1c1e21",
        linkColor: String = "#1a66cc",
        quoteBorderColor: String = "#cbd5e1",
        quoteTextColor: String = "#52606d",
        codeBackgroundColor: String = "#f1f5f9"
    ) {
        self.fontFamily = fontFamily
        self.textColor = textColor
        self.linkColor = linkColor
        self.quoteBorderColor = quoteBorderColor
        self.quoteTextColor = quoteTextColor
        self.codeBackgroundColor = codeBackgroundColor
    }

    /// Compiles a composed message (and optional quoted reply block) into `plainText` and inline-styled `html`.
    ///
    /// When `input` contains no Markdown syntax and `quotedReply == nil` and `forceHTML == false`,
    /// `html` is returned as `nil` so pure plain-text emails stay lightweight.
    public func compile(
        _ input: String,
        quotedReply: String? = nil,
        quotedAttribution: String? = nil,
        forceHTML: Bool = false
    ) -> EmailComposedBody {
        let normalizedInput = normalizeLineEndings(input)
        let normalizedQuote = quotedReply.map(normalizeLineEndings)

        let bodyResult = renderBlocks(normalizedInput)
        let hasFormatting = bodyResult.containsMarkdown || normalizedQuote != nil || forceHTML

        let finalPlainText: String
        if let quote = normalizedQuote, !quote.isEmpty {
            let quotedLines = quote
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    line.isEmpty ? ">" : "> \(line)"
                }
                .joined(separator: "\n")
            var parts: [String] = []
            if !bodyResult.plainText.isEmpty {
                parts.append(bodyResult.plainText)
            }
            if let attr = quotedAttribution, !attr.isEmpty {
                parts.append("\(attr)\n\(quotedLines)")
            } else {
                parts.append(quotedLines)
            }
            finalPlainText = parts.joined(separator: "\n\n")
        } else {
            finalPlainText = bodyResult.plainText
        }

        guard hasFormatting else {
            return EmailComposedBody(plainText: normalizedInput, html: nil)
        }

        var htmlParts: [String] = [bodyResult.html]
        if let quote = normalizedQuote, !quote.isEmpty {
            htmlParts.append(renderQuotedReplyHTML(quote, attribution: quotedAttribution))
        }

        let bodyContent = htmlParts.filter { !$0.isEmpty }.joined(separator: "\n")
        let fullHTML = """
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8"></head>
        <body style="margin:0;padding:0;font-family:\(fontFamily);font-size:15px;line-height:1.5;color:\(textColor);">
        \(bodyContent)
        </body>
        </html>
        """

        return EmailComposedBody(plainText: finalPlainText, html: fullHTML)
    }

    /// Formats a quoted reply section with clean email-safe inline styles.
    public func renderQuotedReplyHTML(_ quotedText: String, attribution: String? = nil) -> String {
        let normalized = normalizeLineEndings(quotedText)
        let escapedBody = HTMLTokenizer.escapeHTMLText(normalized)
            .replacingOccurrences(of: "\n", with: "<br>")
        var out = ""
        if let attribution, !attribution.isEmpty {
            let escapedAttr = HTMLTokenizer.escapeHTMLText(attribution)
            out += "<div style=\"margin:16px 0 6px 0;font-size:13px;color:\(quoteTextColor);\">\(escapedAttr)</div>\n"
        }
        out += "<blockquote type=\"cite\" style=\"margin:8px 0 0 0;padding:4px 0 4px 12px;border-left:3px solid \(quoteBorderColor);color:\(quoteTextColor);\">\(escapedBody)</blockquote>"
        return out
    }

    // MARK: - Block Parser

    private struct BlockRenderResult {
        let html: String
        let plainText: String
        let containsMarkdown: Bool
    }

    private func renderBlocks(_ input: String) -> BlockRenderResult {
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var htmlBlocks: [String] = []
        var plainBlocks: [String] = []
        var foundMarkdown = false

        var i = 0
        let count = lines.count

        while i < count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Skip blank lines between blocks
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` ... ```)
            if trimmed.hasPrefix("```") {
                foundMarkdown = true
                i += 1
                var codeLines: [String] = []
                while i < count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < count { i += 1 } // consume closing ```
                let rawCode = codeLines.joined(separator: "\n")
                let escaped = HTMLTokenizer.escapeHTMLText(rawCode)
                htmlBlocks.append(
                    "<pre style=\"margin:0 0 12px 0;padding:10px 12px;background-color:\(codeBackgroundColor);border-radius:6px;overflow-x:auto;font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,monospace;font-size:13px;line-height:1.45;\"><code>\(escaped)</code></pre>"
                )
                plainBlocks.append(rawCode)
                continue
            }

            // 2. ATX Heading (# .. ######)
            if let heading = parseHeading(line) {
                foundMarkdown = true
                let inline = renderInline(heading.text)
                let fontSize: Int
                switch heading.level {
                case 1: fontSize = 22
                case 2: fontSize = 19
                case 3: fontSize = 17
                case 4: fontSize = 15
                default: fontSize = 14
                }
                htmlBlocks.append(
                    "<h\(heading.level) style=\"margin:0 0 10px 0;font-size:\(fontSize)px;font-weight:700;line-height:1.3;color:\(textColor);\">\(inline.html)</h\(heading.level)>"
                )
                plainBlocks.append(inline.plainText)
                i += 1
                continue
            }

            // 3. Horizontal rule (---, ***, ___)
            if isHorizontalRule(trimmed) {
                foundMarkdown = true
                htmlBlocks.append("<hr style=\"border:none;border-top:1px solid \(quoteBorderColor);margin:14px 0;\">")
                plainBlocks.append("---")
                i += 1
                continue
            }

            // 4. Blockquote / quoted-reply (> ...)
            if isBlockquoteLine(line) {
                foundMarkdown = true
                var quoteLines: [String] = []
                while i < count && isBlockquoteLine(lines[i]) {
                    quoteLines.append(stripSingleQuotePrefix(lines[i]))
                    i += 1
                }
                let inner = renderBlocks(quoteLines.joined(separator: "\n"))
                htmlBlocks.append(
                    "<blockquote type=\"cite\" style=\"margin:0 0 12px 0;padding:4px 0 4px 12px;border-left:3px solid \(quoteBorderColor);color:\(quoteTextColor);\">\(inner.html)</blockquote>"
                )
                let plainQuoted = inner.plainText
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.isEmpty ? ">" : "> \($0)" }
                    .joined(separator: "\n")
                plainBlocks.append(plainQuoted)
                continue
            }

            // 5. Unordered list (- , * , + )
            if parseUnorderedListItem(line) != nil {
                foundMarkdown = true
                var itemsHTML: [String] = []
                var itemsPlain: [String] = []
                while i < count, let itemText = parseUnorderedListItem(lines[i]) {
                    let inline = renderInline(itemText)
                    itemsHTML.append("<li style=\"margin:0 0 4px 0;\">\(inline.html)</li>")
                    itemsPlain.append("- \(inline.plainText)")
                    i += 1
                }
                htmlBlocks.append(
                    "<ul style=\"margin:0 0 12px 0;padding-left:22px;\">\(itemsHTML.joined())</ul>"
                )
                plainBlocks.append(itemsPlain.joined(separator: "\n"))
                continue
            }

            // 6. Ordered list (1. , 2. , ...)
            if parseOrderedListItem(line) != nil {
                foundMarkdown = true
                var itemsHTML: [String] = []
                var itemsPlain: [String] = []
                var startNumber: Int? = nil
                while i < count, let item = parseOrderedListItem(lines[i]) {
                    if startNumber == nil { startNumber = item.number }
                    let inline = renderInline(item.text)
                    itemsHTML.append("<li style=\"margin:0 0 4px 0;\">\(inline.html)</li>")
                    itemsPlain.append("\(item.number). \(inline.plainText)")
                    i += 1
                }
                let startAttr = (startNumber ?? 1) != 1 ? " start=\"\(startNumber!)\"" : ""
                htmlBlocks.append(
                    "<ol\(startAttr) style=\"margin:0 0 12px 0;padding-left:22px;\">\(itemsHTML.joined())</ol>"
                )
                plainBlocks.append(itemsPlain.joined(separator: "\n"))
                continue
            }

            // 7. Paragraph (accumulates contiguous non-special lines)
            var paraLines: [String] = []
            while i < count {
                let current = lines[i]
                let currentTrimmed = current.trimmingCharacters(in: .whitespaces)
                if currentTrimmed.isEmpty
                    || currentTrimmed.hasPrefix("```")
                    || parseHeading(current) != nil
                    || isHorizontalRule(currentTrimmed)
                    || isBlockquoteLine(current)
                    || parseUnorderedListItem(current) != nil
                    || parseOrderedListItem(current) != nil {
                    break
                }
                paraLines.append(current)
                i += 1
            }

            var renderedHTML: [String] = []
            var renderedPlain: [String] = []
            for pLine in paraLines {
                let inline = renderInline(pLine)
                if inline.containsMarkdown {
                    foundMarkdown = true
                }
                renderedHTML.append(inline.html)
                renderedPlain.append(inline.plainText)
            }

            htmlBlocks.append(
                "<p style=\"margin:0 0 12px 0;\">\(renderedHTML.joined(separator: "<br>"))</p>"
            )
            plainBlocks.append(renderedPlain.joined(separator: "\n"))
        }

        return BlockRenderResult(
            html: htmlBlocks.joined(separator: "\n"),
            plainText: plainBlocks.joined(separator: "\n\n"),
            containsMarkdown: foundMarkdown
        )
    }

    // MARK: - Inline Parser

    private struct InlineRenderResult {
        let html: String
        let plainText: String
        let containsMarkdown: Bool
    }

    private func renderInline(_ text: String) -> InlineRenderResult {
        let chars = Array(text)
        let count = chars.count
        var html = String()
        var plain = String()
        var foundMarkdown = false
        var i = 0

        while i < count {
            let c = chars[i]

            // Backslash escape for Markdown punctuation
            if c == "\\" && i + 1 < count {
                let next = chars[i + 1]
                if "*_`[]()\\#~".contains(next) {
                    html.append(HTMLTokenizer.escapeHTMLText(String(next)))
                    plain.append(next)
                    i += 2
                    continue
                }
            }

            // Inline code: `code`
            if c == "`" {
                if let closeIdx = findClosingChar("`", in: chars, from: i + 1), closeIdx > i + 1 {
                    let codeContent = String(chars[(i + 1)..<closeIdx])
                    let escaped = HTMLTokenizer.escapeHTMLText(codeContent)
                    html.append(
                        "<code style=\"padding:1px 5px;background-color:\(codeBackgroundColor);border-radius:4px;font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,monospace;font-size:13px;\">\(escaped)</code>"
                    )
                    plain.append(codeContent)
                    foundMarkdown = true
                    i = closeIdx + 1
                    continue
                }
            }

            // Inline link: [label](url)
            if c == "[" {
                if let (label, rawURL, nextIdx) = parseInlineLink(chars, from: i) {
                    let inner = renderInline(label)
                    foundMarkdown = true
                    if HTMLSanitizer.isAllowedURL(rawURL, allowRasterData: false),
                       isNavigableLinkURL(rawURL) {
                        let escapedHref = HTMLTokenizer.escapeAttributeValue(rawURL)
                        html.append("<a href=\"\(escapedHref)\" style=\"color:\(linkColor);text-decoration:underline;\">\(inner.html)</a>")
                        plain.append("\(inner.plainText) (\(rawURL))")
                    } else {
                        // Unsafe link scheme (e.g. javascript:): render text only.
                        html.append(inner.html)
                        plain.append(inner.plainText)
                    }
                    i = nextIdx
                    continue
                }
            }

            // Bold: **text** or __text__
            if (c == "*" || c == "_") && i + 1 < count && chars[i + 1] == c {
                if let closeIdx = findClosingDouble(c, in: chars, from: i + 2), closeIdx > i + 2 {
                    let innerStr = String(chars[(i + 2)..<closeIdx])
                    // Don't match if whitespace immediately borders delimiters
                    if !innerStr.hasPrefix(" ") && !innerStr.hasSuffix(" ") {
                        let inner = renderInline(innerStr)
                        html.append("<strong style=\"font-weight:700;\">\(inner.html)</strong>")
                        plain.append(inner.plainText)
                        foundMarkdown = true
                        i = closeIdx + 2
                        continue
                    }
                }
            }

            // Italic: *text* or _text_ (for '_', require word boundary so snake_case_identifiers stay plain!)
            if c == "*" || c == "_" {
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                if !(c == "_" && prevIsWord),
                   let closeIdx = findClosingSingle(c, in: chars, from: i + 1),
                   closeIdx > i + 1 {
                    let nextIsWord = (closeIdx + 1 < count) && (chars[closeIdx + 1].isLetter || chars[closeIdx + 1].isNumber)
                    if !(c == "_" && nextIsWord) {
                        let innerStr = String(chars[(i + 1)..<closeIdx])
                        if !innerStr.hasPrefix(" ") && !innerStr.hasSuffix(" ") {
                            let inner = renderInline(innerStr)
                            html.append("<em>\(inner.html)</em>")
                            plain.append(inner.plainText)
                            foundMarkdown = true
                            i = closeIdx + 1
                            continue
                        }
                    }
                }
            }

            // Regular character
            html.append(HTMLTokenizer.escapeHTMLText(String(c)))
            plain.append(c)
            i += 1
        }

        return InlineRenderResult(html: html, plainText: plain, containsMarkdown: foundMarkdown)
    }

    // MARK: - Syntax Helpers

    private func normalizeLineEndings(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private func parseHeading(_ line: String) -> (level: Int, text: String)? {
        var level = 0
        var idx = line.startIndex
        while idx < line.endIndex && line[idx] == "#" && level < 6 {
            level += 1
            idx = line.index(after: idx)
        }
        guard level >= 1 && level <= 6, idx < line.endIndex, line[idx] == " " else {
            return nil
        }
        let text = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (level, text)
    }

    private func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3 else { return false }
        let first = stripped.first!
        guard first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private func isBlockquoteLine(_ line: String) -> Bool {
        let trimmed = line.drop(while: { $0 == " " })
        return trimmed.first == ">"
    }

    private func stripSingleQuotePrefix(_ line: String) -> String {
        var slice = line.drop(while: { $0 == " " })
        if slice.first == ">" {
            slice = slice.dropFirst()
            if slice.first == " " {
                slice = slice.dropFirst()
            }
        }
        return String(slice)
    }

    private func parseUnorderedListItem(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " })
        guard let first = trimmed.first, first == "-" || first == "*" || first == "+" else {
            return nil
        }
        let rest = trimmed.dropFirst()
        guard rest.first == " " else { return nil }
        let content = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        return content.isEmpty ? nil : content
    }

    private func parseOrderedListItem(_ line: String) -> (number: Int, text: String)? {
        let trimmed = line.drop(while: { $0 == " " })
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx].isNumber {
            idx = trimmed.index(after: idx)
        }
        guard idx > trimmed.startIndex,
              idx < trimmed.endIndex,
              trimmed[idx] == "." else {
            return nil
        }
        let numStr = String(trimmed[..<idx])
        guard let number = Int(numStr) else { return nil }
        let afterDot = trimmed.index(after: idx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else {
            return nil
        }
        let text = trimmed[trimmed.index(after: afterDot)...].trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (number, text)
    }

    private func findClosingChar(_ target: Character, in chars: [Character], from start: Int) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == target { return i }
            i += 1
        }
        return nil
    }

    private func findClosingDouble(_ marker: Character, in chars: [Character], from start: Int) -> Int? {
        var i = start
        while i + 1 < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == marker && chars[i + 1] == marker {
                return i
            }
            i += 1
        }
        return nil
    }

    private func findClosingSingle(_ marker: Character, in chars: [Character], from start: Int) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == marker {
                // Skip double markers when looking for a single marker
                if i + 1 < chars.count && chars[i + 1] == marker {
                    i += 2
                    continue
                }
                return i
            }
            i += 1
        }
        return nil
    }

    private func parseInlineLink(_ chars: [Character], from start: Int) -> (label: String, url: String, nextIndex: Int)? {
        // Expect '[' at start
        var i = start + 1
        var bracketDepth = 1
        while i < chars.count && bracketDepth > 0 {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == "[" { bracketDepth += 1 }
            else if chars[i] == "]" { bracketDepth -= 1 }
            if bracketDepth > 0 { i += 1 }
        }
        guard bracketDepth == 0, i + 1 < chars.count, chars[i + 1] == "(" else {
            return nil
        }
        let label = String(chars[(start + 1)..<i])
        var j = i + 2
        var parenDepth = 1
        while j < chars.count && parenDepth > 0 {
            if chars[j] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "(" { parenDepth += 1 }
            else if chars[j] == ")" { parenDepth -= 1 }
            if parenDepth > 0 { j += 1 }
        }
        guard parenDepth == 0 else { return nil }
        let url = String(chars[(i + 2)..<j]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }
        return (label, url, j + 1)
    }

    private func isNavigableLinkURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == "https" || scheme == "http" || scheme == "mailto" || scheme == "tel"
    }
}
