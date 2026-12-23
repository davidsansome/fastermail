import Foundation

/// Options controlling how a single email body is prepared by ``HTMLRenderingPipeline``.
public struct HTMLRenderOptions: Sendable, Equatable {
    /// Whether the app is currently displaying Dark Mode.
    public var isDarkMode: Bool
    /// Per-email user override forcing Light Mode even when Dark Mode is active.
    public var forceLightMode: Bool
    /// Whether safe (non-tracker) remote images should be loaded through the signed image proxy.
    public var loadRemoteImages: Bool
    /// Whether to inject a responsive `<meta name="viewport">` tag if one is absent (always placed after CSP).
    public var injectViewportMeta: Bool
    /// Reference timestamp used for weekly-bucket `exp` calculation in ``ImageProxyRewriter``.
    public var now: Date

    public init(
        isDarkMode: Bool = false,
        forceLightMode: Bool = false,
        loadRemoteImages: Bool = true,
        injectViewportMeta: Bool = true,
        now: Date = Date()
    ) {
        self.isDarkMode = isDarkMode
        self.forceLightMode = forceLightMode
        self.loadRemoteImages = loadRemoteImages
        self.injectViewportMeta = injectViewportMeta
        self.now = now
    }
}

/// Complete output of ``HTMLRenderingPipeline/render(_:options:)``.
public struct RenderedEmailHTML: Sendable, Equatable {
    /// Final defense-in-depth sanitized, tracker-stripped, image-proxied, dark-mode-styled HTML
    /// ready to load into a sandboxed ``PooledWebView``.
    public let html: String
    /// Number of tracking pixels / tracker images removed.
    public let blockedTrackerCount: Int
    /// Deduplicated tracker hostnames blocked (for the UI tracker pill).
    public let blockedDomains: [String]
    /// Whether the email contains remaining non-tracker remote `http://`/`https://` images.
    public let hasRemoteImages: Bool
    /// Whether the email natively declared `@media (prefers-color-scheme: dark)`.
    public let supportsNativeDarkMode: Bool
    /// Dark mode strategy applied to the rendered HTML.
    public let darkModeStrategy: DarkModeStrategy
    /// The CSP header value prepended as the first element of `<head>`.
    public let contentSecurityPolicy: String

    public init(
        html: String,
        blockedTrackerCount: Int,
        blockedDomains: [String],
        hasRemoteImages: Bool,
        supportsNativeDarkMode: Bool,
        darkModeStrategy: DarkModeStrategy,
        contentSecurityPolicy: String
    ) {
        self.html = html
        self.blockedTrackerCount = blockedTrackerCount
        self.blockedDomains = blockedDomains
        self.hasRemoteImages = hasRemoteImages
        self.supportsNativeDarkMode = supportsNativeDarkMode
        self.darkModeStrategy = darkModeStrategy
        self.contentSecurityPolicy = contentSecurityPolicy
    }
}

/// Orchestrates Fastermail's full defense-in-depth HTML email rendering pipeline:
///
/// 1. ``HTMLSanitizer`` — strips scripts, iframes, active tags, `on*` handlers, `<a ping>`,
///    dangerous URL schemes, CSS `@import`, and prepends strict CSP as the very first `<head>` element.
/// 2. ``CIDURLUtility`` — rewrites `cid:` inline references to `fastermail-cid://`.
/// 3. ``TrackerStripper`` — removes known tracker domains and heuristic spy pixels (`1x1`, hidden, `/open`, `/pixel`, `/track`, `/beacon`).
/// 4. ``ImageProxyRewriter`` — rewrites remaining safe remote image URLs to HMAC-signed weekly-bucket proxy URLs.
/// 5. ``DarkModeStyler`` — emits `<meta name="color-scheme">` or non-destructive dark adaptation CSS preserving images.
public struct HTMLRenderingPipeline: Sendable {
    public let imageProxyRewriter: ImageProxyRewriter?
    public let trackerStripper: TrackerStripper
    public let darkModeStyler: DarkModeStyler

    public init(
        imageProxyRewriter: ImageProxyRewriter? = nil,
        trackerStripper: TrackerStripper = TrackerStripper(),
        darkModeStyler: DarkModeStyler = DarkModeStyler()
    ) {
        self.imageProxyRewriter = imageProxyRewriter
        self.trackerStripper = trackerStripper
        self.darkModeStyler = darkModeStyler
    }

    /// Returns a matching ``ContentRuleListBuilder`` aligned with this pipeline's proxy configuration.
    public func contentRuleListBuilder(loadRemoteImages: Bool = true) -> ContentRuleListBuilder {
        ContentRuleListBuilder(
            proxyBaseURL: imageProxyRewriter?.proxyBaseURL,
            allowProxiedImages: loadRemoteImages && imageProxyRewriter != nil
        )
    }

    /// Runs the complete rendering pipeline on raw untrusted HTML email content.
    public func render(_ rawHTML: String, options: HTMLRenderOptions = HTMLRenderOptions()) -> RenderedEmailHTML {
        let allowRemoteProxy = options.loadRemoteImages && imageProxyRewriter != nil
        let allowDirectRemote = options.loadRemoteImages && imageProxyRewriter == nil
        let sanitizer = HTMLSanitizer(
            proxyBaseURL: allowRemoteProxy ? imageProxyRewriter?.proxyBaseURL : nil,
            allowDirectRemoteImages: allowDirectRemote
        )

        // Stage 1: Sanitize dangerous elements, attributes, URLs, CSS, and prepend CSP first in <head>.
        let sanitized = sanitizer.sanitize(rawHTML)

        // Stage 2: Rewrite `cid:` inline references to `fastermail-cid://`.
        let withCIDs = CIDURLUtility.rewriteCIDReferences(in: sanitized)

        // Stage 3: Strip known email trackers & spy pixels (including inbound `/img` proxy-wrapped trackers).
        let effectiveStripper = TrackerStripper(
            extraTrackerDomains: trackerStripper.extraTrackerDomains,
            proxyBaseURL: imageProxyRewriter?.proxyBaseURL ?? trackerStripper.proxyBaseURL
        )
        let trackerResult = effectiveStripper.strip(withCIDs)

        // While images are held back, whether there are any is known from what was removed.
        var hasRemoteImages = options.loadRemoteImages && Self.containsRemoteImageURLs(trackerResult.html)

        // Stage 4: Rewrite remaining safe remote images through the signed image proxy (when enabled).
        let afterProxy: String
        if allowRemoteProxy, let rewriter = imageProxyRewriter {
            afterProxy = rewriter.rewriteHTML(
                trackerResult.html,
                now: options.now,
                trackerStripper: effectiveStripper
            )
        } else if options.loadRemoteImages {
            afterProxy = trackerResult.html
        } else {
            (afterProxy, hasRemoteImages) = HTMLSanitizer.holdingBackRemoteImages(in: trackerResult.html)
        }

        // Stage 5: Apply Dark Mode detection / styling (preserving CSP as first element of <head>).
        let darkResult = darkModeStyler.apply(
            to: afterProxy,
            isDarkMode: options.isDarkMode,
            forceLightMode: options.forceLightMode
        )

        // Stage 6: The last word on what may load, after everything that rewrites it.
        var finished = HTMLTokenizer.tokenize(darkResult.html)
        let check = HTMLSanitizer.enforcingPolicy(in: &finished, holdingImages: !options.loadRemoteImages)
        hasRemoteImages = hasRemoteImages || check.held

        // Stage 7: Ensure responsive viewport meta (inserted after CSP so CSP stays first).
        let addedViewport = options.injectViewportMeta && Self.ensureViewportMetaAfterCSP(&finished)
        let finalHTML = check.dropped || addedViewport ? HTMLTokenizer.serialize(finished) : darkResult.html

        return RenderedEmailHTML(
            html: finalHTML,
            blockedTrackerCount: trackerResult.blockedTrackerCount,
            blockedDomains: trackerResult.blockedDomains,
            hasRemoteImages: hasRemoteImages,
            supportsNativeDarkMode: darkResult.supportsNativeDarkMode,
            darkModeStrategy: darkResult.strategy,
            contentSecurityPolicy: sanitizer.contentSecurityPolicy
        )
    }

    /// Convenience helper for wrapping a plain-text-only email into safe, dark-mode-aware HTML
    /// if the caller chooses to display it in a WebView.
    public func renderPlainText(_ plainText: String, options: HTMLRenderOptions = HTMLRenderOptions()) -> RenderedEmailHTML {
        let escaped = HTMLTokenizer.escapeHTMLText(plainText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let html = """
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8"></head>
        <body style="margin:0;padding:12px;font-family:-apple-system,BlinkMacSystemFont,sans-serif;font-size:15px;line-height:1.5;white-space:pre-wrap;word-wrap:break-word;">\(escaped)</body>
        </html>
        """
        return render(html, options: options)
    }

    /// Extracts `<style>` blocks and `<body>` inner content from a sanitized email document so it
    /// can be safely embedded inside Declarative Shadow DOM (`<template shadowrootmode="open">`).
    /// Strips any `<template>` / `</template>` tags so untrusted email HTML cannot break out of
    /// the shadow root into surrounding thread chrome.
    public static func extractShadowRootFragment(
        from sanitizedDocument: String,
        isDarkMode: Bool,
        forceLightMode: Bool,
        loadRemoteImages: Bool = false
    ) -> String {
        let tokens = HTMLTokenizer.tokenize(sanitizedDocument)
        var headStyles: [HTMLToken] = []
        var bodyTokens: [HTMLToken] = []
        var bodyAttrs: [HTMLAttribute] = []
        var insideHead = false
        var sawBodyTag = false

        for token in tokens {
            switch token {
            case .doctype:
                continue
            case .startTag(let name, let attrs, let selfClosing):
                if name == "html" { continue }
                if name == "head" {
                    insideHead = !selfClosing
                    continue
                }
                if name == "body" {
                    sawBodyTag = true
                    bodyAttrs = attrs
                    continue
                }
                if name == "meta" { continue }
                if insideHead { continue }
                if name == "template" { continue }
                bodyTokens.append(token)
            case .endTag(let name):
                if name == "html" { continue }
                if name == "head" { insideHead = false; continue }
                if name == "body" { continue }
                if name == "template" { continue }
                if insideHead { continue }
                bodyTokens.append(token)
            case .rawTextElement(let name, let attrs, let content) where name == "style":
                let isDarkStyle = attrs.contains { $0.name == "id" && $0.value == "fastermail-dark-mode" }
                var adjustedCSS = isDarkStyle
                    ? content
                        .replacingOccurrences(of: ":root {", with: ":host, .fm-email-root {")
                        .replacingOccurrences(of: "html, body {", with: ":host, .fm-email-root {")
                    : rewriteRootSelectorsForShadowDOM(content)
                adjustedCSS = neutralizeTemplateClose(adjustedCSS, forCSS: true)
                let styleToken = HTMLToken.rawTextElement(name: "style", attributes: attrs, content: adjustedCSS)
                if insideHead || !sawBodyTag {
                    headStyles.append(styleToken)
                } else {
                    bodyTokens.append(styleToken)
                }
            default:
                if insideHead { continue }
                bodyTokens.append(token)
            }
        }

        // Map legacy `<body bgcolor="..." text="...">` and `style` onto `.fm-email-root` inline style
        // so newsletters styling `<body>` render faithfully inside Declarative Shadow DOM.
        var rootAttrs: [HTMLAttribute] = [HTMLAttribute(name: "class", value: "fm-email-root")]
        var legacyBodyStyleParts: [String] = []
        var existingBodyStyle: String? = nil
        for attr in bodyAttrs {
            switch attr.name {
            case "dir":
                rootAttrs.append(attr)
            case "bgcolor":
                if let val = attr.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                    legacyBodyStyleParts.append("background-color: \(val)")
                }
            case "text":
                if let val = attr.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                    legacyBodyStyleParts.append("color: \(val)")
                }
            case "style":
                if let val = attr.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                    existingBodyStyle = val
                }
            default:
                break
            }
        }
        if let existingBodyStyle {
            legacyBodyStyleParts.append(existingBodyStyle)
        }
        if !legacyBodyStyleParts.isEmpty {
            rootAttrs.append(HTMLAttribute(name: "style", value: legacyBodyStyleParts.joined(separator: "; ")))
        }

        var outputTokens: [HTMLToken] = headStyles
        if isDarkMode && forceLightMode {
            outputTokens.append(
                .rawTextElement(
                    name: "style",
                    attributes: [HTMLAttribute(name: "id", value: "fastermail-shadow-light")],
                    content: ":host, .fm-email-root { color-scheme: only light !important; background-color: #ffffff !important; color: #161b22 !important; }"
                )
            )
        }
        outputTokens.append(.startTag(name: "div", attributes: rootAttrs, selfClosing: false))
        outputTokens.append(contentsOf: bodyTokens)
        outputTokens.append(.endTag(name: "div"))

        // Rewriting selectors and making a style out of `<body>`'s attributes changes CSS again.
        _ = HTMLSanitizer.enforcingPolicy(in: &outputTokens, holdingImages: !loadRemoteImages)

        return neutralizeTemplateClose(HTMLTokenizer.serialize(outputTokens), forCSS: false)
    }

    /// Rewrites standalone `html` and `body` CSS type selectors to `.fm-email-root` so author
    /// `<style>` rules targeting `body { ... }` apply faithfully inside Declarative Shadow DOM.
    private static func rewriteRootSelectorsForShadowDOM(_ css: String) -> String {
        guard css.range(of: #"(?i)\b(?:html|body)\b"#, options: .regularExpression) != nil else {
            return css
        }
        // Match `html` or `body` only when preceded by start-of-string, `{`, `}`, `,`, `;`, or whitespace
        // (never `.body`, `#body`, `tbody`, or `body-text`) and followed by selector punctuation/whitespace.
        return css.replacingOccurrences(
            of: #"(?i)(^|[{},;\s])(?:html|body)(?=[\s{,.:#\[])"#,
            with: "$1.fm-email-root",
            options: .regularExpression
        )
    }

    private static let templateTag = try! NSRegularExpression(pattern: #"(?i)<(\s*(?:/\s*)?template\b)"#)

    /// Escapes `<` in any `</template` or `<template` sequence (looping until stable) so nested
    /// reassembly payloads like `</tem</template>plate>` can never break out of `<template shadowrootmode="open">`.
    private static func neutralizeTemplateClose(_ raw: String, forCSS: Bool) -> String {
        // Run over the whole document, and nearly no email says "template".
        guard raw.containsBytes("template", ignoringASCIICase: true) else { return raw }
        let replacement = forCSS ? "\\\\3c $1" : "&lt;$1"
        var current = raw
        // Not `range(of:)`, which misses a match that starts inside a character.
        while current.hasMatch(of: templateTag) {
            let next = templateTag.stringByReplacingMatches(
                in: current, range: NSRange(location: 0, length: current.utf16.count), withTemplate: replacement)
            if next == current { break }
            current = next
        }
        return current
    }

    // MARK: - Helpers

    private static func containsRemoteImageURLs(_ html: String) -> Bool {
        let tokens = HTMLTokenizer.tokenize(html)
        for token in tokens {
            guard case .startTag(let name, let attrs, _) = token else { continue }
            for attr in attrs {
                guard let val = attr.value?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
                let lower = val.lowercased()
                if (name == "img" || name == "source" || name == "input") && attr.name == "src" {
                    if lower.hasBytePrefix("http://") || lower.hasBytePrefix("https://") || lower.hasBytePrefix("//") {
                        return true
                    }
                } else if attr.name == "background" || attr.name == "poster" {
                    if lower.hasBytePrefix("http://") || lower.hasBytePrefix("https://") || lower.hasBytePrefix("//") {
                        return true
                    }
                } else if attr.name == "srcset" {
                    let candidates = HTMLSanitizer.parseSrcset(val)
                    if candidates.contains(where: {
                        let c = $0.url.lowercased()
                        return c.hasBytePrefix("http://") || c.hasBytePrefix("https://") || c.hasBytePrefix("//")
                    }) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Returns whether it added one.
    private static func ensureViewportMetaAfterCSP(_ tokens: inout [HTMLToken]) -> Bool {
        let hasViewport = tokens.contains { token in
            guard case .startTag(let name, let attrs, _) = token, name == "meta" else {
                return false
            }
            return attrs.contains { $0.name == "name" && $0.value?.lowercased() == "viewport" }
        }
        guard !hasViewport else { return false }

        guard let headIndex = tokens.firstIndex(where: {
            if case .startTag(let name, _, let selfClosing) = $0 { return name == "head" && !selfClosing }
            return false
        }), tokens[..<headIndex].allSatisfy({ token in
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
        }) else {
            return false
        }

        var insertAt = headIndex + 1
        var firstNonWhitespace = insertAt
        while firstNonWhitespace < tokens.count,
              case .text(let s) = tokens[firstNonWhitespace],
              s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            firstNonWhitespace += 1
        }
        // Always keep CSP <meta> as the very first element in <head>.
        if firstNonWhitespace < tokens.count,
           case .startTag(let name, let attrs, _) = tokens[firstNonWhitespace],
           name == "meta",
           attrs.contains(where: { $0.name == "http-equiv" && $0.value?.lowercased() == "content-security-policy" }) {
            insertAt = firstNonWhitespace + 1
        }

        let viewportMeta = HTMLToken.startTag(
            name: "meta",
            attributes: [
                HTMLAttribute(name: "name", value: "viewport"),
                HTMLAttribute(name: "content", value: "width=device-width, initial-scale=1.0"),
            ],
            selfClosing: false
        )
        tokens.insert(viewportMeta, at: insertAt)
        return true
    }
}
