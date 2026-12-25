import Foundation

// The one reading of CSS, after CSS Syntax 3 §4.3. Everything that decides what CSS may stay goes by
// these tokens, so that no two steps can disagree about where a string, a comment or a URL ends.

struct CSSToken: Sendable {
    enum Kind: Sendable, Equatable {
        case whitespace, comment, string, badString, url, badURL
        case ident, function, atKeyword, hash, number
        /// `<!--` or `-->`.
        case htmlComment
        /// Any other single character, which is always ASCII.
        case delim(Unicode.Scalar)
    }

    let kind: Kind
    /// Where it is in the source, in UTF-8 bytes.
    let range: Range<Int>
    /// With escapes decoded: a string's or URL's content, or the name of an identifier, function (without
    /// its `(`) or at-keyword (without its `@`). Empty for the rest.
    var value = ""

    /// The name of a function or at-keyword, or an identifier, ASCII-lowercased.
    var name: String { value.asciiFastLowercased() }
}

enum CSSTokenizer {
    /// Linear, and without recursion.
    static func tokenize(_ css: String) -> [CSSToken] {
        var reader = Reader(Array(css.utf8))
        var tokens: [CSSToken] = []
        while reader.i < reader.bytes.count {
            tokens.append(reader.next())
        }
        return tokens
    }

    /// `css` with every escape decoded, wherever it is. Only for looking for what must not be there.
    static func decodingEscapes(_ css: String) -> String {
        guard css.utf8.contains(UInt8(ascii: "\\")) else { return css }
        var reader = Reader(Array(css.utf8))
        var out: [UInt8] = []
        while reader.i < reader.bytes.count {
            if reader.startsEscape(reader.i) {
                reader.consumeEscape(into: &out)
            } else {
                out.append(reader.bytes[reader.i])
                reader.i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// `css` with each `url()` that holds one address and nothing else replaced by what `replacement`
    /// returns for that address, or left as it is for nil.
    static func replacingURLs(in css: String, with replacement: (String) -> String?) -> String {
        let tokens = tokenize(css)
        let bytes = Array(css.utf8)
        var out: [UInt8] = []
        var copied = 0
        var i = 0
        while i < tokens.count {
            var address: String?
            var next = i + 1
            if tokens[i].kind == .url {
                address = tokens[i].value
            } else if tokens[i].kind == .function && tokens[i].name == "url" {
                next = tokens.end(ofBlockAt: i)
                let arguments = tokens[(i + 1)..<next].filter { $0.kind != .whitespace }
                if arguments.count == 2 && arguments[0].kind == .string && arguments[1].kind == .delim(")") {
                    address = arguments[0].value
                }
            }
            if let replaced = address.flatMap(replacement) {
                out.append(contentsOf: bytes[copied..<tokens[i].range.lowerBound])
                out.append(contentsOf: replaced.utf8)
                copied = tokens[next - 1].range.upperBound
            }
            i = next
        }
        guard copied > 0 else { return css }
        out.append(contentsOf: bytes[copied...])
        return String(decoding: out, as: UTF8.self)
    }

    private struct Reader {
        let bytes: [UInt8]
        var i = 0

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        func byte(_ at: Int) -> UInt8? {
            at < bytes.count ? bytes[at] : nil
        }

        // §3.3 turns `\r`, `\f` and `\r\n` into newlines; positions must stay, so they count as such.
        static func isNewline(_ b: UInt8?) -> Bool {
            b == 0x0A || b == 0x0C || b == 0x0D
        }

        static func isWhitespace(_ b: UInt8?) -> Bool {
            b == 0x20 || b == 0x09 || isNewline(b)
        }

        static func isDigit(_ b: UInt8?) -> Bool {
            guard let b else { return false }
            return b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")
        }

        // NUL is read as U+FFFD, which like all else outside ASCII can be part of a name.
        static func isNameStart(_ b: UInt8?) -> Bool {
            guard let b else { return false }
            return b >= 0x80 || b == 0 || b == UInt8(ascii: "_")
                || ((b | 0x20) >= UInt8(ascii: "a") && (b | 0x20) <= UInt8(ascii: "z"))
        }

        static func isName(_ b: UInt8?) -> Bool {
            isNameStart(b) || isDigit(b) || b == UInt8(ascii: "-")
        }

        func startsEscape(_ at: Int) -> Bool {
            byte(at) == UInt8(ascii: "\\") && !Self.isNewline(byte(at + 1))
        }

        func startsIdent(_ at: Int) -> Bool {
            if byte(at) == UInt8(ascii: "-") {
                return Self.isNameStart(byte(at + 1)) || byte(at + 1) == UInt8(ascii: "-") || startsEscape(at + 1)
            }
            return Self.isNameStart(byte(at)) || startsEscape(at)
        }

        func startsNumber(_ at: Int) -> Bool {
            var j = at
            if byte(j) == UInt8(ascii: "+") || byte(j) == UInt8(ascii: "-") { j += 1 }
            if byte(j) == UInt8(ascii: ".") { j += 1 }
            return Self.isDigit(byte(j))
        }

        mutating func skipNewline() {
            i += byte(i) == 0x0D && byte(i + 1) == 0x0A ? 2 : 1
        }

        mutating func skipWhitespace() {
            while Self.isWhitespace(byte(i)) { i += 1 }
        }

        /// §4.3.7, from the backslash.
        mutating func consumeEscape(into out: inout [UInt8]) {
            i += 1
            var value: UInt32 = 0
            var digits = 0
            while digits < 6, let b = byte(i), let digit = Unicode.Scalar(b).properties.isASCIIHexDigit ? Character(Unicode.Scalar(b)).hexDigitValue : nil {
                value = value * 16 + UInt32(digit)
                digits += 1
                i += 1
            }
            if digits > 0 {
                if Self.isWhitespace(byte(i)) { skipNewline() }
                let scalar = value == 0 ? nil : Unicode.Scalar(value)
                UTF8.encode(scalar ?? "\u{FFFD}") { out.append($0) }
            } else if i < bytes.count {
                repeat {
                    out.append(bytes[i])
                    i += 1
                } while i < bytes.count && bytes[i] & 0xC0 == 0x80
            } else {
                out.append(contentsOf: "\u{FFFD}".utf8)
            }
        }

        mutating func appendRaw(to out: inout [UInt8]) {
            if bytes[i] == 0 {
                out.append(contentsOf: "\u{FFFD}".utf8)
            } else {
                out.append(bytes[i])
            }
            i += 1
        }

        mutating func consumeName() -> String {
            // Nearly every name is written plainly, and can be taken as it stands.
            let start = i
            while i < bytes.count && bytes[i] != 0 && Self.isName(bytes[i]) { i += 1 }
            if i == bytes.count || (bytes[i] != 0 && !startsEscape(i)) {
                return String(decoding: bytes[start..<i], as: UTF8.self)
            }
            var out = Array(bytes[start..<i])
            while i < bytes.count {
                if Self.isName(bytes[i]) {
                    appendRaw(to: &out)
                } else if startsEscape(i) {
                    consumeEscape(into: &out)
                } else {
                    break
                }
            }
            return String(decoding: out, as: UTF8.self)
        }

        mutating func next() -> CSSToken {
            let start = i
            let b = bytes[i]
            func token(_ kind: CSSToken.Kind, _ value: String = "") -> CSSToken {
                CSSToken(kind: kind, range: start..<i, value: value)
            }

            if b == UInt8(ascii: "/") && byte(i + 1) == UInt8(ascii: "*") {
                i += 2
                while i < bytes.count && !(bytes[i] == UInt8(ascii: "*") && byte(i + 1) == UInt8(ascii: "/")) {
                    i += 1
                }
                i = min(i + 2, bytes.count)
                return token(.comment)
            }
            if Self.isWhitespace(b) {
                skipWhitespace()
                return token(.whitespace)
            }
            if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") {
                var out: [UInt8] = []
                i += 1
                while i < bytes.count && bytes[i] != b {
                    if Self.isNewline(bytes[i]) {
                        // The newline is not part of it.
                        return token(.badString)
                    }
                    if bytes[i] == UInt8(ascii: "\\") {
                        if i + 1 == bytes.count {
                            i += 1
                        } else if Self.isNewline(bytes[i + 1]) {
                            i += 1
                            skipNewline()
                        } else {
                            consumeEscape(into: &out)
                        }
                    } else {
                        appendRaw(to: &out)
                    }
                }
                i = min(i + 1, bytes.count)
                return token(.string, String(decoding: out, as: UTF8.self))
            }
            if startsNumber(i) {
                i += 1
                while Self.isDigit(byte(i)) || (byte(i) == UInt8(ascii: ".") && Self.isDigit(byte(i + 1))) { i += 1 }
                if (byte(i) == UInt8(ascii: "e") || byte(i) == UInt8(ascii: "E"))
                    && (Self.isDigit(byte(i + 1))
                        || ((byte(i + 1) == UInt8(ascii: "+") || byte(i + 1) == UInt8(ascii: "-")) && Self.isDigit(byte(i + 2)))) {
                    i += 2
                    while Self.isDigit(byte(i)) { i += 1 }
                }
                if startsIdent(i) {
                    _ = consumeName()
                } else if byte(i) == UInt8(ascii: "%") {
                    i += 1
                }
                return token(.number)
            }
            // The first byte is looked at first: this is asked of nearly every token.
            if (b == UInt8(ascii: "-") && byte(i + 1) == b && byte(i + 2) == UInt8(ascii: ">"))
                || (b == UInt8(ascii: "<") && bytes[i...].starts(with: "<!--".utf8)) {
                i += b == UInt8(ascii: "-") ? 3 : 4
                return token(.htmlComment)
            }
            if startsIdent(i) {
                return identLike(from: start)
            }
            if b == UInt8(ascii: "#") && (Self.isName(byte(i + 1)) || startsEscape(i + 1)) {
                i += 1
                _ = consumeName()
                return token(.hash)
            }
            if b == UInt8(ascii: "@") && startsIdent(i + 1) {
                i += 1
                let name = consumeName()
                return token(.atKeyword, name)
            }
            i += 1
            return token(.delim(Unicode.Scalar(b)))
        }

        /// §4.3.4 and §4.3.6.
        mutating func identLike(from start: Int) -> CSSToken {
            let name = consumeName()
            guard byte(i) == UInt8(ascii: "(") else {
                return CSSToken(kind: .ident, range: start..<i, value: name)
            }
            i += 1
            let function = CSSToken(kind: .function, range: start..<i, value: name)
            guard name.utf8.count == 3, name.asciiFastLowercased() == "url" else { return function }
            var argument = i
            while Self.isWhitespace(byte(argument)) { argument += 1 }
            // With a quote it's an ordinary function holding a string.
            if byte(argument) == UInt8(ascii: "\"") || byte(argument) == UInt8(ascii: "'") { return function }

            i = argument
            var out: [UInt8] = []
            func url() -> CSSToken {
                CSSToken(kind: .url, range: start..<i, value: String(decoding: out, as: UTF8.self))
            }
            while i < bytes.count {
                let b = bytes[i]
                if b == UInt8(ascii: ")") {
                    i += 1
                    return url()
                }
                if Self.isWhitespace(b) {
                    skipWhitespace()
                    if i == bytes.count { return url() }
                    if bytes[i] == UInt8(ascii: ")") {
                        i += 1
                        return url()
                    }
                    break
                }
                if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") || b == UInt8(ascii: "(")
                    || (b > 0 && b <= 8) || b == 0x0B || (b >= 0x0E && b <= 0x1F) || b == 0x7F {
                    break
                }
                if b == UInt8(ascii: "\\") {
                    guard startsEscape(i) else { break }
                    consumeEscape(into: &out)
                } else {
                    appendRaw(to: &out)
                }
            }
            if i == bytes.count { return url() }
            // §4.3.14: the rest of a bad URL runs to the next `)` that isn't escaped.
            var discarded: [UInt8] = []
            while i < bytes.count && bytes[i] != UInt8(ascii: ")") {
                if startsEscape(i) {
                    consumeEscape(into: &discarded)
                } else {
                    i += 1
                }
            }
            i = min(i + 1, bytes.count)
            return CSSToken(kind: .badURL, range: start..<i)
        }
    }
}

extension Array where Element == CSSToken {
    /// The index after the `)`, `]` or `}` closing what `self[open]` opens, or `count`.
    func end(ofBlockAt open: Int) -> Int {
        var closers: [Unicode.Scalar] = []
        for index in open..<count {
            switch self[index].kind {
            case .function, .delim("("): closers.append(")")
            case .delim("["): closers.append("]")
            case .delim("{"): closers.append("}")
            case .delim(let c) where c == closers.last:
                closers.removeLast()
                if closers.isEmpty { return index + 1 }
            default: break
            }
        }
        return count
    }

    /// The runs of `range` between the `separators` that aren't inside a block, each with its separator's
    /// index (`nil` for the last).
    func split(_ range: Range<Int>, at separators: (CSSToken) -> Bool) -> [(tokens: Range<Int>, separator: Int?)] {
        var parts: [(Range<Int>, Int?)] = []
        var closers: [Unicode.Scalar] = []
        var start = range.lowerBound
        for index in range {
            let token = self[index]
            if closers.isEmpty && separators(token) {
                parts.append((start..<index, index))
                start = index + 1
                continue
            }
            switch token.kind {
            case .function, .delim("("): closers.append(")")
            case .delim("["): closers.append("]")
            case .delim("{"): closers.append("}")
            case .delim(let c) where c == closers.last: closers.removeLast()
            default: break
            }
        }
        parts.append((start..<range.upperBound, nil))
        return parts
    }
}
