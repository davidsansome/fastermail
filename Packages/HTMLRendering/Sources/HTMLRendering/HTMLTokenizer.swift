import Foundation

/// A parsed HTML attribute with lowercased name and entity-decoded value.
internal struct HTMLAttribute: Sendable, Equatable {
    var name: String
    var value: String?

    init(name: String, value: String?) {
        self.name = name.asciiFastLowercased()
        self.value = value
    }
}

// Byte-level tests for the render path. `String` compares whole characters, so a combining mark after
// a delimiter, or a U+0600 before one, hides it from `contains`, `hasPrefix`, `split`, `firstIndex`
// and even `range(of:)` with a regular expression, while WebKit still reads it. It's slow, too.
extension String {
    func hasBytePrefix(_ prefix: String) -> Bool {
        utf8.starts(with: prefix.utf8)
    }

    func hasByteSuffix(_ suffix: String) -> Bool {
        utf8.reversed().starts(with: suffix.utf8.reversed())
    }

    /// Whether `regex` matches anywhere, by code points.
    func hasMatch(of regex: NSRegularExpression) -> Bool {
        regex.firstMatch(in: self, range: NSRange(location: 0, length: utf16.count)) != nil
    }

    /// `lowercased()`, without the copy when there's nothing to change.
    func asciiFastLowercased() -> String {
        utf8.allSatisfy { $0 < 0x80 && !($0 >= 0x41 && $0 <= 0x5A) } ? self : lowercased()
    }

    var isAllASCII: Bool {
        utf8.allSatisfy { $0 < 0x80 }
    }

    /// Whether the UTF-8 bytes of `needle` (lowercase ASCII if `ignoringASCIICase`) occur.
    func containsBytes(_ needle: StaticString, ignoringASCIICase: Bool = false) -> Bool {
        needle.withUTF8Buffer { needle in
            var text = self
            return text.withUTF8 { bytes in
                guard let first = needle.first, bytes.count >= needle.count else { return false }
                func fold(_ byte: UInt8) -> UInt8 {
                    ignoringASCIICase && byte >= 0x41 && byte <= 0x5A ? byte + 32 : byte
                }
                for start in 0...(bytes.count - needle.count) where fold(bytes[start]) == first {
                    var offset = 1
                    while offset < needle.count && fold(bytes[start + offset]) == needle[offset] {
                        offset += 1
                    }
                    if offset == needle.count { return true }
                }
                return false
            }
        }
    }
}

/// The elements open around the current token. An end tag closes back to its nearest match; the count
/// per name spares looking for a match that isn't there, which hostile mail would make quadratic.
internal struct OpenElements<Value> {
    private var elements: [(name: String, value: Value)] = []
    private var counts: [String: Int] = [:]

    var isEmpty: Bool { elements.isEmpty }
    var innermost: Value? { elements.last?.value }

    mutating func open(_ name: String, _ value: Value) {
        elements.append((name, value))
        counts[name, default: 0] += 1
    }

    mutating func close(_ name: String) {
        guard counts[name, default: 0] > 0 else { return }
        while let element = elements.popLast() {
            counts[element.name, default: 0] -= 1
            if element.name == name { return }
        }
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

    /// The element a token opens. Whatever inspects or changes attributes goes by this and
    /// `withAttributes`, so that no kind of token that has them is forgotten.
    var element: (name: String, attributes: [HTMLAttribute])? {
        switch self {
        case .startTag(let name, let attributes, _), .rawTextElement(let name, let attributes, _): (name, attributes)
        case .doctype, .comment, .text, .endTag: nil
        }
    }

    func withAttributes(_ attributes: [HTMLAttribute]) -> HTMLToken {
        switch self {
        case .startTag(let name, _, let selfClosing):
            .startTag(name: name, attributes: attributes, selfClosing: selfClosing)
        case .rawTextElement(let name, _, let content):
            .rawTextElement(name: name, attributes: attributes, content: content)
        case .doctype, .comment, .text, .endTag: self
        }
    }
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

    /// Works on UTF-8 bytes: everything that delimits anything is ASCII, and no byte of a longer
    /// character equals an ASCII one.
    static func tokenize(_ html: String) -> [HTMLToken] {
        var tokens: [HTMLToken] = []
        let bytes = Array(html.utf8)
        let count = bytes.count
        var i = 0
        var foreignStack = OpenElements<Void>()
        // Raw-text elements found to have no end tag; looking again from further on can't find one.
        var unclosedRawText: Set<String> = []

        func slice(_ start: Int, _ end: Int) -> String {
            String(decoding: bytes[start..<end], as: UTF8.self)
        }

        func isASCIIWhitespace(_ b: UInt8) -> Bool {
            b == UInt8(ascii: " ") || b == UInt8(ascii: "\t") || b == UInt8(ascii: "\n") || b == UInt8(ascii: "\r") || b == 0x0C
        }

        func isASCIIAlpha(_ b: UInt8) -> Bool {
            (b | 0x20) >= UInt8(ascii: "a") && (b | 0x20) <= UInt8(ascii: "z")
        }

        func isTagNameChar(_ b: UInt8) -> Bool {
            isASCIIAlpha(b) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "-") || b == UInt8(ascii: "_") || b == UInt8(ascii: ":")
        }

        func isAttrNameChar(_ b: UInt8) -> Bool {
            !isASCIIWhitespace(b) && b != UInt8(ascii: "=") && b != UInt8(ascii: ">")
                && b != UInt8(ascii: "/") && b != UInt8(ascii: "<")
        }

        func lowerASCII(_ b: UInt8) -> UInt8 {
            b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") ? b + 32 : b
        }

        /// `target` is lowercase ASCII.
        func matchASCIIPrefixCI(_ idx: Int, _ target: some Collection<UInt8>) -> Bool {
            var at = idx
            for byte in target {
                guard at < count, lowerASCII(bytes[at]) == byte else { return false }
                at += 1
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
            if bytes[i] != UInt8(ascii: "<") {
                i += 1
                continue
            }

            // Lookahead after '<'
            let next = i + 1
            if next >= count {
                i += 1
                continue
            }

            let nextByte = bytes[next]

            // Comment or DOCTYPE or CDATA / bogus comment: <! ...
            if nextByte == UInt8(ascii: "!") {
                flushText(upTo: i)

                if matchASCIIPrefixCI(i, "<!--".utf8) {
                    let bodyStart = i + 4
                    // As HTML: `<!-->` and `<!--->` are whole comments, and `--!>` also ends one.
                    var bodyEnd = count
                    var end = count
                    if matchASCIIPrefixCI(bodyStart, ">".utf8) {
                        (bodyEnd, end) = (bodyStart, bodyStart + 1)
                    } else if matchASCIIPrefixCI(bodyStart, "->".utf8) {
                        (bodyEnd, end) = (bodyStart, bodyStart + 2)
                    } else {
                        var j = bodyStart
                        while j < count {
                            if matchASCIIPrefixCI(j, "-->".utf8) {
                                (bodyEnd, end) = (j, j + 3)
                                break
                            }
                            if matchASCIIPrefixCI(j, "--!>".utf8) {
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

                if matchASCIIPrefixCI(i, "<!doctype".utf8) {
                    var j = i + 9
                    while j < count && bytes[j] != UInt8(ascii: ">") {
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
                while j < count && bytes[j] != UInt8(ascii: ">") {
                    j += 1
                }
                let endIdx = min(j + 1, count)
                tokens.append(.comment(slice(i + 2, min(j, count))))
                i = endIdx
                textStart = i
                continue
            }

            // Processing instruction <? ... >
            if nextByte == UInt8(ascii: "?") {
                flushText(upTo: i)
                var j = i + 2
                while j < count && bytes[j] != UInt8(ascii: ">") {
                    j += 1
                }
                let endIdx = min(j + 1, count)
                tokens.append(.comment(slice(i + 2, min(j, count))))
                i = endIdx
                textStart = i
                continue
            }

            // End tag </name...>
            if nextByte == UInt8(ascii: "/") {
                if next + 1 < count && isASCIIAlpha(bytes[next + 1]) {
                    flushText(upTo: i)
                    var j = next + 1
                    let nameStart = j
                    while j < count && isTagNameChar(bytes[j]) {
                        j += 1
                    }
                    let tagName = slice(nameStart, j).asciiFastLowercased()
                    while j < count && bytes[j] != UInt8(ascii: ">") {
                        j += 1
                    }
                    let endIdx = min(j + 1, count)
                    if foreignContentRoots.contains(tagName) {
                        foreignStack.close(tagName)
                    }
                    tokens.append(.endTag(name: tagName))
                    i = endIdx
                    textStart = i
                    continue
                } else {
                    // Bogus comment per HTML5
                    flushText(upTo: i)
                    var j = next + 1
                    while j < count && bytes[j] != UInt8(ascii: ">") {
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
            if isASCIIAlpha(nextByte) {
                flushText(upTo: i)
                var j = next
                let nameStart = j
                while j < count && isTagNameChar(bytes[j]) {
                    j += 1
                }
                let tagName = slice(nameStart, j).asciiFastLowercased()

                var attributes: [HTMLAttribute] = []
                var attributeNames: Set<String> = []
                var hasSlash = false

                // Parse attributes
                while j < count {
                    while j < count && isASCIIWhitespace(bytes[j]) {
                        j += 1
                    }
                    if j >= count { break }

                    if bytes[j] == UInt8(ascii: ">") {
                        j += 1
                        break
                    }

                    if bytes[j] == UInt8(ascii: "/") {
                        if j + 1 < count && bytes[j + 1] == UInt8(ascii: ">") {
                            hasSlash = true
                            j += 2
                            break
                        }
                        j += 1
                        continue
                    }

                    // Unexpected '<' starts a new tag; recover safely without consuming it
                    if bytes[j] == UInt8(ascii: "<") {
                        break
                    }

                    // Attribute name
                    let attrNameStart = j
                    while j < count && isAttrNameChar(bytes[j]) {
                        j += 1
                    }
                    if j == attrNameStart {
                        j += 1
                        continue
                    }
                    let attrName = slice(attrNameStart, j).asciiFastLowercased()

                    while j < count && isASCIIWhitespace(bytes[j]) {
                        j += 1
                    }

                    var attrValue: String? = nil
                    if j < count && bytes[j] == UInt8(ascii: "=") {
                        j += 1
                        while j < count && isASCIIWhitespace(bytes[j]) {
                            j += 1
                        }
                        if j < count {
                            if bytes[j] == UInt8(ascii: "\"") || bytes[j] == UInt8(ascii: "'") {
                                let quote = bytes[j]
                                j += 1
                                let valStart = j
                                while j < count && bytes[j] != quote {
                                    j += 1
                                }
                                let rawVal = slice(valStart, j)
                                attrValue = decodeHTMLEntities(rawVal)
                                if j < count && bytes[j] == quote {
                                    j += 1
                                }
                            } else {
                                let valStart = j
                                // A `/` here is part of the value, even before `>`.
                                while j < count && !isASCIIWhitespace(bytes[j]) && bytes[j] != UInt8(ascii: ">") {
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
                    foreignStack.open(tagName, ())
                }

                // A raw text element (NOT inside foreign content): capture content until </tagName>.
                if !isForeign && rawTextElements.contains(tagName) {
                    let contentStart = j
                    var contentEnd = count
                    var end = count
                    var foundClose = false
                    let closeTagPrefix = Array(("</" + tagName).utf8)
                    let closeTagLen = closeTagPrefix.count

                    var k = unclosedRawText.contains(tagName) ? count : j
                    while k < count {
                        if bytes[k] == UInt8(ascii: "<") && matchASCIIPrefixCI(k, closeTagPrefix) {
                            let afterName = k + closeTagLen
                            if afterName >= count || isASCIIWhitespace(bytes[afterName]) || bytes[afterName] == UInt8(ascii: ">") || bytes[afterName] == UInt8(ascii: "/") {
                                var closeEnd = afterName
                                while closeEnd < count && bytes[closeEnd] != UInt8(ascii: ">") {
                                    closeEnd += 1
                                }
                                (contentEnd, end) = (k, min(closeEnd + 1, count))
                                foundClose = true
                                break
                            }
                        }
                        k += 1
                    }

                    if !foundClose {
                        unclosedRawText.insert(tagName)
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
                out.append(text.utf8.contains(UInt8(ascii: "<"))
                    ? text.replacingOccurrences(of: "<", with: "&lt;", options: .literal) : text)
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
                if !content.containsBytes("</")
                    || content.range(of: "</" + name, options: [.caseInsensitive, .literal]) == nil {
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
        escape(value) { byte in
            switch byte {
            case UInt8(ascii: "&"): "&amp;"
            case UInt8(ascii: "\""): "&quot;"
            case UInt8(ascii: "<"): "&lt;"
            case UInt8(ascii: ">"): "&gt;"
            default: nil
            }
        }
    }

    static func escapeHTMLText(_ value: String) -> String {
        escape(value) { byte in
            switch byte {
            case UInt8(ascii: "&"): "&amp;"
            case UInt8(ascii: "<"): "&lt;"
            case UInt8(ascii: ">"): "&gt;"
            case UInt8(ascii: "\""): "&quot;"
            case UInt8(ascii: "'"): "&#39;"
            default: nil
            }
        }
    }

    private static func escape(_ value: String, _ replacement: (UInt8) -> String?) -> String {
        guard value.utf8.contains(where: { replacement($0) != nil }) else { return value }
        var out: [UInt8] = []
        out.reserveCapacity(value.utf8.count + 16)
        for byte in value.utf8 {
            if let escaped = replacement(byte) {
                out.append(contentsOf: escaped.utf8)
            } else {
                out.append(byte)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Decodes HTML character references (named common entities + decimal/hex numeric references,
    /// including legacy semicolon-less numeric entities used in XSS bypasses like `&#106avascript:`).
    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.utf8.contains(UInt8(ascii: "&")) else { return input }
        let bytes = Array(input.utf8)
        let count = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(count)
        var i = 0

        func isDigit(_ b: UInt8) -> Bool {
            b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")
        }

        func isLetter(_ b: UInt8, upTo last: Character) -> Bool {
            (b | 0x20) >= UInt8(ascii: "a") && (b | 0x20) <= last.asciiValue!
        }

        let semicolon = UInt8(ascii: ";")

        while i < count {
            if bytes[i] != UInt8(ascii: "&") {
                out.append(bytes[i])
                i += 1
                continue
            }

            if i + 1 < count && bytes[i + 1] == UInt8(ascii: "#") {
                var j = i + 2
                var isHex = false
                if j < count && (bytes[j] | 0x20) == UInt8(ascii: "x") {
                    isHex = true
                    j += 1
                }
                let digitsStart = j
                while j < count {
                    if !(isDigit(bytes[j]) || (isHex && isLetter(bytes[j], upTo: "f"))) { break }
                    j += 1
                    // Cap digit count to prevent overflow on padded entities like &#0000000106;
                    if j - digitsStart > 16 { break }
                }
                if j > digitsStart {
                    let numStr = String(decoding: bytes[digitsStart..<j], as: UTF8.self)
                    let trimmed = numStr.drop(while: { $0 == "0" })
                    let parseStr = trimmed.isEmpty ? "0" : String(trimmed)
                    if let codePoint = UInt32(parseStr, radix: isHex ? 16 : 10),
                       let scalar = UnicodeScalar(codePoint) {
                        out.append(contentsOf: String(Character(scalar)).utf8)
                        if j < count && bytes[j] == semicolon {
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
                    if isDigit(bytes[j]) || isLetter(bytes[j], upTo: "z") {
                        j += 1
                    } else {
                        break
                    }
                }
                if j > i + 1 {
                    let name = String(decoding: bytes[(i + 1)..<j], as: UTF8.self)
                    let hasSemi = j < count && bytes[j] == semicolon
                    if let decoded = decodeNamedEntity(name, requireSemicolon: !hasSemi) {
                        out.append(contentsOf: decoded.utf8)
                        i = hasSemi ? j + 1 : j
                        continue
                    }
                }
            }

            out.append(bytes[i])
            i += 1
        }

        return String(decoding: out, as: UTF8.self)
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
