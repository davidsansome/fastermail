import Foundation

/// A parsed HTML attribute with lowercased name and entity-decoded value.
internal struct HTMLAttribute: Sendable, Equatable {
    var name: String
    var value: String?

    init(name: String, value: String?) {
        self.name = name.lowercased()
        self.value = value
    }
}

/// Token emitted by ``HTMLTokenizer``.
internal enum HTMLToken: Sendable, Equatable {
    case doctype(String)
    case comment(String)
    case text(String)
    case startTag(name: String, attributes: [HTMLAttribute], selfClosing: Bool)
    case endTag(name: String)
    /// Raw text / RCDATA element whose inner contents are captured verbatim until its matching end tag.
    case rawTextElement(name: String, attributes: [HTMLAttribute], content: String)
}

/// Pure-Swift, zero-dependency HTML5-aware tokenizer designed for defensive email HTML processing.
///
/// Properly handles:
/// - Quoted attribute values containing `>` or `/`
/// - Single-quoted, double-quoted, unquoted, and boolean attributes
/// - Raw-text / RCDATA elements (`script`, `style`, `iframe`, `xmp`, `noembed`, `noframes`, `noscript`, `textarea`, `title`)
/// - HTML character entity decoding (named, decimal, hexadecimal, with or without trailing `;`)
/// - Canonical safe re-serialization: ``serialize(_:)``'s output is read by WebKit as the tokens it was
///   given, whatever the input was. Whoever inspects tokens relies on that.
internal enum HTMLTokenizer {
    private static let rawTextElements: Set<String> = [
        "script", "style", "iframe", "xmp", "noembed", "noframes", "noscript", "textarea", "title"
    ]

    /// Foreign-content namespace roots where HTML raw-text rules do NOT apply (HTML5 §13.2.6.5).
    private static let foreignContentRoots: Set<String> = [
        "svg", "math"
    ]

    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    static func tokenize(_ html: String) -> [HTMLToken] {
        var tokens: [HTMLToken] = []
        let scalars = Array(html.unicodeScalars)
        let count = scalars.count
        var i = 0
        var foreignStack: [String] = []

        func slice(_ start: Int, _ end: Int) -> String {
            String(String.UnicodeScalarView(scalars[start..<end]))
        }

        func isASCIIWhitespace(_ s: UnicodeScalar) -> Bool {
            s == " " || s == "\t" || s == "\n" || s == "\r" || s == "\u{0C}"
        }

        func isASCIIAlpha(_ s: UnicodeScalar) -> Bool {
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z")
        }

        func isTagNameChar(_ s: UnicodeScalar) -> Bool {
            isASCIIAlpha(s) || (s >= "0" && s <= "9") || s == "-" || s == "_" || s == ":"
        }

        func isAttrNameChar(_ s: UnicodeScalar) -> Bool {
            !isASCIIWhitespace(s) && s != "=" && s != ">" && s != "/" && s != "<"
        }

        func matchASCIIPrefixCI(_ idx: Int, _ target: String) -> Bool {
            let targetScalars = Array(target.unicodeScalars)
            guard idx + targetScalars.count <= count else { return false }
            for offset in 0..<targetScalars.count {
                let a = scalars[idx + offset]
                let b = targetScalars[offset]
                let lowerA: UnicodeScalar = (a >= "A" && a <= "Z") ? UnicodeScalar(a.value + 32)! : a
                let lowerB: UnicodeScalar = (b >= "A" && b <= "Z") ? UnicodeScalar(b.value + 32)! : b
                if lowerA != lowerB { return false }
            }
            return true
        }

        var textStart = 0
        func flushText(upTo end: Int) {
            if end > textStart {
                tokens.append(.text(slice(textStart, end)))
            }
        }

        while i < count {
            if scalars[i] != "<" {
                i += 1
                continue
            }

            // Lookahead after '<'
            let next = i + 1
            if next >= count {
                i += 1
                continue
            }

            let nextScalar = scalars[next]

            // Comment or DOCTYPE or CDATA / bogus comment: <! ...
            if nextScalar == "!" {
                flushText(upTo: i)

                if matchASCIIPrefixCI(i, "<!--") {
                    let bodyStart = i + 4
                    // As HTML: `<!-->` and `<!--->` are whole comments, and `--!>` also ends one.
                    var bodyEnd = count
                    var end = count
                    if matchASCIIPrefixCI(bodyStart, ">") {
                        (bodyEnd, end) = (bodyStart, bodyStart + 1)
                    } else if matchASCIIPrefixCI(bodyStart, "->") {
                        (bodyEnd, end) = (bodyStart, bodyStart + 2)
                    } else {
                        var j = bodyStart
                        while j < count {
                            if matchASCIIPrefixCI(j, "-->") {
                                (bodyEnd, end) = (j, j + 3)
                                break
                            }
                            if matchASCIIPrefixCI(j, "--!>") {
                                (bodyEnd, end) = (j, j + 4)
                                break
                            }
                            j += 1
                        }
                    }
                    tokens.append(.comment(slice(bodyStart, bodyEnd)))
                    i = end
                    textStart = i
                    continue
                }

                if matchASCIIPrefixCI(i, "<!doctype") {
                    var j = i + 9
                    while j < count && scalars[j] != ">" {
                        j += 1
                    }
                    let endIdx = min(j + 1, count)
                    tokens.append(.doctype(slice(i, endIdx)))
                    i = endIdx
                    textStart = i
                    continue
                }

                // CDATA or other bogus comment: consume until '>'
                var j = i + 2
                while j < count && scalars[j] != ">" {
                    j += 1
                }
                let endIdx = min(j + 1, count)
                tokens.append(.comment(slice(i + 2, min(j, count))))
                i = endIdx
                textStart = i
                continue
            }

            // Processing instruction <? ... >
            if nextScalar == "?" {
                flushText(upTo: i)
                var j = i + 2
                while j < count && scalars[j] != ">" {
                    j += 1
                }
                let endIdx = min(j + 1, count)
                tokens.append(.comment(slice(i + 2, min(j, count))))
                i = endIdx
                textStart = i
                continue
            }

            // End tag </name...>
            if nextScalar == "/" {
                if next + 1 < count && isASCIIAlpha(scalars[next + 1]) {
                    flushText(upTo: i)
                    var j = next + 1
                    let nameStart = j
                    while j < count && isTagNameChar(scalars[j]) {
                        j += 1
                    }
                    let tagName = slice(nameStart, j).lowercased()
                    while j < count && scalars[j] != ">" {
                        j += 1
                    }
                    let endIdx = min(j + 1, count)
                    if foreignContentRoots.contains(tagName),
                       let idx = foreignStack.lastIndex(of: tagName) {
                        foreignStack.removeSubrange(idx...)
                    }
                    tokens.append(.endTag(name: tagName))
                    i = endIdx
                    textStart = i
                    continue
                } else {
                    // Bogus comment per HTML5
                    flushText(upTo: i)
                    var j = next + 1
                    while j < count && scalars[j] != ">" {
                        j += 1
                    }
                    let endIdx = min(j + 1, count)
                    tokens.append(.comment(slice(next + 1, min(j, count))))
                    i = endIdx
                    textStart = i
                    continue
                }
            }

            // Start tag <name ...>
            if isASCIIAlpha(nextScalar) {
                flushText(upTo: i)
                var j = next
                let nameStart = j
                while j < count && isTagNameChar(scalars[j]) {
                    j += 1
                }
                let tagName = slice(nameStart, j).lowercased()

                var attributes: [HTMLAttribute] = []
                var attributeNames: Set<String> = []
                var hasSlash = false

                // Parse attributes
                while j < count {
                    while j < count && isASCIIWhitespace(scalars[j]) {
                        j += 1
                    }
                    if j >= count { break }

                    if scalars[j] == ">" {
                        j += 1
                        break
                    }

                    if scalars[j] == "/" {
                        if j + 1 < count && scalars[j + 1] == ">" {
                            hasSlash = true
                            j += 2
                            break
                        }
                        j += 1
                        continue
                    }

                    // Unexpected '<' starts a new tag; recover safely without consuming it
                    if scalars[j] == "<" {
                        break
                    }

                    // Attribute name
                    let attrNameStart = j
                    while j < count && isAttrNameChar(scalars[j]) {
                        j += 1
                    }
                    if j == attrNameStart {
                        j += 1
                        continue
                    }
                    let attrName = slice(attrNameStart, j).lowercased()

                    while j < count && isASCIIWhitespace(scalars[j]) {
                        j += 1
                    }

                    var attrValue: String? = nil
                    if j < count && scalars[j] == "=" {
                        j += 1
                        while j < count && isASCIIWhitespace(scalars[j]) {
                            j += 1
                        }
                        if j < count {
                            if scalars[j] == "\"" || scalars[j] == "'" {
                                let quote = scalars[j]
                                j += 1
                                let valStart = j
                                while j < count && scalars[j] != quote {
                                    j += 1
                                }
                                let rawVal = slice(valStart, j)
                                attrValue = decodeHTMLEntities(rawVal)
                                if j < count && scalars[j] == quote {
                                    j += 1
                                }
                            } else {
                                let valStart = j
                                // A `/` here is part of the value, even before `>`.
                                while j < count && !isASCIIWhitespace(scalars[j]) && scalars[j] != ">" {
                                    j += 1
                                }
                                let rawVal = slice(valStart, j)
                                attrValue = decodeHTMLEntities(rawVal)
                            }
                        } else {
                            attrValue = ""
                        }
                    }

                    // HTML keeps the first of two attributes with one name.
                    if attributeNames.insert(attrName).inserted {
                        attributes.append(HTMLAttribute(name: attrName, value: attrValue))
                    }
                }

                // HTML ignores the `/` of `<div/>`: only void and foreign elements can close themselves.
                let isForeign = !foreignStack.isEmpty || foreignContentRoots.contains(tagName)
                let selfClosing = hasSlash && (isForeign || voidElements.contains(tagName))
                let startTag = HTMLToken.startTag(name: tagName, attributes: attributes, selfClosing: selfClosing)

                // Track foreign-content roots (<svg>, <math>). Inside foreign content, elements like
                // <style>, <title>, and <textarea> are parsed as normal markup, NOT HTML raw text.
                if foreignContentRoots.contains(tagName) && !selfClosing {
                    foreignStack.append(tagName)
                }

                // A raw text element (NOT inside foreign content): capture content until </tagName>.
                if !isForeign && rawTextElements.contains(tagName) {
                    let contentStart = j
                    var contentEnd = count
                    var end = count
                    var foundClose = false
                    let closeTagPrefix = "</" + tagName
                    let closeTagLen = closeTagPrefix.unicodeScalars.count

                    var k = j
                    while k < count {
                        if scalars[k] == "<" && matchASCIIPrefixCI(k, closeTagPrefix) {
                            let afterName = k + closeTagLen
                            if afterName >= count || isASCIIWhitespace(scalars[afterName]) || scalars[afterName] == ">" || scalars[afterName] == "/" {
                                var closeEnd = afterName
                                while closeEnd < count && scalars[closeEnd] != ">" {
                                    closeEnd += 1
                                }
                                (contentEnd, end) = (k, min(closeEnd + 1, count))
                                foundClose = true
                                break
                            }
                        }
                        k += 1
                    }

                    // XHTML-style `<title/>` with no end tag would swallow the whole message. All but a
                    // style sheet are dropped, so reading what follows as markup only inspects more.
                    if !foundClose && hasSlash && tagName != "style" {
                        (contentEnd, end) = (contentStart, j)
                    }
                    tokens.append(.rawTextElement(name: tagName, attributes: attributes, content: slice(contentStart, contentEnd)))
                    i = end
                    textStart = i
                    continue
                }

                tokens.append(startTag)
                i = j
                textStart = i
                continue
            }

            // Literal '<' in text
            i += 1
        }

        flushText(upTo: count)
        return tokens
    }

    static func serialize(_ tokens: [HTMLToken]) -> String {
        var out = String()
        out.reserveCapacity(tokens.count * 24)
        for token in tokens {
            switch token {
            case .doctype(let raw):
                out.append(raw)
                // One cut off by the end of the input would swallow whatever is put after it.
                if raw.unicodeScalars.last != ">" {
                    out.append(">")
                }
            case .comment(let body):
                out.append("<!--")
                out.append(body)
                out.append("-->")
            case .text(let text):
                // A `<` in text is literal, but dropping the tag or comment after it could make it one.
                out.append(text.replacingOccurrences(of: "<", with: "&lt;", options: .literal))
            case .startTag(let name, let attributes, let selfClosing):
                out.append("<")
                out.append(name)
                serializeAttributes(attributes, into: &out)
                if selfClosing && foreignContentRoots.contains(name) {
                    out.append(" />")
                } else {
                    out.append(">")
                }
            case .endTag(let name):
                out.append("</")
                out.append(name)
                out.append(">")
            case .rawTextElement(let name, let attributes, let content):
                out.append("<")
                out.append(name)
                serializeAttributes(attributes, into: &out)
                out.append(">")
                // Content that would close its own element goes.
                if content.range(of: "</" + name, options: [.caseInsensitive, .literal]) == nil {
                    out.append(content)
                }
                out.append("</")
                out.append(name)
                out.append(">")
            }
        }
        return out
    }

    private static func serializeAttributes(_ attributes: [HTMLAttribute], into out: inout String) {
        for attr in attributes {
            guard !attr.name.isEmpty else { continue }
            out.append(" ")
            out.append(attr.name)
            if let value = attr.value {
                out.append("=\"")
                out.append(escapeAttributeValue(value))
                out.append("\"")
            }
        }
    }

    static func escapeAttributeValue(_ value: String) -> String {
        var out = String()
        out.reserveCapacity(value.utf8.count)
        for ch in value.unicodeScalars {
            switch ch {
            case "&": out.append("&amp;")
            case "\"": out.append("&quot;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    static func escapeHTMLText(_ value: String) -> String {
        var out = String()
        out.reserveCapacity(value.utf8.count)
        for ch in value.unicodeScalars {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    /// Decodes HTML character references (named common entities + decimal/hex numeric references,
    /// including legacy semicolon-less numeric entities used in XSS bypasses like `&#106avascript:`).
    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let scalars = Array(input.unicodeScalars)
        let count = scalars.count
        var out = String()
        out.reserveCapacity(input.count)
        var i = 0

        while i < count {
            if scalars[i] != "&" {
                out.unicodeScalars.append(scalars[i])
                i += 1
                continue
            }

            if i + 1 < count && scalars[i + 1] == "#" {
                var j = i + 2
                var isHex = false
                if j < count && (scalars[j] == "x" || scalars[j] == "X") {
                    isHex = true
                    j += 1
                }
                let digitsStart = j
                while j < count {
                    let s = scalars[j]
                    let isDigit = isHex
                        ? ((s >= "0" && s <= "9") || (s >= "a" && s <= "f") || (s >= "A" && s <= "F"))
                        : (s >= "0" && s <= "9")
                    if !isDigit { break }
                    j += 1
                    // Cap digit count to prevent overflow on padded entities like &#0000000106;
                    if j - digitsStart > 16 { break }
                }
                if j > digitsStart {
                    let numStr = String(String.UnicodeScalarView(scalars[digitsStart..<j]))
                    let trimmed = numStr.drop(while: { $0 == "0" })
                    let parseStr = trimmed.isEmpty ? "0" : String(trimmed)
                    if let codePoint = UInt32(parseStr, radix: isHex ? 16 : 10),
                       let scalar = UnicodeScalar(codePoint) {
                        out.unicodeScalars.append(scalar)
                        if j < count && scalars[j] == ";" {
                            j += 1
                        }
                        i = j
                        continue
                    }
                }
            } else {
                // Named entity
                var j = i + 1
                while j < count && j - i <= 12 {
                    let s = scalars[j]
                    if (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") {
                        j += 1
                    } else {
                        break
                    }
                }
                if j > i + 1 {
                    let name = String(String.UnicodeScalarView(scalars[(i + 1)..<j]))
                    let hasSemi = j < count && scalars[j] == ";"
                    if let decoded = decodeNamedEntity(name, requireSemicolon: !hasSemi) {
                        out.append(decoded)
                        i = hasSemi ? j + 1 : j
                        continue
                    }
                }
            }

            out.unicodeScalars.append(scalars[i])
            i += 1
        }

        return out
    }

    private static func decodeNamedEntity(_ name: String, requireSemicolon: Bool) -> String? {
        switch name.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return requireSemicolon ? nil : "'"
        case "nbsp": return "\u{00A0}"
        case "colon": return requireSemicolon ? nil : ":"
        case "tab": return requireSemicolon ? nil : "\t"
        case "newline": return requireSemicolon ? nil : "\n"
        case "mdash": return requireSemicolon ? nil : "\u{2014}"
        case "ndash": return requireSemicolon ? nil : "\u{2013}"
        case "lsquo": return requireSemicolon ? nil : "\u{2018}"
        case "rsquo": return requireSemicolon ? nil : "\u{2019}"
        case "ldquo": return requireSemicolon ? nil : "\u{201C}"
        case "rdquo": return requireSemicolon ? nil : "\u{201D}"
        case "hellip": return requireSemicolon ? nil : "\u{2026}"
        case "bull": return requireSemicolon ? nil : "\u{2022}"
        case "middot": return requireSemicolon ? nil : "\u{00B7}"
        case "shy": return requireSemicolon ? nil : "\u{00AD}"
        case "zwnj": return requireSemicolon ? nil : "\u{200C}"
        case "zwj": return requireSemicolon ? nil : "\u{200D}"
        default: return nil
        }
    }
}
