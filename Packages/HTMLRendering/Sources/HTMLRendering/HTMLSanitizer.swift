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
        var dropStack = OpenElements<Void>()

        for token in tokens {
            if !dropStack.isEmpty {
                switch token {
                case .startTag(let name, _, let selfClosing):
                    if !selfClosing && Self.dropSubtreeElements.contains(name) {
                        dropStack.open(name, ())
                    }
                case .endTag(let name):
                    dropStack.close(name)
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
                // A style sheet is only ever a `.rawTextElement`, whose CSS is checked above.
                if name == "style" {
                    continue
                }

                if Self.dropSubtreeElements.contains(name) {
                    if !selfClosing {
                        dropStack.open(name, ())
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
                if Self.dropSubtreeElements.contains(name) || Self.stripTagOnlyElements.contains(name) || name == "style" {
                    continue
                }
                cleaned.append(.endTag(name: name))
            }
        }

        let withCSP = injectCSPAsFirstHeadElement(tokens: cleaned)
        return HTMLTokenizer.serialize(withCSP)
    }

    // MARK: - Holding Back Remote Images

    /// Removes every image reference in sanitized HTML that is not local (`data:`, `cid:`,
    /// `fastermail-cid:`), so nothing is fetched even if the page's policy or rule list would allow it.
    /// Needed because one thread document and its web view are shared by all of a thread's messages.
    /// `held` says whether any of the removed references was remote.
    public static func holdingBackRemoteImages(in html: String) -> (html: String, held: Bool) {
        var held = false
        func keeps(_ raw: String) -> Bool {
            let url = String(raw.unicodeScalars.filter { $0.value > 0x20 }).lowercased()
            if url.hasPrefix("data:") || url.hasPrefix("cid:") || url.hasPrefix("fastermail-cid:") {
                return true
            }
            if url.hasPrefix("http:") || url.hasPrefix("https:") || url.hasPrefix("//") || url.hasPrefix("\\") {
                held = true
            }
            return false
        }

        let tokens = HTMLTokenizer.tokenize(html).compactMap { token -> HTMLToken? in
            switch token {
            // Never CSS that wasn't checked: see `sanitize`.
            case .startTag(name: "style", _, _), .endTag(name: "style"):
                return nil
            case .startTag(let name, let attributes, let selfClosing):
                let kept = attributes.compactMap { attr -> HTMLAttribute? in
                    guard let value = attr.value else { return attr }
                    switch attr.name {
                    case "src", "background", "poster":
                        return keeps(value) ? attr : nil
                    case "srcset":
                        let candidates = parseSrcset(value)
                        // Every candidate is checked, so that `held` sees them all.
                        let local = candidates.filter { keeps($0.url) }
                        // Written back from what was checked, so WebKit can't find another URL in it.
                        guard local.count == candidates.count, !local.isEmpty else { return nil }
                        return HTMLAttribute(name: attr.name, value: serializeSrcset(local))
                    case "style":
                        return HTMLAttribute(name: attr.name, value: holdingBackCSSImages(value, keeps: keeps))
                    case "bgcolor", "text":
                        // `<body>`'s become CSS in the shadow root, so only a plain colour may pass.
                        let isColour = value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "#" || $0 == " " }
                        return isColour ? attr : nil
                    default:
                        return attr
                    }
                }
                return .startTag(name: name, attributes: kept, selfClosing: selfClosing)
            case .rawTextElement(let name, let attributes, let content) where name == "style":
                return .rawTextElement(name: name, attributes: attributes, content: holdingBackCSSImages(content, keeps: keeps))
            default:
                return token
            }
        }
        return (HTMLTokenizer.serialize(tokens), held)
    }

    /// Drops every CSS declaration that could fetch something that isn't local. This fails closed
    /// instead of reading CSS as cleverly as WebKit does: a declaration that could fetch and whose
    /// meaning isn't plain (an escape, `var()`) goes whole, and so does the whole sheet when it can't
    /// be split into declarations with certainty.
    private static func holdingBackCSSImages(_ css: String, keeps: (String) -> Bool) -> String {
        guard couldFetch(css) else { return css }
        /// Marks `held` for CSS that is dropped without being read.
        func drop(_ dropped: String) -> String {
            if decodeCSSEscapesWithMap(dropped).decodedString.contains("//") {
                _ = keeps("//")
            }
            return ""
        }
        guard let declarations = splitCSSDeclarations(css) else { return drop(css) }
        return declarations.map { declaration in
            guard couldFetch(declaration.text) else { return declaration.text + declaration.terminator }
            let remote = declaration.urls.filter { !keeps($0) }
            let isPlain = !declaration.text.unicodeScalars.contains("\\")
                && declaration.text.range(of: #"(var|attr|env)\("#, options: [.regularExpression, .caseInsensitive]) == nil
            return (isPlain && remote.isEmpty ? declaration.text : drop(declaration.text)) + declaration.terminator
        }.joined()
    }

    private static func couldFetch(_ css: String) -> Bool {
        // Every way to fetch needs a `(`, written out or escaped.
        guard css.utf8.contains(where: { $0 == UInt8(ascii: "(") || $0 == UInt8(ascii: "\\") }) else { return false }
        return decodeCSSEscapesWithMap(css).decodedString
            .range(of: #"(url|image-set|image|src)\s*\("#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private struct CSSDeclaration {
        var text = ""
        /// The `;`, `{` or `}` that ended it.
        var terminator = ""
        /// Its quoted strings and unquoted `url()` arguments.
        var urls: [String] = []
    }

    /// Splits CSS at each `;`, `{` and `}` outside strings and parentheses. Returns `nil` for anything
    /// that makes where those are uncertain: unbalanced quotes or parentheses, an escape outside a
    /// string, a comment, or an unquoted `url()` with more in it than a plain URL.
    private static func splitCSSDeclarations(_ css: String) -> [CSSDeclaration]? {
        let scalars = Array(css.unicodeScalars)
        let count = scalars.count
        var declarations: [CSSDeclaration] = []
        var current = CSSDeclaration()
        var start = 0
        var depth = 0
        var i = 0

        func text(_ range: Range<Int>) -> String {
            String(String.UnicodeScalarView(scalars[range]))
        }

        while i < count {
            let c = scalars[i]
            if c == "\"" || c == "'" {
                var j = i + 1
                while j < count && scalars[j] != c {
                    if scalars[j] == "\n" || scalars[j] == "\r" || scalars[j] == "\u{0C}" { return nil }
                    j += scalars[j] == "\\" ? 2 : 1
                }
                guard j < count else { return nil }
                current.urls.append(text((i + 1)..<j))
                i = j
            } else if c == "(" {
                var argument = i + 1
                while argument < count && isCSSWhitespaceScalar(scalars[argument]) {
                    argument += 1
                }
                let isUnquotedURL = i >= 3 && text((i - 3)..<i).lowercased() == "url"
                    && argument < count && scalars[argument] != "\"" && scalars[argument] != "'"
                if isUnquotedURL {
                    guard let close = scalars[argument...].firstIndex(of: ")") else { return nil }
                    let url = text(argument..<close).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !url.unicodeScalars.contains(where: { "\"'(\\".unicodeScalars.contains($0) || $0.properties.isWhitespace }) else { return nil }
                    current.urls.append(url)
                    i = close
                } else {
                    depth += 1
                }
            } else if c == ")" {
                guard depth > 0 else { return nil }
                depth -= 1
            } else if c == "\\" || (c == "/" && i + 1 < count && scalars[i + 1] == "*") {
                return nil
            } else if depth == 0 && (c == ";" || c == "{" || c == "}") {
                current.text = text(start..<i)
                current.terminator = text(i..<(i + 1))
                declarations.append(current)
                current = CSSDeclaration()
                start = i + 1
            }
            i += 1
        }
        guard depth == 0 else { return nil }
        current.text = text(start..<count)
        declarations.append(current)
        return declarations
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
        Self.serializeSrcset(Self.parseSrcset(srcset).filter { candidate in
            Self.isAllowedURL(candidate.url, allowRasterData: true)
        })
    }

    private static func serializeSrcset(_ candidates: [(url: String, descriptor: String?)]) -> String {
        candidates.map { candidate in
            candidate.descriptor.map { "\(candidate.url) \($0)" } ?? candidate.url
        }.joined(separator: ", ")
    }

    /// Splits `srcset` as HTML does: a URL runs to ASCII whitespace, commas and all, except that
    /// commas at its end close the candidate. A candidate with a descriptor other than a width or
    /// density is left out.
    internal static func parseSrcset(_ srcset: String) -> [(url: String, descriptor: String?)] {
        var results: [(url: String, descriptor: String?)] = []
        let scalars = Array(srcset.unicodeScalars)
        let count = scalars.count
        let whitespace = CharacterSet(charactersIn: " \t\n\r\u{0C}")
        var i = 0

        func text(_ range: Range<Int>) -> String {
            String(String.UnicodeScalarView(scalars[range]))
        }

        while i < count {
            while i < count && (whitespace.contains(scalars[i]) || scalars[i] == ",") {
                i += 1
            }
            let urlStart = i
            while i < count && !whitespace.contains(scalars[i]) {
                i += 1
            }
            var urlEnd = i
            while urlEnd > urlStart && scalars[urlEnd - 1] == "," {
                urlEnd -= 1
            }
            guard urlEnd > urlStart else { continue }
            var descriptor = ""
            if urlEnd == i {
                let descriptorStart = i
                while i < count && scalars[i] != "," {
                    i += 1
                }
                descriptor = text(descriptorStart..<i).trimmingCharacters(in: whitespace)
            }
            if descriptor.isEmpty {
                results.append((url: text(urlStart..<urlEnd), descriptor: nil))
            } else if descriptor.range(of: #"^([0-9]+w|([0-9]+|[0-9]*\.[0-9]+)x)$"#, options: .regularExpression) != nil {
                results.append((url: text(urlStart..<urlEnd), descriptor: descriptor))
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
        let safeURLs = sanitizeCSSURLs(noImports) { isAllowedURL($0, allowRasterData: true) }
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
        if sanitized.unicodeScalars.contains("<") {
            return sanitized.replacingOccurrences(of: "<", with: "\\3c ", options: .literal)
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
        guard css.containsBytes("/*"), css.contains("/*") else { return css }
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

    // Without a `\` there are no escapes to see through, so each pass below first looks for the bytes
    // it can't act without. Most style attributes have none of them.

    private static func stripCSSAtImports(_ css: String) -> String {
        guard css.utf8.contains(where: { $0 == UInt8(ascii: "@") || $0 == UInt8(ascii: "\\") }) else { return css }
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

    private static func sanitizeCSSURLs(_ css: String, allows: (String) -> Bool) -> String {
        guard css.utf8.contains(UInt8(ascii: "\\")) || css.containsBytes("url", ignoringASCIICase: true) else { return css }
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
                // As CSS reads it: a quoted URL ends at its closing quote, an unquoted one at the
                // first `)`, and neither at a character written as an escape.
                func isLiteral(_ index: Int, _ scalar: UnicodeScalar) -> Bool {
                    scalars[index] == scalar && scratch.sourceRanges[index].count == 1
                }
                var j = openParen + 1
                while j < count && isCSSWhitespaceScalar(scalars[j]) {
                    j += 1
                }
                if j < count, let quote = ["\"", "'"].first(where: { isLiteral(j, $0) }) {
                    j += 1
                    while j < count && !isLiteral(j, quote) && !isLiteral(j, "\n") {
                        j += 1
                    }
                }
                while j < count && !isLiteral(j, ")") {
                    j += 1
                }

                let inner = String(String.UnicodeScalarView(scalars[(openParen + 1)..<min(j, count)]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

                let endIdx = min(j + 1, count)
                if !allows(inner) {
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

    private static let legacyCSSExecPatterns: [NSRegularExpression] = [
        #"(?i)expression\s*\([^)]*\)"#,
        #"(?i)-moz-binding\s*:[^;}\n]*;?"#,
        #"(?i)\bbehavior\s*:[^;}\n]*;?"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func stripLegacyCSSExec(_ css: String) -> String {
        // Outside ASCII the patterns' case folding reaches further (`ſ` is an `s`), so they decide.
        guard !css.isAllASCII || css.utf8.contains(UInt8(ascii: "\\"))
            || css.containsBytes("expression", ignoringASCIICase: true)
            || css.containsBytes("-moz-binding", ignoringASCIICase: true)
            || css.containsBytes("behavior", ignoringASCIICase: true)
        else { return css }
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

        let fullNSRange = NSRange(location: 0, length: decoded.utf16.count)
        var edits: [(range: Range<Int>, replacement: String)] = []

        for regex in legacyCSSExecPatterns {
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
