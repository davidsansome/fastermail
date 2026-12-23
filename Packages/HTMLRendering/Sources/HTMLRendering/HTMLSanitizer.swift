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

    // Attributes whose values are URLs that must pass scheme validation. Those that load images are in
    // `filter(_:of:css:keeps:)`.
    private static let navigationURLAttributes: Set<String> = [
        "href", "cite", "data", "codebase", "xlink:href"
    ]

    // Attributes unconditionally removed from every element.
    private static let strippedAttributes: Set<String> = [
        "ping", "srcdoc", "formaction", "action", "dynsrc", "lowsrc", "fscommand", "seeksegmenttime"
    ]

    // All that `<style>` keeps: what decides whether it applies, and the `id` the app's own go by.
    private static let styleElementAttributes: Set<String> = ["type", "media", "title", "id"]

    // Attributes that never load anything, whatever address is in them. See `loadsNothing`.
    private static let inertAttributes: Set<String> = [
        "alt", "title", "name", "id", "class", "value", "content", "summary", "label", "placeholder", "abbr",
        "cite", "longdesc", "usemap", "rel", "target", "download", "lang", "originalsrc",
        "profile", "prefix", "vocab", "typeof", "property", "resource", "about", "itemtype", "itemid", "itemprop",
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
                let safeAttrs = Self.sanitizeAttributes(attributes, of: name)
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

                let safeAttrs = Self.sanitizeAttributes(attributes, of: name)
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
        var holdback = Holdback()
        let tokens = HTMLTokenizer.tokenize(html).compactMap { token -> HTMLToken? in
            // Never CSS that wasn't checked: see `sanitize`.
            switch token {
            case .startTag(name: "style", _, _), .endTag(name: "style"): return nil
            default: break
            }
            guard let element = token.element else { return token }
            let plain = element.attributes.filter { attr in
                // `<body>`'s become CSS in the shadow root, so only a plain colour may pass.
                // By code points: some letters join the character after them, `(` or `;` too.
                guard attr.name == "bgcolor" || attr.name == "text", let value = attr.value else { return true }
                return value.unicodeScalars.allSatisfy {
                    $0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "#" || $0 == " "
                }
            }
            let kept = filter(plain, of: element.name, css: { holdback.filterCSS($0).css }, keeps: { holdback.keeps($0) })
            if case .rawTextElement("style", _, let content) = token {
                return .rawTextElement(name: "style", attributes: kept, content: holdback.filterCSS(content).css)
            }
            return token.withAttributes(kept)
        }
        return (HTMLTokenizer.serialize(tokens), holdback.held)
    }

    /// Decides what stays while remote images are held back, and notes whether any was.
    private struct Holdback {
        private(set) var held = false

        mutating func keeps(_ address: String) -> Bool {
            let url = String(address.unicodeScalars.filter { $0.value > 0x20 }).lowercased()
            if url.hasPrefix("data:") || url.hasPrefix("cid:") || url.hasPrefix("fastermail-cid:") {
                return true
            }
            if url.hasBytePrefix("http:") || url.hasBytePrefix("https:") || url.hasBytePrefix("//") || url.hasBytePrefix("\\") {
                held = true
            }
            return false
        }

        /// Drops every CSS declaration that could fetch something that isn't local. This fails closed: a
        /// declaration that could fetch and whose meaning isn't plain (an escape, `var()`, a bad string
        /// or URL) goes whole.
        mutating func filterCSS(_ css: String) -> (css: String, dropped: Bool) {
            // Every way to fetch needs a `(`, written out or escaped.
            guard css.utf8.contains(where: { $0 == UInt8(ascii: "(") || $0 == UInt8(ascii: "\\") }) else { return (css, false) }
            let tokens = CSSTokenizer.tokenize(css)
            let bytes = Array(css.utf8)
            func text(_ range: Range<Int>) -> String {
                guard let first = range.first, let last = range.last else { return "" }
                return String(decoding: bytes[tokens[first].range.lowerBound..<tokens[last].range.upperBound], as: UTF8.self)
            }
            // A string left open has swallowed whatever follows it, which may have been meant to fetch.
            func isUnclosed(_ token: CSSToken) -> Bool {
                token.kind == .string
                    && (token.range.count < 2 || bytes[token.range.lowerBound] != bytes[token.range.upperBound - 1])
            }
            var out = ""
            var dropped = false
            for part in tokens.split(tokens.indices, at: { $0.kind == .delim(";") || $0.kind == .delim("{") || $0.kind == .delim("}") }) {
                let declaration = tokens[part.tokens]
                let source = text(part.tokens)
                var stays = true
                if declaration.contains(where: { isFetching($0) || isUnclosed($0) }) {
                    // Every address is looked at, so that `held` sees them all.
                    for token in declaration where token.kind == .url || token.kind == .string {
                        if !keeps(token.value) { stays = false }
                    }
                    if source.utf8.contains(UInt8(ascii: "\\"))
                        || declaration.contains(where: { $0.kind == .badString || $0.kind == .badURL || isSubstitution($0) }) {
                        stays = false
                        // What such a declaration would load isn't known, only what is written in it.
                        if namesRemoteAddress(source) { held = true }
                    }
                }
                if stays { out += source } else { dropped = true }
                if let separator = part.separator { out += text(separator..<(separator + 1)) }
            }
            return (out, dropped)
        }
    }

    // MARK: - The Last Check

    /// Holds the finished document to the policy, whatever happened to it on the way: a style or
    /// attribute that could load what sanitizing (and, if `holdingImages`, holding back) would have
    /// removed is dropped. `held` says whether a remote image went with one.
    ///
    /// It judges what the tokens mean and never compares text with what sanitizing would write, or a
    /// harmless difference (a comment, a space) would cost ordinary mail a whole style sheet.
    static func enforcingPolicy(in tokens: inout [HTMLToken], holdingImages: Bool) -> (dropped: Bool, held: Bool) {
        var dropped = false
        var holdback = Holdback()
        func passes(_ css: String) -> Bool {
            // Every fetch is written with a `(`, an `@` or an escape.
            guard css.utf8.contains(where: { $0 == UInt8(ascii: "(") || $0 == UInt8(ascii: "@") || $0 == UInt8(ascii: "\\") }) else {
                return true
            }
            // First, so that `held` hears of it even if the style goes for something else.
            let losesImage = holdingImages && holdback.filterCSS(css).dropped
            return !losesImage && !cleaningCSS(css).foundForbidden
        }

        tokens = tokens.compactMap { token -> HTMLToken? in
            guard let element = token.element else { return token }
            // A literal `<` could end the element.
            if case .rawTextElement("style", _, let content) = token,
               content.utf8.contains(UInt8(ascii: "<")) || !passes(content) {
                dropped = true
                return nil
            }
            guard !element.attributes.isEmpty else { return token }
            let kept = filter(element.attributes, of: element.name, css: { passes($0) ? $0 : nil }) {
                isAllowedURL($0, allowRasterData: true) && (!holdingImages || holdback.keeps($0))
            }
            guard kept != element.attributes else { return token }
            dropped = true
            return token.withAttributes(kept)
        }
        return (dropped, holdback.held)
    }

    /// The same for a whole document, which is returned as it was if nothing is dropped.
    public static func enforcingPolicy(in html: String, holdingImages: Bool) -> (html: String, held: Bool) {
        var tokens = HTMLTokenizer.tokenize(html)
        let outcome = enforcingPolicy(in: &tokens, holdingImages: holdingImages)
        return (outcome.dropped ? HTMLTokenizer.serialize(tokens) : html, outcome.held)
    }

    /// Whether a remote address is written anywhere in a value that couldn't be read for certain.
    private static func namesRemoteAddress(_ value: String) -> Bool {
        // Nearly every value has none of these.
        guard value.utf8.contains(where: { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: "\\") }) else {
            return false
        }
        // URLs are read without the whitespace in them, and CSS strings without a `\` before a newline.
        let text = String(CSSTokenizer.decodingEscapes(value).unicodeScalars.filter { $0.value > 0x20 && $0 != "\\" })
        // `https:a.example` is one too.
        return text.containsBytes("//") || text.containsBytes("http:", ignoringASCIICase: true)
            || text.containsBytes("https:", ignoringASCIICase: true)
    }

    private static func isFetching(_ token: CSSToken) -> Bool {
        switch token.kind {
        case .url, .badURL: true
        case .function: token.name == "url" || takesAddressStrings(token.name)
        default: false
        }
    }

    /// Functions whose string arguments are addresses.
    private static func takesAddressStrings(_ function: String) -> Bool {
        function == "image" || function == "src" || function.hasByteSuffix("image-set")
    }

    /// Functions that put in text from somewhere else, which could be an address.
    private static func isSubstitution(_ token: CSSToken) -> Bool {
        token.kind == .function && ["var", "attr", "env"].contains(token.name)
    }

    // MARK: - Attribute & Tag Filtering

    private func shouldStripMeta(attributes: [HTMLAttribute]) -> Bool {
        for attr in attributes where attr.name == "http-equiv" {
            let val = (attr.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["refresh", "content-security-policy", "set-cookie", "x-dns-prefetch-control"].contains(val) {
                return true
            }
        }
        return false
    }

    private static func sanitizeAttributes(_ attributes: [HTMLAttribute], of element: String) -> [HTMLAttribute] {
        filter(attributes, of: element, css: { css in
            let safeCSS = sanitizeCSS(css)
            return safeCSS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : safeCSS
        }, keeps: { isAllowedURL($0, allowRasterData: true) })
    }

    /// The one place that knows what each attribute can load, for sanitizing, holding back images and the
    /// last check alike. An image's address stays if `keeps` says so, a style as `css` returns it. An
    /// attribute not known to be harmless never keeps a remote address, whether images load or not.
    private static func filter(
        _ attributes: [HTMLAttribute], of element: String, css: (String) -> String?, keeps: (String) -> Bool
    ) -> [HTMLAttribute] {
        attributes.compactMap { attr in
            let name = attr.name
            // Event handlers (onclick, onerror, onload, onmouseover, etc.) go whatever they are called.
            if name.hasBytePrefix("on") || strippedAttributes.contains(name)
                || (element == "style" && !styleElementAttributes.contains(name)) {
                return nil
            }
            switch name {
            case "style":
                return attr.value.flatMap(css).map { HTMLAttribute(name: name, value: $0) }
            case "srcset":
                // Written back from what was checked, so WebKit can't find another URL in it.
                let kept = parseSrcset(attr.value ?? "").filter { keeps($0.url) }
                return kept.isEmpty ? nil : HTMLAttribute(name: name, value: serializeSrcset(kept))
            case "src", "background", "poster":
                return attr.value.map(keeps) == true ? attr : nil
            default:
                if navigationURLAttributes.contains(name) {
                    guard let url = attr.value, isAllowedURL(url, allowRasterData: false) else { return nil }
                }
                guard let value = attr.value else { return attr }
                return loadsNothing(name, on: element) || !namesRemoteAddress(value) ? attr : nil
            }
        }
    }

    private static func loadsNothing(_ attribute: String, on element: String) -> Bool {
        // Followed when tapped. On other elements it does nothing, or loads what it names.
        if attribute == "href" { return element == "a" || element == "area" }
        return inertAttributes.contains(attribute) || attribute.hasBytePrefix("data-")
            || attribute.hasBytePrefix("aria-") || attribute.hasBytePrefix("xmlns")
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
        // By code points: a combining mark after the `:` mustn't hide it (see `String.hasBytePrefix`).
        let scalars = normalized.unicodeScalars
        if let colonIndex = scalars.firstIndex(of: ":") {
            let beforeColon = scalars[..<colonIndex]
            let isRelativePath = beforeColon.contains("/") || beforeColon.contains("?") || beforeColon.contains("#")
            if !isRelativePath {
                let scheme = String(String.UnicodeScalarView(beforeColon))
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
        cleaningCSS(rawCSS).css
    }

    /// `foundForbidden` says whether anything was removed that isn't harmless in itself.
    private static func cleaningCSS(_ rawCSS: String, isSheet: Bool = false) -> (css: String, foundForbidden: Bool) {
        // Nothing to remove takes a comment, an `@`, a `(`, a property name or an escape, and most
        // style attributes have none of them.
        guard !rawCSS.isAllASCII
            || rawCSS.utf8.contains(where: { $0 == UInt8(ascii: "@") || $0 == UInt8(ascii: "(") || $0 == UInt8(ascii: "\\") })
            || rawCSS.containsBytes("/*")
            || rawCSS.containsBytes("-moz-binding", ignoringASCIICase: true)
            || rawCSS.containsBytes("behavior", ignoringASCIICase: true)
            || (isSheet && (rawCSS.containsBytes("<!--") || rawCSS.containsBytes("-->")))
        else { return (rawCSS, false) }

        let tokens = CSSTokenizer.tokenize(rawCSS)
        let bytes = Array(rawCSS.utf8)
        // Only functions ask anything of their blocks.
        let blocks = tokens.contains { $0.kind == .function } ? blocks(of: tokens) : []
        let ignoredMarkers = isSheet && tokens.contains { $0.kind == .htmlComment } ? ignoredMarkers(in: tokens) : []
        // What is kept is copied a run at a time, when something after it goes. Most CSS loses nothing.
        var out: [UInt8] = []
        var copied = 0
        var removed = false
        var foundForbidden = false
        /// The token last kept, by its index, or `-1` for a `none` written in place of one.
        var last: Int?
        var i = 0

        /// Call for each thing that stays, before it is written.
        func keep(_ kind: CSSToken.Kind, as index: Int) {
            // What stood on either side of something removed must not now read as one token, so an empty
            // comment goes between them. Not decided by their bytes: an escape may end in a space, and
            // takes up one that comes to follow it. It is left out only where the two can't join.
            if removed {
                if let last, !isSealed(last < 0 ? .ident : tokens[last].kind), !isSeparator(kind),
                   kind != .whitespace || (last >= 0 && bytes[tokens[last].range].contains(UInt8(ascii: "\\"))) {
                    out.append(contentsOf: "/**/".utf8)
                }
                removed = false
            }
            last = index
        }

        /// Takes out the tokens from here to `end`.
        func remove(to end: Int, isHarmless: Bool = false) {
            out.append(contentsOf: bytes[copied..<tokens[i].range.lowerBound])
            copied = end < tokens.count ? tokens[end].range.lowerBound : bytes.count
            removed = true
            if !isHarmless { foundForbidden = true }
            i = end
        }

        func replaceWithNone(to end: Int) {
            out.append(contentsOf: bytes[copied..<tokens[i].range.lowerBound])
            copied = tokens[i].range.lowerBound
            keep(.ident, as: -1)
            out.append(contentsOf: "none".utf8)
            // Nothing more is copied: `copied` is at this token.
            remove(to: end)
        }

        while i < tokens.count {
            let token = tokens[i]
            switch token.kind {
            case .comment:
                remove(to: i + 1, isHarmless: true)
                continue
            case .htmlComment where ignoredMarkers.contains(i):
                remove(to: i + 1, isHarmless: true)
                continue
            case .htmlComment where isSheet && bytes[token.range.lowerBound] == UInt8(ascii: "<"):
                // Part of a rule, which it makes invalid. A `-->` does the same without a `<`.
                remove(to: i + 1, isHarmless: true)
                keep(.htmlComment, as: i - 1)
                out.append(contentsOf: "-->".utf8)
                continue
            case .atKeyword where token.name == "import":
                remove(to: end(ofStatementFrom: i + 1, in: tokens))
                continue
            // No browser reads an escaped or split `@` as an at-rule's, but nothing good writes one.
            case .ident where token.name == "@import":
                remove(to: end(ofStatementFrom: i + 1, in: tokens))
                continue
            case .delim("@"):
                var word = i + 1
                while word < tokens.count && tokens[word].kind == .comment {
                    word += 1
                }
                if word < tokens.count && tokens[word].kind == .ident && tokens[word].name == "import" {
                    remove(to: end(ofStatementFrom: word + 1, in: tokens))
                } else {
                    // A stray `@` means nothing, and could come to stand before an `import` once what
                    // is between them has gone.
                    remove(to: i + 1, isHarmless: true)
                }
                continue
            case .url where !isAllowedURL(token.value, allowRasterData: true), .badURL:
                replaceWithNone(to: i + 1)
                continue
            case .function:
                // IE's case folding reached further than CSS's: `ſ` is an `s`.
                if folded(token.value) == "expression" {
                    remove(to: blocks[i].end)
                    continue
                }
                if token.name == "url" || takesAddressStrings(token.name) {
                    if !blocks[i].allowsAddresses {
                        replaceWithNone(to: blocks[i].end)
                        continue
                    }
                }
            case .ident where ["behavior", "-moz-binding"].contains(folded(token.value)):
                var colon = i + 1
                while colon < tokens.count && (tokens[colon].kind == .whitespace || tokens[colon].kind == .comment) {
                    colon += 1
                }
                if colon < tokens.count && tokens[colon].kind == .delim(":") {
                    remove(to: end(ofStatementFrom: colon + 1, in: tokens))
                    continue
                }
            default:
                break
            }
            keep(token.kind, as: i)
            i += 1
        }
        // Every removal moves `copied` on.
        guard copied > 0 else { return (rawCSS, false) }
        out.append(contentsOf: bytes[copied...])
        return (String(decoding: out, as: UTF8.self), foundForbidden)
    }

    /// The `<!--` and `-->` that CSS passes over: those between the rules of a sheet, not of a block in it
    /// (CSS Syntax 3 §5.4.1). Old mail tools, Word and Outlook among them, wrap whole sheets in a pair.
    private static func ignoredMarkers(in tokens: [CSSToken]) -> Set<Int> {
        var markers: Set<Int> = []
        var i = 0
        while i < tokens.count {
            switch tokens[i].kind {
            case .whitespace, .comment: i += 1
            case .htmlComment:
                markers.insert(i)
                i += 1
            default:
                // A rule, which ends with its block, or an at-rule with a `;` too.
                let isAtRule = tokens[i].kind == .atKeyword
                rule: while i < tokens.count {
                    switch tokens[i].kind {
                    case .delim("{"):
                        i = tokens.end(ofBlockAt: i)
                        break rule
                    case .delim(";") where isAtRule:
                        i += 1
                        break rule
                    case .function, .delim("("), .delim("["): i = tokens.end(ofBlockAt: i)
                    default: i += 1
                    }
                }
            }
        }
        return markers
    }

    private static func folded(_ name: String) -> String {
        name.isAllASCII ? name.asciiFastLowercased() : name.uppercased().lowercased()
    }

    /// Whether nothing that follows can change how a token of this kind was read.
    private static func isSealed(_ kind: CSSToken.Kind) -> Bool {
        switch kind {
        case .whitespace: true
        case .delim("{"), .delim("}"), .delim(";"), .delim(","), .delim(":"), .delim("("), .delim(")"), .delim("["), .delim("]"): true
        default: false
        }
    }

    /// Whether a token of this kind reads the same whatever comes before it.
    private static func isSeparator(_ kind: CSSToken.Kind) -> Bool {
        switch kind {
        case .delim("{"), .delim("}"), .delim(";"), .delim(","), .delim(":"), .delim(")"), .delim("]"): true
        default: false
        }
    }

    /// What the emit loop asks of the block a token opens.
    private struct Block {
        /// The index after what closes it.
        var end: Int
        /// Whether everything a `url()`, `image-set()` or the like can be asked to load is allowed. Inner
        /// functions of their own (`url()`, `type()`) answer for themselves.
        var allowsAddresses = true
    }

    /// Every block's answers, by the index of the token that opens it, found in one pass: asking each
    /// function to read to its own end is quadratic when they nest.
    private static func blocks(of tokens: [CSSToken]) -> [Block] {
        struct Open {
            let index: Int
            let closer: Unicode.Scalar
            /// The innermost `(` or function, whose arguments what is in here belongs to.
            let parentheses: Int?
            var strings = 0
            /// An address of its own that isn't allowed.
            var isRefused = false
            /// Something whose text isn't known (a bad string or URL, `var()`), which refuses every
            /// block around it too.
            var isUnreadable = false
        }
        var blocks = [Block](repeating: Block(end: tokens.count), count: tokens.count)
        var open: [Open] = []

        func close(_ frame: Open, end: Int) {
            let isURL = tokens[frame.index].kind == .function && tokens[frame.index].name == "url"
            // A quoted `url()` holds one string.
            blocks[frame.index] = Block(
                end: end, allowsAddresses: !frame.isRefused && !frame.isUnreadable && (!isURL || frame.strings == 1))
            if frame.isUnreadable, !open.isEmpty { open[open.count - 1].isUnreadable = true }
        }

        func push(_ index: Int, _ closer: Unicode.Scalar) {
            open.append(Open(index: index, closer: closer, parentheses: closer == ")" ? open.count : open.last?.parentheses))
        }

        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .function, .delim("("):
                if isSubstitution(token), !open.isEmpty { open[open.count - 1].isUnreadable = true }
                push(index, ")")
            case .delim("["): push(index, "]")
            case .delim("{"): push(index, "}")
            case .delim(let c) where c == open.last?.closer:
                let frame = open.removeLast()
                close(frame, end: index + 1)
            case .badString, .badURL:
                if !open.isEmpty { open[open.count - 1].isUnreadable = true }
            case .string:
                if let at = open.last?.parentheses {
                    open[at].strings += 1
                    if !isAllowedURL(token.value, allowRasterData: true) { open[at].isRefused = true }
                }
            default: break
            }
        }
        while let frame = open.popLast() {
            close(frame, end: tokens.count)
        }
        return blocks
    }

    /// The index after the `;` ending the statement or declaration at `start`, or of the `{` or `}`
    /// that ends it, which stays.
    private static func end(ofStatementFrom start: Int, in tokens: [CSSToken]) -> Int {
        var i = start
        while i < tokens.count {
            switch tokens[i].kind {
            case .delim(";"): return i + 1
            case .delim("{"), .delim("}"): return i
            case .function, .delim("("), .delim("["): i = tokens.end(ofBlockAt: i)
            default: i += 1
            }
        }
        return i
    }

    /// Sanitizes raw text for a `<style>` element, enforcing the raw-text HTML breakout barrier.
    /// Returns `nil` if the `<style>` block must be dropped entirely.
    private static func sanitizeStyleElementCSS(_ rawCSS: String) -> String? {
        // No `<!--` is left: one between rules goes, one in a rule is replaced, and a sheet with one in a
        // string or URL is dropped. Escaped `</style` or `<!--` payloads are, too.
        let sanitized = cleaningCSS(rawCSS, isSheet: true).css
        for text in [sanitized, CSSTokenizer.decodingEscapes(sanitized)]
        where text.containsBytes("</style", ignoringASCIICase: true) || text.containsBytes("<!--") {
            return nil
        }
        // Neutralize any remaining literal `<` so HTML parsing can never break out of `<style>`. That
        // changes how the CSS reads (`\<` becomes an escaped `\`), so it is sanitized again.
        if sanitized.unicodeScalars.contains("<") {
            return cleaningCSS(sanitized.replacingOccurrences(of: "<", with: "\\3c ", options: .literal), isSheet: true).css
        }
        return sanitized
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
