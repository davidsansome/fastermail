import Foundation

/// Splits RFC 5322 / MIME header blocks from bodies, unfolds folded headers,
/// and parses structured `Content-Type` / `Content-Disposition` headers with RFC 2231 support.
public enum HeaderParser: Sendable {
    public struct SplitResult: Sendable {
        public let headerData: Data
        public let bodyData: Data
        public let hasHeaderBodySeparator: Bool
    }

    public struct ParseHeadersResult: Sendable {
        public let headers: MIMEHeaders
        public let wasTruncated: Bool
        public let warning: MIMEParserError?
    }

    /// Splits a raw RFC 5322 / MIME entity into its header block and body bytes
    /// at the first empty line (`\r\n\r\n`, `\n\n`, `\r\n\n`, or `\n\r\n`).
    public static func splitHeaderAndBody(_ data: Data) -> SplitResult {
        guard !data.isEmpty else {
            return SplitResult(headerData: Data(), bodyData: Data(), hasHeaderBodySeparator: false)
        }

        var splitHeaderEnd: Int?
        var splitBodyStart: Int?

        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count

            // Leading blank line means empty headers, everything after is body.
            if bytes[0] == 0x0A {
                splitHeaderEnd = 0
                splitBodyStart = 1
                return
            }
            if count >= 2 && bytes[0] == 0x0D && bytes[1] == 0x0A {
                splitHeaderEnd = 0
                splitBodyStart = 2
                return
            }

            var i = 0
            while i < count {
                if bytes[i] == 0x0A { // '\n'
                    if i + 1 < count && bytes[i + 1] == 0x0A {
                        // \n\n
                        splitHeaderEnd = i
                        splitBodyStart = i + 2
                        return
                    }
                    if i + 2 < count && bytes[i + 1] == 0x0D && bytes[i + 2] == 0x0A {
                        // \n\r\n
                        splitHeaderEnd = i
                        splitBodyStart = i + 3
                        return
                    }
                } else if bytes[i] == 0x0D && i + 1 < count && bytes[i + 1] == 0x0A {
                    // \r\n
                    if i + 3 < count && bytes[i + 2] == 0x0D && bytes[i + 3] == 0x0A {
                        // \r\n\r\n
                        splitHeaderEnd = i
                        splitBodyStart = i + 4
                        return
                    }
                    if i + 2 < count && bytes[i + 2] == 0x0A {
                        // \r\n\n
                        splitHeaderEnd = i
                        splitBodyStart = i + 3
                        return
                    }
                    i += 2
                    continue
                }
                i += 1
            }
        }

        if let hEnd = splitHeaderEnd, let bStart = splitBodyStart {
            let startIdx = data.startIndex
            // Zero-copy Data slices share the underlying message buffer across MIME nesting levels.
            let headerSlice = data[startIdx..<(startIdx + hEnd)]
            let bodySlice = data[(startIdx + bStart)..<data.endIndex]
            return SplitResult(
                headerData: headerSlice,
                bodyData: bodySlice,
                hasHeaderBodySeparator: true
            )
        }

        // No empty line found: inspect whether the data looks like headers-only or raw body text.
        if looksLikeHeadersOnly(data) {
            return SplitResult(headerData: data, bodyData: Data(), hasHeaderBodySeparator: false)
        } else {
            return SplitResult(headerData: Data(), bodyData: data, hasHeaderBodySeparator: false)
        }
    }

    /// Parses and unfolds headers from raw header bytes, enforcing size and count limits.
    public static func parseHeaders(
        from rawHeaderData: Data,
        maxHeaderBytes: Int = 1_048_576,
        maxHeaderCount: Int = 2_000
    ) -> ParseHeadersResult {
        guard !rawHeaderData.isEmpty else {
            return ParseHeadersResult(headers: MIMEHeaders(), wasTruncated: false, warning: nil)
        }

        var warning: MIMEParserError?
        var truncated = false
        let slice: Data
        if rawHeaderData.count > maxHeaderBytes {
            let candidate = rawHeaderData.prefix(maxHeaderBytes)
            // Back up to the last LF when truncating so we don't split a multi-byte UTF-8 sequence in half.
            if let lastLF = candidate.lastIndex(of: 0x0A) {
                slice = candidate[..<lastLF]
            } else {
                slice = candidate
            }
            truncated = true
            warning = .headerTooLarge(limit: maxHeaderBytes)
        } else {
            slice = rawHeaderData
        }

        // Split lines on raw bytes first, then decode each line individually as strict UTF-8
        // with a per-line Windows-1252 fallback so one legacy 8-bit header never corrupts UTF-8 headers.
        let lines = splitRawHeaderLines(slice)

        var unfoldedLines: [String] = []
        unfoldedLines.reserveCapacity(min(lines.count, maxHeaderCount))

        for line in lines {
            if line.isEmpty { continue }
            if let first = line.first, first == " " || first == "\t" {
                // RFC 5322 §2.2.3: folding removes only the CRLF/LF before WSP, keeping the WSP.
                if !unfoldedLines.isEmpty {
                    unfoldedLines[unfoldedLines.count - 1].append(line)
                }
            } else {
                if unfoldedLines.count >= maxHeaderCount {
                    truncated = true
                    if warning == nil {
                        warning = .tooManyHeaders(limit: maxHeaderCount)
                    }
                    break
                }
                unfoldedLines.append(line)
            }
        }

        var headers: [MIMEHeader] = []
        headers.reserveCapacity(unfoldedLines.count)

        for line in unfoldedLines {
            guard let colonIdx = line.firstIndex(of: ":") else {
                continue
            }
            let name = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, isValidHeaderFieldName(name) else {
                continue
            }
            let valueStart = line.index(after: colonIdx)
            let value = String(line[valueStart...]).trimmingCharacters(in: .whitespaces)
            headers.append(MIMEHeader(name: name, value: value))
        }

        return ParseHeadersResult(
            headers: MIMEHeaders(headers),
            wasTruncated: truncated,
            warning: warning
        )
    }

    /// Parses a `Content-Type` header value (with RFC 2231 & RFC 2047 parameter decoding).
    public static func parseContentType(_ raw: String?, default defaultType: ContentType = .textPlainASCII) -> ContentType {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return defaultType
        }

        let cleaned = stripComments(raw)
        let segments = splitSemicolonSeparated(cleaned)
        guard let firstSegment = segments.first else {
            return defaultType
        }

        let mediaType = firstSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = mediaType.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return defaultType
        }

        let type = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let subtype = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !type.isEmpty, !subtype.isEmpty else {
            return defaultType
        }

        let parameters = parseParameters(Array(segments.dropFirst()))
        return ContentType(type: type, subtype: subtype, parameters: parameters)
    }

    /// Parses a `Content-Disposition` header value (with RFC 2231 & RFC 2047 parameter decoding).
    public static func parseContentDisposition(_ raw: String?) -> ContentDisposition? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let cleaned = stripComments(raw)
        let segments = splitSemicolonSeparated(cleaned)
        guard let firstSegment = segments.first else { return nil }

        let dispType = firstSegment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !dispType.isEmpty else { return nil }

        let parameters = parseParameters(Array(segments.dropFirst()))
        return ContentDisposition(dispositionType: dispType, parameters: parameters)
    }

    // MARK: - RFC 2231 & Parameter Parsing

    /// Parses semicolon-separated header parameters, supporting RFC 2231 continuations (`name*0`, `name*1`),
    /// RFC 2231 extended encoding (`name*=UTF-8'en'...`, `name*0*=UTF-8''...`), and legacy RFC 2047 inside values.
    static func parseParameters(_ segments: [String]) -> [String: String] {
        var plainParams: [String: String] = [:]
        var extendedSingle: [String: String] = [:]

        // Continuations: baseName -> [sectionIndex: (value, isEncoded)]
        var continuations: [String: [(index: Int, value: String, isEncoded: Bool)]] = [:]

        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let eqIdx = trimmed.firstIndex(of: "=") else { continue }

            let rawKey = String(trimmed[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !rawKey.isEmpty else { continue }

            let rawVal = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let unquoted = unquoteParameterValue(rawVal)

            if let starIdx = rawKey.firstIndex(of: "*") {
                let baseName = String(rawKey[..<starIdx])
                let suffix = String(rawKey[rawKey.index(after: starIdx)...])
                guard !baseName.isEmpty else { continue }

                if suffix.isEmpty {
                    // Single extended parameter: `filename*=UTF-8'en'hello%20world.pdf`
                    extendedSingle[baseName] = decodeRFC2231Value(unquoted)
                } else {
                    // Continuation parameter: `filename*0=...` or `filename*0*=...`
                    let isEncoded = suffix.hasSuffix("*")
                    let indexStr = isEncoded ? String(suffix.dropLast()) : suffix
                    if let sectionIndex = Int(indexStr), sectionIndex >= 0 {
                        continuations[baseName, default: []].append((sectionIndex, unquoted, isEncoded))
                    } else {
                        // Unrecognized star suffix; preserve gracefully without RFC 2047 decoding structural params.
                        if baseName == "boundary" || baseName == "charset" {
                            plainParams[rawKey] = unquoted
                        } else {
                            plainParams[rawKey] = RFC2047Decoder.decode(unquoted)
                        }
                    }
                }
            } else {
                // Never RFC 2047-decode structural delimiters (`boundary`, `charset`);
                // decode legacy RFC 2047 encoded-words on human-facing parameters like `filename`/`name`.
                if rawKey == "boundary" || rawKey == "charset" {
                    plainParams[rawKey] = unquoted
                } else {
                    plainParams[rawKey] = RFC2047Decoder.decode(unquoted)
                }
            }
        }

        // Assemble RFC 2231 continuations.
        var assembledContinuations: [String: String] = [:]
        for (baseName, sections) in continuations {
            let sorted = sections.sorted { $0.index < $1.index }
            guard let first = sorted.first else { continue }

            if first.isEncoded {
                // First section carries `charset'lang'encoded-text`; subsequent `*N*` sections are percent-encoded
                // under the same charset, while plain `*N` sections are literal ASCII/UTF-8 bytes.
                let (charset, firstText) = splitRFC2231Prefix(first.value)
                var combinedBytes = percentDecodeToBytes(firstText)
                for section in sorted.dropFirst() {
                    if section.isEncoded {
                        combinedBytes.append(percentDecodeToBytes(section.value))
                    } else {
                        combinedBytes.append(Data(section.value.utf8))
                    }
                }
                assembledContinuations[baseName] = CharsetDecoder.decode(combinedBytes, charset: charset)
            } else {
                let joined = sorted.map(\.value).joined()
                if baseName == "boundary" || baseName == "charset" {
                    assembledContinuations[baseName] = joined
                } else {
                    assembledContinuations[baseName] = RFC2047Decoder.decode(joined)
                }
            }
        }

        // Merge with RFC 2231 precedence: extendedSingle > continuations > plain.
        var result = plainParams
        for (k, v) in assembledContinuations {
            result[k] = v
        }
        for (k, v) in extendedSingle {
            result[k] = v
        }
        return result
    }

    /// Decodes an RFC 2231 `charset'language'percent-encoded-value` string.
    static func decodeRFC2231Value(_ raw: String) -> String {
        let (charset, payload) = splitRFC2231Prefix(raw)
        let bytes = percentDecodeToBytes(payload)
        return CharsetDecoder.decode(bytes, charset: charset)
    }

    private static func splitRFC2231Prefix(_ raw: String) -> (charset: String?, payload: String) {
        guard let firstQuote = raw.firstIndex(of: "'") else {
            return (nil, raw)
        }
        let afterFirst = raw.index(after: firstQuote)
        guard let secondQuote = raw[afterFirst...].firstIndex(of: "'") else {
            return (nil, raw)
        }
        let charset = String(raw[..<firstQuote])
        let payload = String(raw[raw.index(after: secondQuote)...])
        return (charset.isEmpty ? nil : charset, payload)
    }

    private static func percentDecodeToBytes(_ text: String) -> Data {
        let utf8 = Array(text.utf8)
        var out = Data()
        out.reserveCapacity(utf8.count)
        var i = 0
        while i < utf8.count {
            if utf8[i] == 0x25, // '%'
               i + 2 < utf8.count,
               let hi = ContentTransferDecoder.hexNibble(utf8[i + 1]),
               let lo = ContentTransferDecoder.hexNibble(utf8[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(utf8[i])
                i += 1
            }
        }
        return out
    }

    static func unquoteParameterValue(_ value: String) -> String {
        guard value.count >= 2, value.first == "\"", value.last == "\"" else {
            return value
        }
        let inner = value.dropFirst().dropLast()
        var result = ""
        result.reserveCapacity(inner.count)
        var escaped = false
        for ch in inner {
            if escaped {
                result.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        if escaped {
            result.append("\\")
        }
        return result
    }

    /// Strips RFC 5322 nested `(comments)` outside quoted strings.
    static func stripComments(_ input: String) -> String {
        guard input.contains("(") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        var inQuotes = false
        var escaped = false
        var commentDepth = 0

        for ch in input {
            if escaped {
                if commentDepth == 0 {
                    output.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" && (inQuotes || commentDepth > 0) {
                if commentDepth == 0 {
                    output.append(ch)
                }
                escaped = true
                continue
            }
            if commentDepth == 0 && ch == "\"" {
                inQuotes.toggle()
                output.append(ch)
                continue
            }
            if !inQuotes {
                if ch == "(" {
                    commentDepth += 1
                    continue
                } else if ch == ")" && commentDepth > 0 {
                    commentDepth -= 1
                    output.append(" ")
                    continue
                }
            }
            if commentDepth == 0 {
                output.append(ch)
            }
        }
        return output
    }

    /// Splits a string on `;` delimiters that occur outside quoted strings.
    static func splitSemicolonSeparated(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == ";" && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func splitRawHeaderLines(_ data: Data) -> [String] {
        var lines: [String] = []
        var ranges: [Range<Int>] = []

        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var lineStart = 0
            var i = 0

            while i < count {
                if bytes[i] == 0x0A { // \n
                    ranges.append(lineStart..<i)
                    i += 1
                    lineStart = i
                } else if bytes[i] == 0x0D { // \r or \r\n
                    ranges.append(lineStart..<i)
                    if i + 1 < count && bytes[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                    lineStart = i
                } else {
                    i += 1
                }
            }
            if lineStart < count {
                ranges.append(lineStart..<count)
            }
        }

        lines.reserveCapacity(ranges.count)
        let base = data.startIndex
        for range in ranges {
            let lineSlice = data[(base + range.lowerBound)..<(base + range.upperBound)]
            let decoded = String(data: lineSlice, encoding: .utf8)
                ?? CharsetDecoder.decode(lineSlice, charset: "windows-1252")
            lines.append(decoded)
        }
        return lines
    }

    private static func isValidHeaderFieldName(_ name: String) -> Bool {
        // RFC 5322 §3.6.8: printable US-ASCII 33...126 excluding ':' (58)
        for byte in name.utf8 {
            if byte < 33 || byte > 126 || byte == 58 {
                return false
            }
        }
        return true
    }

    private static func looksLikeHeadersOnly(_ data: Data) -> Bool {
        // Check first line up to LF/CR for a valid `Field-Name:` prefix.
        let prefix = data.prefix(256)
        guard let lineEnd = prefix.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else {
            return hasHeaderColon(prefix)
        }
        return hasHeaderColon(prefix[..<lineEnd])
    }

    private static func hasHeaderColon(_ line: Data) -> Bool {
        guard let colon = line.firstIndex(of: 0x3A), colon > line.startIndex else {
            return false
        }
        for byte in line[..<colon] {
            if byte < 33 || byte > 126 || byte == 58 {
                return false
            }
        }
        return true
    }
}
