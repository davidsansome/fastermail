import Foundation

/// RFC 2047 encoded-word decoder (`=?charset?B|Q?encoded-text?=`).
///
/// Handles:
/// - Base64 (`B`/`b`) and Q-encoding (`Q`/`q`, where `_` maps to space `0x20`).
/// - RFC 2231 language tags on charset (`=?UTF-8*en?Q?...?=`).
/// - RFC 2047 §6.2 whitespace folding between adjacent encoded-words.
/// - Reassembly of multi-byte characters split across consecutive encoded-words sharing a charset.
public enum RFC2047Decoder: Sendable {
    private enum WordEncoding {
        case base64
        case qEncoding
    }

    private enum Token {
        case literal(String)
        case encodedWord(charset: String, bytes: Data)
    }

    /// Decodes all valid RFC 2047 encoded-words within `input`, leaving malformed sequences intact.
    public static func decode(_ input: String) -> String {
        guard input.contains("=?") else { return input }

        let tokens = tokenize(input)
        guard tokens.contains(where: { if case .encodedWord = $0 { return true }; return false }) else {
            return input
        }

        // RFC 2047 §6.2: linear whitespace solely between two adjacent encoded-words is ignored.
        var filtered: [Token] = []
        filtered.reserveCapacity(tokens.count)
        for i in 0..<tokens.count {
            if case .literal(let text) = tokens[i],
               isLinearWhitespaceOnly(text),
               i > 0, i + 1 < tokens.count,
               case .encodedWord = tokens[i - 1],
               case .encodedWord = tokens[i + 1] {
                continue
            }
            filtered.append(tokens[i])
        }

        // Merge consecutive encoded-words sharing the same normalized charset before decoding
        // so multi-byte characters (e.g., UTF-8) split across adjacent words decode cleanly.
        var result = ""
        result.reserveCapacity(input.count)

        var idx = 0
        while idx < filtered.count {
            switch filtered[idx] {
            case .literal(let text):
                result.append(text)
                idx += 1

            case .encodedWord(let charset, let firstBytes):
                var combined = firstBytes
                var nextIdx = idx + 1
                while nextIdx < filtered.count,
                      case .encodedWord(let nextCharset, let nextBytes) = filtered[nextIdx],
                      nextCharset == charset {
                    combined.append(nextBytes)
                    nextIdx += 1
                }
                result.append(CharsetDecoder.decode(combined, charset: charset))
                idx = nextIdx
            }
        }

        return result
    }

    private static func tokenize(_ input: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(input)
        let count = chars.count
        var cursor = 0
        var literalStart = 0

        while cursor < count {
            if chars[cursor] == "=", cursor + 1 < count, chars[cursor + 1] == "?" {
                if let parsed = parseEncodedWord(chars: chars, from: cursor) {
                    if literalStart < cursor {
                        tokens.append(.literal(String(chars[literalStart..<cursor])))
                    }
                    tokens.append(.encodedWord(charset: parsed.charset, bytes: parsed.bytes))
                    cursor = parsed.nextIndex
                    literalStart = cursor
                    continue
                }
            }
            cursor += 1
        }

        if literalStart < count {
            tokens.append(.literal(String(chars[literalStart..<count])))
        }

        return tokens
    }

    private struct ParsedWord {
        let charset: String
        let bytes: Data
        let nextIndex: Int
    }

    private static func parseEncodedWord(chars: [Character], from start: Int) -> ParsedWord? {
        let count = chars.count
        // Minimum valid word is `=?a?q??=` (8 chars)
        guard start + 7 < count else { return nil }
        var i = start + 2

        // 1. Parse charset up to '?'
        let charsetStart = i
        while i < count && chars[i] != "?" {
            if isWhitespace(chars[i]) {
                return nil
            }
            i += 1
        }
        guard i > charsetStart, i + 2 < count, chars[i] == "?" else { return nil }
        let rawCharset = String(chars[charsetStart..<i])
        let normalizedCharset = CharsetDecoder.normalizeCharsetName(rawCharset)
        guard !normalizedCharset.isEmpty else { return nil }

        // 2. Parse encoding ('B'/'b' or 'Q'/'q') followed by '?'
        let encChar = chars[i + 1]
        guard chars[i + 2] == "?" else { return nil }
        let encoding: WordEncoding
        switch encChar {
        case "B", "b": encoding = .base64
        case "Q", "q": encoding = .qEncoding
        default: return nil
        }

        // 3. Parse encoded-text up to '?='
        i += 3
        let payloadStart = i
        while i + 1 < count {
            if chars[i] == "?" && chars[i + 1] == "=" {
                let payloadStr = String(chars[payloadStart..<i])
                let payloadData = Data(payloadStr.utf8)
                let decodedBytes: Data
                switch encoding {
                case .base64:
                    decodedBytes = ContentTransferDecoder.decodeBase64(
                        payloadData,
                        maxOutputBytes: payloadData.count + 4
                    ).data
                case .qEncoding:
                    decodedBytes = decodeQEncoding(payloadData)
                }
                return ParsedWord(
                    charset: normalizedCharset,
                    bytes: decodedBytes,
                    nextIndex: i + 2
                )
            }
            if chars[i] == "?" || isWhitespace(chars[i]) {
                return nil
            }
            i += 1
        }

        return nil
    }

    /// RFC 2047 §4.2 Q-encoding: `_` -> space (`0x20`), `=XX` -> hex byte.
    private static func decodeQEncoding(_ data: Data) -> Data {
        var output = Data()
        output.reserveCapacity(data.count)
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0
            while i < count {
                let b = bytes[i]
                if b == 0x5F { // '_'
                    output.append(0x20)
                    i += 1
                } else if b == 0x3D, // '='
                          i + 2 < count,
                          let hi = ContentTransferDecoder.hexNibble(bytes[i + 1]),
                          let lo = ContentTransferDecoder.hexNibble(bytes[i + 2]) {
                    output.append((hi << 4) | lo)
                    i += 3
                } else {
                    output.append(b)
                    i += 1
                }
            }
        }
        return output
    }

    private static func isWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\r" || ch == "\n"
    }

    private static func isLinearWhitespaceOnly(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy(isWhitespace)
    }
}
