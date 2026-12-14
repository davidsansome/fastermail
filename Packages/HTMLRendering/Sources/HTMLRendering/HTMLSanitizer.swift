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

    /// Creates a sanitizer using an HTTPS proxy host (e.g. `"proxy.fastermail.app"`).
    public init(proxyHost: String? = nil) {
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
    }

    /// Creates a sanitizer using a full proxy base URL (supports both `https://` in production
    /// and `http://127.0.0.1:<port>` for local testing).
    public init(proxyBaseURL: URL?) {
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
    }

    /// The exact Content-Security-Policy directive value emitted in `<head>`.
    public var contentSecurityPolicy: String {
        if let origin = proxyOrigin {
            return "default-src 'none'; img-src fastermail-cid: \(origin) data:; style-src 'unsafe-inline';"
        } else {
            return "default-src 'none'; img-src fastermail-cid: data:; style-src 'unsafe-inline';"
        }
    }

    /// The CSP `<meta>` element placed as the very first child of `<head>`.
    public var cspMetaTag: String {
        "<meta http-equiv=\"Content-Security-Policy\" content=\"\(contentSecurityPolicy)\">"
    }

    // Elements dropped along with their entire inner subtree.
    private static let dropSubtreeElements: Set<String> = [
        "script", "iframe", "frame", "frameset", "object", "applet",
        "noembed", "noframes", "noscript", "xmp", "plaintext",
        "foreignobject", "animate", "set", "animatetransform"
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
                if Self.dropSubtreeElements.contains(name) {
                    continue
                }
                if name == "style" {
                    let safeAttrs = sanitizeAttributes(attributes, tagName: name)
                    let safeCSS = Self.sanitizeCSS(content)
                    cleaned.append(.rawTextElement(name: "style", attributes: safeAttrs, content: safeCSS))
                } else {
                    let safeAttrs = sanitizeAttributes(attributes, tagName: name)
                    cleaned.append(.rawTextElement(name: name, attributes: safeAttrs, content: content))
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
    public static func sanitizeCSS(_ rawCSS: String) -> String {
        // 1. Strip CSS comments (`/* ... */`) so `@/**/import` or `expr/**/ession` cannot hide.
        let noComments = stripCSSComments(rawCSS)
        // 2. Decode CSS escapes (`\69 ` -> `i` and `\i` -> `i`) so `@\69 mport`, `@\import`, or `j\avascript:` cannot bypass checks.
        let decoded = decodeCSSEscapes(noComments)
        // 3. Strip all `@import` statements.
        let noImports = stripCSSAtImports(decoded)
        // 4. Neutralize dangerous `url(...)` values.
        let safeURLs = sanitizeCSSURLs(noImports)
        // 5. Strip legacy script-execution CSS features (`expression(...)`, `-moz-binding`, `behavior`).
        return stripLegacyCSSExec(safeURLs)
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

    private static func decodeCSSEscapes(_ css: String) -> String {
        guard css.contains("\\") else { return css }
        let scalars = Array(css.unicodeScalars)
        let count = scalars.count
        var out = String()
        out.reserveCapacity(count)
        var i = 0

        func isHex(_ s: UnicodeScalar) -> Bool {
            (s >= "0" && s <= "9") || (s >= "a" && s <= "f") || (s >= "A" && s <= "F")
        }

        func isASCIIAlpha(_ s: UnicodeScalar) -> Bool {
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z")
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
                    if let cp = UInt32(hexStr, radix: 16), let scalar = UnicodeScalar(cp) {
                        out.unicodeScalars.append(scalar)
                        // CSS consumes a single optional whitespace after a hex escape.
                        if j < count && (scalars[j] == " " || scalars[j] == "\t" || scalars[j] == "\n" || scalars[j] == "\r") {
                            j += 1
                        }
                        i = j
                        continue
                    }
                } else if isASCIIAlpha(scalars[i + 1]) {
                    // CSS Syntax §4.3.7: `\g`..`\z` (non-hex ASCII letter escape) decodes to the literal letter.
                    out.unicodeScalars.append(scalars[i + 1])
                    i += 2
                    continue
                }
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static func stripCSSAtImports(_ css: String) -> String {
        let chars = Array(css)
        let count = chars.count
        var out = String()
        out.reserveCapacity(count)
        var i = 0

        func matchesAtImport(at idx: Int) -> Bool {
            let target: [Character] = ["@", "i", "m", "p", "o", "r", "t"]
            guard idx + target.count <= count else { return false }
            for offset in 0..<target.count {
                if chars[idx + offset].lowercased() != String(target[offset]) {
                    return false
                }
            }
            if idx + target.count < count {
                let next = chars[idx + target.count]
                // Must not be a longer identifier like `@importfoo`
                if next.isLetter || next.isNumber || next == "_" || next == "-" {
                    return false
                }
            }
            return true
        }

        while i < count {
            if chars[i] == "@" && matchesAtImport(at: i) {
                i += 7
                var quote: Character? = nil
                var parenDepth = 0
                while i < count {
                    let c = chars[i]
                    if let q = quote {
                        if c == "\\" && i + 1 < count {
                            i += 2
                            continue
                        }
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
                continue
            }

            out.append(chars[i])
            i += 1
        }

        return out
    }

    private static func sanitizeCSSURLs(_ css: String) -> String {
        let chars = Array(css)
        let count = chars.count
        var out = String()
        out.reserveCapacity(count)
        var i = 0

        func matchesURLOpen(at idx: Int) -> Bool {
            guard idx + 4 <= count else { return false }
            let ok = (chars[idx] == "u" || chars[idx] == "U")
                && (chars[idx + 1] == "r" || chars[idx + 1] == "R")
                && (chars[idx + 2] == "l" || chars[idx + 2] == "L")
            guard ok else { return false }
            // Ensure not preceded by an identifier character (e.g. `curl(`)
            if idx > 0 {
                let prev = chars[idx - 1]
                if prev.isLetter || prev.isNumber || prev == "_" || prev == "-" {
                    return false
                }
            }
            var j = idx + 3
            while j < count && chars[j].isWhitespace {
                j += 1
            }
            return j < count && chars[j] == "("
        }

        while i < count {
            if matchesURLOpen(at: i) {
                var openParen = i + 3
                while openParen < count && chars[openParen].isWhitespace {
                    openParen += 1
                }
                var j = openParen + 1
                var quote: Character? = nil
                while j < count {
                    let c = chars[j]
                    if let q = quote {
                        if c == "\\" && j + 1 < count {
                            j += 2
                            continue
                        }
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

                let inner = String(chars[(openParen + 1)..<min(j, count)])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

                if isAllowedURL(inner, allowRasterData: true) {
                    out.append(String(chars[i..<min(j + 1, count)]))
                } else {
                    out.append("none")
                }
                i = min(j + 1, count)
                continue
            }

            out.append(chars[i])
            i += 1
        }

        return out
    }

    private static func stripLegacyCSSExec(_ css: String) -> String {
        var result = css
        let patterns = [
            #"(?i)expression\s*\([^)]*\)"#,
            #"(?i)-moz-binding\s*:[^;}\n]*;?"#,
            #"(?i)\bbehavior\s*:[^;}\n]*;?"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
        }
        return result
    }

    // MARK: - CSP Injection

    private func injectCSPAsFirstHeadElement(tokens: [HTMLToken]) -> [HTMLToken] {
        let cspToken = HTMLToken.startTag(
            name: "meta",
            attributes: [
                HTMLAttribute(name: "http-equiv", value: "Content-Security-Policy"),
                HTMLAttribute(name: "content", value: contentSecurityPolicy),
            ],
            selfClosing: false
        )

        // Case 1: Existing <head> tag -> insert CSP immediately after <head>.
        if let headIndex = tokens.firstIndex(where: {
            if case .startTag(let name, _, _) = $0 { return name == "head" }
            return false
        }) {
            var updated = tokens
            updated.insert(cspToken, at: headIndex + 1)
            return updated
        }

        // Case 2: Existing <html> tag without <head> -> insert <head><meta CSP></head> right after <html>.
        if let htmlIndex = tokens.firstIndex(where: {
            if case .startTag(let name, _, _) = $0 { return name == "html" }
            return false
        }) {
            var updated = tokens
            let headBlock: [HTMLToken] = [
                .startTag(name: "head", attributes: [], selfClosing: false),
                cspToken,
                .endTag(name: "head"),
            ]
            updated.insert(contentsOf: headBlock, at: htmlIndex + 1)
            return updated
        }

        // Case 3: Fragment with <body> but no <html>/<head>.
        let hasBody = tokens.contains {
            if case .startTag(let name, _, _) = $0 { return name == "body" }
            return false
        }
        let hasDoctype = tokens.contains {
            if case .doctype = $0 { return true }
            return false
        }

        var wrapped: [HTMLToken] = []
        if !hasDoctype {
            wrapped.append(.doctype("<!DOCTYPE html>"))
        }
        wrapped.append(.startTag(name: "html", attributes: [], selfClosing: false))
        wrapped.append(.startTag(name: "head", attributes: [], selfClosing: false))
        wrapped.append(cspToken)
        wrapped.append(.endTag(name: "head"))
        if hasBody {
            wrapped.append(contentsOf: tokens.filter {
                if case .doctype = $0 { return false }
                return true
            })
        } else {
            wrapped.append(.startTag(name: "body", attributes: [], selfClosing: false))
            wrapped.append(contentsOf: tokens.filter {
                if case .doctype = $0 { return false }
                return true
            })
            wrapped.append(.endTag(name: "body"))
        }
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
