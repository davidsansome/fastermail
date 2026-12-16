import Foundation

/// Defense-in-depth HTML sanitizer for untrusted email bodies.
///
/// Strips dangerous elements (`<script>`, `<iframe>`, `<object>`, `<embed>`, `<applet>`,
/// `<form>`, `<base>`, `<meta http-equiv="refresh">`, `<link>`), inline `on*` event handlers,
/// `<a ping>`, dangerous URL schemes (`javascript:`, `vbscript:`, `data:text/html`, etc.),
/// and CSS `@import` / `expression()` / dangerous `url()` constructs.
///
/// Always prepends a strict `<meta http-equiv="Content-Security-Policy" ...>` tag as the
/// very first element inside `<head>`.
public struct HTMLSanitizer: Sendable, Equatable {
    /// Allowed image proxy origin included in the CSP `img-src` directive
    /// (for example `"https://proxy.fastermail.app"` or `"http://127.0.0.1:8787"`).
    public let proxyOrigin: String?

    /// When `true` and `proxyOrigin == nil`, permits direct `https:` image loads in CSP `img-src`
    /// (after `TrackerStripper` has stripped known trackers and spy pixels) while keeping all other
    /// resource types locked under `default-src 'none'`.
    public let allowDirectRemoteImages: Bool

    /// Creates a sanitizer using an HTTPS proxy host (e.g. `"proxy.fastermail.app"`).
    public init(proxyHost: String? = nil, allowDirectRemoteImages: Bool = false) {
        if let host = proxyHost?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            if host.lowercased().hasPrefix("https://") || host.lowercased().hasPrefix("http://") {
                self.proxyOrigin = Self.normalizeOrigin(from: host)
            } else {
                let cleaned = host.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                self.proxyOrigin = "https://\(cleaned)"
            }
        } else {
            self.proxyOrigin = nil
        }
        self.allowDirectRemoteImages = allowDirectRemoteImages
    }

    /// Creates a sanitizer using a full proxy base URL (supports both `https://` in production
    /// and `http://127.0.0.1:<port>` for local testing).
    public init(proxyBaseURL: URL?, allowDirectRemoteImages: Bool = false) {
        if let url = proxyBaseURL, let scheme = url.scheme?.lowercased(), let host = url.host,
           (scheme == "https" || scheme == "http"), !host.isEmpty {
            if let port = url.port {
                self.proxyOrigin = "\(scheme)://\(host):\(port)"
            } else {
                self.proxyOrigin = "\(scheme)://\(host)"
            }
        } else {
            self.proxyOrigin = nil
        }
        self.allowDirectRemoteImages = allowDirectRemoteImages
    }

    /// The exact Content-Security-Policy directive value emitted in `<head>`.
    public var contentSecurityPolicy: String {
        if let origin = proxyOrigin {
            return "default-src 'none'; img-src fastermail-cid: \(origin) data:; style-src 'unsafe-inline';"
        } else if allowDirectRemoteImages {
            return "default-src 'none'; img-src fastermail-cid: https: data:; style-src 'unsafe-inline';"
        } else {
            return "default-src 'none'; img-src fastermail-cid: data:; style-src 'unsafe-inline';"
        }
    }

    /// The CSP `<meta>` element placed as the very first child of `<head>`.
    public var cspMetaTag: String {
        "<meta http-equiv=\"Content-Security-Policy\" content=\"\(contentSecurityPolicy)\">"
    }

    // Elements dropped along with their entire inner subtree.
    // Includes <svg> and <math> to eliminate foreign-content mXSS, and non-<style> rawText/RCDATA
    // elements (<title>, <textarea>) that are unnecessary in sanitized email bodies.
    private static let dropSubtreeElements: Set<String> = [
        "script", "iframe", "frame", "frameset", "object", "applet",
        "noembed", "noframes", "noscript", "xmp", "plaintext",
        "foreignobject", "animate", "set", "animatetransform",
        "svg", "math", "title", "textarea"
    ]

    // Void/wrapper elements whose tags are stripped without dropping subsequent body text.
    private static let stripTagOnlyElements: Set<String> = [
        "embed", "form", "base", "link", "param", "isindex", "keygen"
    ]

    // Attributes whose values are URLs that must pass scheme validation.
    private static let navigationURLAttributes: Set<String> = [
        "href", "action", "formaction", "cite", "data", "codebase", "xlink:href"
    ]

    private static let imageURLAttributes: Set<String> = [
        "src", "background", "poster"
    ]

    // Attributes unconditionally removed from every element.
    private static let strippedAttributes: Set<String> = [
        "ping", "srcdoc", "formaction", "action", "dynsrc", "lowsrc", "fscommand", "seeksegmenttime"
    ]

    private static let safeRasterDataPrefixes: [String] = [
        "data:image/png",
        "data:image/jpeg",
        "data:image/jpg",
        "data:image/gif",
        "data:image/webp",
        "data:image/avif",
        "data:image/bmp",
        "data:image/x-icon",
    ]

    /// Sanitizes an untrusted HTML email string and guarantees the CSP `<meta>` tag is
    /// the very first element in `<head>`.
    public func sanitize(_ html: String) -> String {
        let tokens = HTMLTokenizer.tokenize(html)
        var cleaned: [HTMLToken] = []
        cleaned.reserveCapacity(tokens.count + 8)

        // Track nesting depth for non-raw-text dropped subtrees (<object>, <applet>, <frameset>, etc.)
        var dropStack: [String] = []

        for token in tokens {
            if !dropStack.isEmpty {
                switch token {
                case .startTag(let name, _, let selfClosing):
                    if !selfClosing && Self.dropSubtreeElements.contains(name) {
                        dropStack.append(name)
                    }
                case .endTag(let name):
                    if let idx = dropStack.lastIndex(of: name) {
                        dropStack.removeSubrange(idx...)
                    }
                default:
                    break
                }
                continue
            }

            switch token {
            case .doctype(let raw):
                cleaned.append(.doctype(raw))

            case .comment:
                // Strip comments (including IE conditional comments) to eliminate smuggling vectors.
                continue

            case .text(let text):
                cleaned.append(.text(text))

            case .rawTextElement(let name, let attributes, let content):
                // Only <style> is permitted among rawText/RCDATA elements; drop <title>, <textarea>, <script>, etc.
                guard name == "style" else {
                    continue
                }
                let safeAttrs = sanitizeAttributes(attributes, tagName: name)
                if let safeCSS = Self.sanitizeStyleElementCSS(content) {
                    cleaned.append(.rawTextElement(name: "style", attributes: safeAttrs, content: safeCSS))
                }

            case .startTag(let name, let attributes, let selfClosing):
                if Self.dropSubtreeElements.contains(name) {
                    if !selfClosing {
                        dropStack.append(name)
                    }
                    continue
                }

                if Self.stripTagOnlyElements.contains(name) {
                    continue
                }

                if name == "meta" {
                    if shouldStripMeta(attributes: attributes) {
                        continue
                    }
                }

                let safeAttrs = sanitizeAttributes(attributes, tagName: name)
                cleaned.append(.startTag(name: name, attributes: safeAttrs, selfClosing: selfClosing))

            case .endTag(let name):
                if Self.dropSubtreeElements.contains(name) || Self.stripTagOnlyElements.contains(name) {
                    continue
                }
                cleaned.append(.endTag(name: name))
            }
        }

        let withCSP = injectCSPAsFirstHeadElement(tokens: cleaned)
        return HTMLTokenizer.serialize(withCSP)
    }

    // MARK: - Attribute & Tag Filtering

    private func shouldStripMeta(attributes: [HTMLAttribute]) -> Bool {
        for attr in attributes where attr.name == "http-equiv" {
            let val = (attr.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val == "refresh" || val == "content-security-policy" || val == "set-cookie" {
                return true
            }
        }
        return false
    }

    private func sanitizeAttributes(_ attributes: [HTMLAttribute], tagName: String) -> [HTMLAttribute] {
        var result: [HTMLAttribute] = []
        result.reserveCapacity(attributes.count)

        for attr in attributes {
            let name = attr.name

            // Strip all inline event handlers (onclick, onerror, onload, onmouseover, etc.)
            if name.hasPrefix("on") {
                continue
            }

            if Self.strippedAttributes.contains(name) {
                continue
            }

            if name == "style" {
                if let css = attr.value {
                    let safeCSS = Self.sanitizeCSS(css)
                    if !safeCSS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        result.append(HTMLAttribute(name: "style", value: safeCSS))
                    }
                }
                continue
            }

            if name == "srcset" {
                if let srcset = attr.value {
                    let filtered = sanitizeSrcset(srcset)
                    if !filtered.isEmpty {
                        result.append(HTMLAttribute(name: "srcset", value: filtered))
                    }
                }
                continue
            }

            if Self.navigationURLAttributes.contains(name) {
                if let url = attr.value, Self.isAllowedURL(url, allowRasterData: false) {
                    result.append(attr)
                }
                continue
            }

            if Self.imageURLAttributes.contains(name) {
                if let url = attr.value, Self.isAllowedURL(url, allowRasterData: true) {
                    result.append(attr)
                }
                continue
            }

            result.append(attr)
        }

        return result
    }

    private func sanitizeSrcset(_ srcset: String) -> String {
        let candidates = Self.parseSrcset(srcset)
        let safeCandidates = candidates.filter { candidate in
            Self.isAllowedURL(candidate.url, allowRasterData: true)
        }
        return safeCandidates.map { candidate in
            if let descriptor = candidate.descriptor, !descriptor.isEmpty {
                return "\(candidate.url) \(descriptor)"
            }
            return candidate.url
        }.joined(separator: ", ")
    }

    /// Parses an HTML `srcset` attribute into `(url, descriptor)` pairs without breaking on commas inside `data:` URLs.
    internal static func parseSrcset(_ srcset: String) -> [(url: String, descriptor: String?)] {
        var results: [(url: String, descriptor: String?)] = []
        let chars = Array(srcset)
        let count = chars.count
        var i = 0

        func skipWhitespaceAndCommas() {
            while i < count && (chars[i].isWhitespace || chars[i] == ",") {
                i += 1
            }
        }

        while i < count {
            skipWhitespaceAndCommas()
            if i >= count { break }

            let urlStart = i
            while i < count && !chars[i].isWhitespace {
                // Commas inside data: URLs are part of the URL; a trailing comma ends the candidate.
                if chars[i] == "," {
                    let prefix = String(chars[urlStart..<i]).lowercased()
                    if !prefix.hasPrefix("data:") || prefix.contains(",") {
                        break
                    }
                }
                i += 1
            }

            var url = String(chars[urlStart..<i])
            let endedWithComma = i < count && chars[i] == ","
            if endedWithComma {
                i += 1
            }

            // Strip any trailing commas from non-data URLs
            if !url.lowercased().hasPrefix("data:") {
                while url.hasSuffix(",") {
                    url.removeLast()
                }
            }

            var descriptor: String? = nil
            if !endedWithComma {
                while i < count && chars[i].isWhitespace {
                    i += 1
                }
                if i < count && chars[i] != "," {
                    let descStart = i
                    while i < count && chars[i] != "," {
                        i += 1
                    }
                    let desc = String(chars[descStart..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !desc.isEmpty {
                        descriptor = desc
                    }
                }
                if i < count && chars[i] == "," {
                    i += 1
                }
            }

            if !url.isEmpty {
                results.append((url: url, descriptor: descriptor))
            }
        }

        return results
    }

    /// Validates a URL string against allowed schemes after stripping control characters and whitespace.
    public static func isAllowedURL(_ rawURL: String, allowRasterData: Bool) -> Bool {
        // Strip ASCII control chars (0x00...0x1F) and whitespace before checking scheme,
        // neutralizing `java\tscript:`, `\u0000javascript:`, `  vbscript:`, etc.
        let normalized = String(rawURL.unicodeScalars.filter { scalar in
            scalar.value > 0x20 && scalar.value != 0x7F
        }).lowercased()

        if normalized.isEmpty {
            return true
        }

        // Fragments and relative paths without a scheme are safe (no colon before first '/', '?', '#').
        if let colonIndex = normalized.firstIndex(of: ":") {
            let beforeColon = normalized[..<colonIndex]
            let isRelativePath = beforeColon.contains("/") || beforeColon.contains("?") || beforeColon.contains("#")
            if !isRelativePath {
                let scheme = String(beforeColon)
                switch scheme {
                case "http", "https", "mailto", "tel", "cid", "fastermail-cid":
                    return true
                case "data":
                    guard allowRasterData else { return false }
                    // Explicitly block data:text/html, data:image/svg+xml, etc. Only allow safe raster MIME types.
                    return safeRasterDataPrefixes.contains { prefix in
                        normalized.hasPrefix(prefix + ";") || normalized.hasPrefix(prefix + ",")
                    }
                default:
                    // Blocks javascript:, vbscript:, livescript:, mocha:, file:, blob:, etc.
                    return false
                }
            }
        }

        return true
    }

    // MARK: - CSS Sanitization

    /// Sanitizes CSS from `<style>` blocks and inline `style` attributes:
    /// removes CSS comments, `@import` rules, IE `expression()`, `-moz-binding`, `behavior`,
    /// and dangerous `url()` schemes (`javascript:`, `vbscript:`, `data:text/html`, `data:image/svg+xml`).
    ///
    /// Security invariant: CSS escapes are decoded ONLY into a temporary scratch copy for detection
    /// and are NEVER written back out, preventing `\3c /style\3e` breakout attacks.
    public static func sanitizeCSS(_ rawCSS: String) -> String {
        // 1. Strip CSS comments (`/* ... */`) so `@/**/import` or `expr/**/ession` cannot hide.
        let noComments = stripCSSComments(rawCSS)
        // 2. Strip all `@import` statements (detecting escaped forms via scratch copy, editing original).
        let noImports = stripCSSAtImports(noComments)
        // 3. Neutralize dangerous `url(...)` values (detecting escaped forms via scratch copy, editing original).
        let safeURLs = sanitizeCSSURLs(noImports)
        // 4. Strip legacy script-execution CSS features (`expression(...)`, `-moz-binding`, `behavior`).
        return stripLegacyCSSExec(safeURLs)
    }

    /// Sanitizes raw text for a `<style>` element, enforcing the raw-text HTML breakout barrier.
    /// Returns `nil` if the `<style>` block must be dropped entirely.
    private static func sanitizeStyleElementCSS(_ rawCSS: String) -> String? {
        let sanitized = sanitizeCSS(rawCSS)
        let lower = sanitized.lowercased()
        if lower.contains("</style") || sanitized.contains("<!--") {
            return nil
        }
        // Also inspect escape-decoded scratch copy so obfuscated `</style` or `<!--` payloads are dropped.
        let decodedScratch = decodeCSSEscapesWithMap(sanitized).decodedString
        let decodedLower = decodedScratch.lowercased()
        if decodedLower.contains("</style") || decodedScratch.contains("<!--") {
            return nil
        }
        // Neutralize any remaining literal `<` so HTML parsing can never break out of `<style>`.
        if sanitized.contains("<") {
            return sanitized.replacingOccurrences(of: "<", with: "\\3c ")
        }
        return sanitized
    }

    private struct DecodedCSSScratch {
        let sourceScalars: [UnicodeScalar]
        let decodedScalars: [UnicodeScalar]
        /// Maps each index in `decodedScalars` to its exact range in `sourceScalars`.
        let sourceRanges: [Range<Int>]

        var decodedString: String {
            String(String.UnicodeScalarView(decodedScalars))
        }
    }

    private static func applySourceEdits(
        to sourceScalars: [UnicodeScalar],
        edits: [(range: Range<Int>, replacement: String)]
    ) -> String {
        guard !edits.isEmpty else {
            return String(String.UnicodeScalarView(sourceScalars))
        }
        let sorted = edits.sorted { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            return lhs.range.upperBound > rhs.range.upperBound
        }

        var out = String()
        out.reserveCapacity(sourceScalars.count)
        var cursor = 0

        for edit in sorted {
            let start = max(edit.range.lowerBound, cursor)
            let end = min(edit.range.upperBound, sourceScalars.count)
            guard start <= end else { continue }
            // Skip edits completely covered by an earlier removal/replacement
            if edit.range.lowerBound < cursor && edit.range.upperBound <= cursor {
                continue
            }
            if start > cursor {
                out.unicodeScalars.append(contentsOf: sourceScalars[cursor..<start])
            }
            out.append(edit.replacement)
            cursor = max(cursor, end)
        }

        if cursor < sourceScalars.count {
            out.unicodeScalars.append(contentsOf: sourceScalars[cursor..<sourceScalars.count])
        }
        return out
    }

    private static func stripCSSComments(_ css: String) -> String {
        guard css.contains("/*") else { return css }
        let chars = Array(css)
        let count = chars.count
        var out = String()
        out.reserveCapacity(count)
        var i = 0
        var inQuote: Character? = nil

        while i < count {
            let c = chars[i]
            if let q = inQuote {
                out.append(c)
                if c == "\\" && i + 1 < count {
                    i += 1
                    out.append(chars[i])
                } else if c == q {
                    inQuote = nil
                }
                i += 1
                continue
            }

            if c == "\"" || c == "'" {
                inQuote = c
                out.append(c)
                i += 1
                continue
            }

            if c == "/" && i + 1 < count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < count && !(chars[i] == "*" && chars[i + 1] == "/") {
                    i += 1
                }
                if i + 1 < count {
                    i += 2
                } else {
                    i = count
                }
                continue
            }

            out.append(c)
            i += 1
        }
        return out
    }

    /// Decodes CSS escapes into a scratch copy with a scalar-to-source-range map for detection only.
    private static func decodeCSSEscapesWithMap(_ css: String) -> DecodedCSSScratch {
        let scalars = Array(css.unicodeScalars)
        let count = scalars.count
        var decoded: [UnicodeScalar] = []
        var ranges: [Range<Int>] = []
        decoded.reserveCapacity(count)
        ranges.reserveCapacity(count)
        var i = 0

        func isHex(_ s: UnicodeScalar) -> Bool {
            (s >= "0" && s <= "9") || (s >= "a" && s <= "f") || (s >= "A" && s <= "F")
        }

        func isNewline(_ s: UnicodeScalar) -> Bool {
            s == "\n" || s == "\r" || s == "\u{0C}"
        }

        while i < count {
            if scalars[i] == "\\" && i + 1 < count {
                var j = i + 1
                let hexStart = j
                while j < count && j - hexStart < 6 && isHex(scalars[j]) {
                    j += 1
                }
                if j > hexStart {
                    let hexStr = String(String.UnicodeScalarView(scalars[hexStart..<j]))
                    let scalar: UnicodeScalar
                    if let cp = UInt32(hexStr, radix: 16), cp != 0, let valid = UnicodeScalar(cp) {
                        scalar = valid
                    } else {
                        scalar = "\u{FFFD}"
                    }
                    // CSS Syntax §4.3.7 consumes a single optional whitespace (including CRLF) after a hex escape.
                    if j < count {
                        if scalars[j] == "\r" && j + 1 < count && scalars[j + 1] == "\n" {
                            j += 2
                        } else if scalars[j] == " " || scalars[j] == "\t" || scalars[j] == "\n" || scalars[j] == "\r" || scalars[j] == "\u{0C}" {
                            j += 1
                        }
                    }
                    decoded.append(scalar)
                    ranges.append(i..<j)
                    i = j
                    continue
                } else if !isNewline(scalars[i + 1]) {
                    // CSS Syntax §4.3.7: backslash followed by any non-hex, non-newline scalar decodes to that literal scalar.
                    decoded.append(scalars[i + 1])
                    ranges.append(i..<(i + 2))
                    i += 2
                    continue
                }
            }
            decoded.append(scalars[i])
            ranges.append(i..<(i + 1))
            i += 1
        }
        return DecodedCSSScratch(sourceScalars: scalars, decodedScalars: decoded, sourceRanges: ranges)
    }

    private static func isCSSIdentScalar(_ s: UnicodeScalar) -> Bool {
        (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "_" || s == "-"
    }

    private static func isCSSWhitespaceScalar(_ s: UnicodeScalar) -> Bool {
        s == " " || s == "\t" || s == "\n" || s == "\r" || s == "\u{0C}"
    }

    private static func stripCSSAtImports(_ css: String) -> String {
        let scratch = decodeCSSEscapesWithMap(css)
        let scalars = scratch.decodedScalars
        let count = scalars.count
        var edits: [(range: Range<Int>, replacement: String)] = []
        var i = 0

        func lowerASCII(_ s: UnicodeScalar) -> UnicodeScalar {
            (s >= "A" && s <= "Z") ? UnicodeScalar(s.value + 32)! : s
        }

        func matchesAtImport(at idx: Int) -> Bool {
            let target: [UnicodeScalar] = ["@", "i", "m", "p", "o", "r", "t"]
            guard idx + target.count <= count else { return false }
            for offset in 0..<target.count {
                if lowerASCII(scalars[idx + offset]) != target[offset] {
                    return false
                }
            }
            if idx + target.count < count {
                if isCSSIdentScalar(scalars[idx + target.count]) {
                    return false
                }
            }
            return true
        }

        while i < count {
            if scalars[i] == "@" && matchesAtImport(at: i) {
                let startIdx = i
                i += 7
                var quote: UnicodeScalar? = nil
                var parenDepth = 0
                while i < count {
                    let c = scalars[i]
                    if let q = quote {
                        if c == q {
                            quote = nil
                        }
                        i += 1
                        continue
                    }
                    if c == "\"" || c == "'" {
                        quote = c
                        i += 1
                        continue
                    }
                    if c == "(" {
                        parenDepth += 1
                        i += 1
                        continue
                    }
                    if c == ")" && parenDepth > 0 {
                        parenDepth -= 1
                        i += 1
                        continue
                    }
                    if c == ";" && parenDepth == 0 {
                        i += 1
                        break
                    }
                    if (c == "}" || c == "{") && parenDepth == 0 {
                        break
                    }
                    i += 1
                }
                let srcStart = scratch.sourceRanges[startIdx].lowerBound
                let srcEnd = scratch.sourceRanges[i - 1].upperBound
                edits.append((range: srcStart..<srcEnd, replacement: ""))
                continue
            }

            i += 1
        }

        return applySourceEdits(to: scratch.sourceScalars, edits: edits)
    }

    private static func sanitizeCSSURLs(_ css: String) -> String {
        let scratch = decodeCSSEscapesWithMap(css)
        let scalars = scratch.decodedScalars
        let count = scalars.count
        var edits: [(range: Range<Int>, replacement: String)] = []
        var i = 0

        func matchesURLOpen(at idx: Int) -> Bool {
            guard idx + 4 <= count else { return false }
            let ok = (scalars[idx] == "u" || scalars[idx] == "U")
                && (scalars[idx + 1] == "r" || scalars[idx + 1] == "R")
                && (scalars[idx + 2] == "l" || scalars[idx + 2] == "L")
            guard ok else { return false }
            if idx > 0 && isCSSIdentScalar(scalars[idx - 1]) {
                return false
            }
            var j = idx + 3
            while j < count && isCSSWhitespaceScalar(scalars[j]) {
                j += 1
            }
            return j < count && scalars[j] == "("
        }

        while i < count {
            if matchesURLOpen(at: i) {
                let startIdx = i
                var openParen = i + 3
                while openParen < count && isCSSWhitespaceScalar(scalars[openParen]) {
                    openParen += 1
                }
                var j = openParen + 1
                var quote: UnicodeScalar? = nil
                while j < count {
                    let c = scalars[j]
                    if let q = quote {
                        if c == q {
                            quote = nil
                        }
                        j += 1
                        continue
                    }
                    if c == "\"" || c == "'" {
                        quote = c
                        j += 1
                        continue
                    }
                    if c == ")" {
                        break
                    }
                    j += 1
                }

                let inner = String(String.UnicodeScalarView(scalars[(openParen + 1)..<min(j, count)]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

                let endIdx = min(j + 1, count)
                if !isAllowedURL(inner, allowRasterData: true) {
                    let srcStart = scratch.sourceRanges[startIdx].lowerBound
                    let srcEnd = scratch.sourceRanges[endIdx - 1].upperBound
                    edits.append((range: srcStart..<srcEnd, replacement: "none"))
                }
                i = endIdx
                continue
            }

            i += 1
        }

        return applySourceEdits(to: scratch.sourceScalars, edits: edits)
    }

    private static func stripLegacyCSSExec(_ css: String) -> String {
        let scratch = decodeCSSEscapesWithMap(css)
        let decoded = scratch.decodedString
        guard !decoded.isEmpty else { return css }

        // Map UTF-16 offsets in `decoded` back to scalar indices in `scratch.decodedScalars`.
        var utf16ToScalar: [Int] = []
        utf16ToScalar.reserveCapacity(decoded.utf16.count + 1)
        for (scalarIdx, scalar) in scratch.decodedScalars.enumerated() {
            for _ in 0..<scalar.utf16.count {
                utf16ToScalar.append(scalarIdx)
            }
        }
        utf16ToScalar.append(scratch.decodedScalars.count)

        let patterns = [
            #"(?i)expression\s*\([^)]*\)"#,
            #"(?i)-moz-binding\s*:[^;}\n]*;?"#,
            #"(?i)\bbehavior\s*:[^;}\n]*;?"#,
        ]

        let fullNSRange = NSRange(location: 0, length: decoded.utf16.count)
        var edits: [(range: Range<Int>, replacement: String)] = []

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: decoded, range: fullNSRange) {
                let utf16Start = match.range.location
                let utf16End = match.range.location + match.range.length
                guard utf16Start >= 0, utf16End <= decoded.utf16.count, utf16End > utf16Start else { continue }
                let scalarStart = utf16ToScalar[utf16Start]
                let scalarEnd = utf16ToScalar[utf16End]
                guard scalarStart < scalarEnd, scalarEnd <= scratch.sourceRanges.count else { continue }
                let srcStart = scratch.sourceRanges[scalarStart].lowerBound
                let srcEnd = scratch.sourceRanges[scalarEnd - 1].upperBound
                edits.append((range: srcStart..<srcEnd, replacement: ""))
            }
        }

        return applySourceEdits(to: scratch.sourceScalars, edits: edits)
    }

    // MARK: - CSP Injection

    private static func isValidPreHeadToken(_ token: HTMLToken) -> Bool {
        switch token {
        case .doctype:
            return true
        case .text(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .startTag(let name, _, let selfClosing):
            return name == "html" && !selfClosing
        default:
            return false
        }
    }

    private func injectCSPAsFirstHeadElement(tokens: [HTMLToken]) -> [HTMLToken] {
        let cspToken = HTMLToken.startTag(
            name: "meta",
            attributes: [
                HTMLAttribute(name: "http-equiv", value: "Content-Security-Policy"),
                HTMLAttribute(name: "content", value: contentSecurityPolicy),
            ],
            selfClosing: false
        )

        // Case 1: A `<head>` tag appears strictly BEFORE any body content or stray tags.
        // Always emit `<!DOCTYPE html>` first to prevent quirks mode, keep `<html>`,
        // and place `<meta http-equiv="Content-Security-Policy" ...>` as the very first child of `<head>`.
        if let headIndex = tokens.firstIndex(where: {
            if case .startTag(let name, _, let selfClosing) = $0 {
                return name == "head" && !selfClosing
            }
            return false
        }), tokens[..<headIndex].allSatisfy(Self.isValidPreHeadToken) {
            var htmlAttrs: [HTMLAttribute] = []
            for token in tokens[..<headIndex] {
                if case .startTag(let name, let attrs, _) = token, name == "html" {
                    htmlAttrs = attrs
                    break
                }
            }

            var updated: [HTMLToken] = [
                .doctype("<!DOCTYPE html>"),
                .startTag(name: "html", attributes: htmlAttrs, selfClosing: false),
                tokens[headIndex],
                cspToken,
            ]
            for token in tokens[(headIndex + 1)...] {
                if case .doctype = token { continue }
                updated.append(token)
            }
            return updated
        }

        // Case 2: No `<head>` before body content (e.g., fragment, `x<head>`, `<img ...><head>`, `<body>...</body><head>`).
        // Strip stray document-structure tags so the browser cannot push `<meta CSP>` into `<body>`,
        // and wrap in a canonical `<!DOCTYPE html><html><head><meta CSP></head><body>...</body></html>`.
        var htmlAttrs: [HTMLAttribute] = []
        var bodyAttrs: [HTMLAttribute] = []
        var foundHTML = false
        var foundBody = false
        var bodyTokens: [HTMLToken] = []
        bodyTokens.reserveCapacity(tokens.count)

        for token in tokens {
            switch token {
            case .doctype:
                continue
            case .startTag(let name, let attrs, _):
                if name == "html" {
                    if !foundHTML {
                        htmlAttrs = attrs
                        foundHTML = true
                    }
                    continue
                }
                if name == "head" {
                    continue
                }
                if name == "body" {
                    if !foundBody {
                        bodyAttrs = attrs
                        foundBody = true
                    }
                    continue
                }
                bodyTokens.append(token)
            case .endTag(let name):
                if name == "html" || name == "head" || name == "body" {
                    continue
                }
                bodyTokens.append(token)
            default:
                bodyTokens.append(token)
            }
        }

        var wrapped: [HTMLToken] = [
            .doctype("<!DOCTYPE html>"),
            .startTag(name: "html", attributes: htmlAttrs, selfClosing: false),
            .startTag(name: "head", attributes: [], selfClosing: false),
            cspToken,
            .endTag(name: "head"),
            .startTag(name: "body", attributes: bodyAttrs, selfClosing: false),
        ]
        wrapped.append(contentsOf: bodyTokens)
        wrapped.append(.endTag(name: "body"))
        wrapped.append(.endTag(name: "html"))
        return wrapped
    }

    private static func normalizeOrigin(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}
