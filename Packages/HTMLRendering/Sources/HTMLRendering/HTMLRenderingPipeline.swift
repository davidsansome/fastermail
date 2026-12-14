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
        let sanitizer = HTMLSanitizer(
            proxyBaseURL: allowRemoteProxy ? imageProxyRewriter?.proxyBaseURL : nil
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

        // Detect whether safe remote images remain after tracker stripping.
        let hasRemoteImages = Self.containsRemoteImageURLs(trackerResult.html)

        // Stage 4: Rewrite remaining safe remote images through the signed image proxy (when enabled).
        let afterProxy: String
        if allowRemoteProxy, let rewriter = imageProxyRewriter {
            afterProxy = rewriter.rewriteHTML(
                trackerResult.html,
                now: options.now,
                trackerStripper: effectiveStripper
            )
        } else {
            afterProxy = trackerResult.html
        }

        // Stage 5: Apply Dark Mode detection / styling (preserving CSP as first element of <head>).
        let darkResult = darkModeStyler.apply(
            to: afterProxy,
            isDarkMode: options.isDarkMode,
            forceLightMode: options.forceLightMode
        )

        // Stage 6: Ensure responsive viewport meta (inserted after CSP so CSP stays first).
        let finalHTML = options.injectViewportMeta
            ? Self.ensureViewportMetaAfterCSP(darkResult.html)
            : darkResult.html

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

    // MARK: - Helpers

    private static func containsRemoteImageURLs(_ html: String) -> Bool {
        let tokens = HTMLTokenizer.tokenize(html)
        for token in tokens {
            guard case .startTag(let name, let attrs, _) = token else { continue }
            for attr in attrs {
                guard let val = attr.value?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
                let lower = val.lowercased()
                if (name == "img" || name == "source" || name == "input") && attr.name == "src" {
                    if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") {
                        return true
                    }
                } else if attr.name == "background" || attr.name == "poster" {
                    if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") {
                        return true
                    }
                } else if attr.name == "srcset" {
                    let candidates = HTMLSanitizer.parseSrcset(val)
                    if candidates.contains(where: {
                        let c = $0.url.lowercased()
                        return c.hasPrefix("http://") || c.hasPrefix("https://") || c.hasPrefix("//")
                    }) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func ensureViewportMetaAfterCSP(_ html: String) -> String {
        var tokens = HTMLTokenizer.tokenize(html)
        let hasViewport = tokens.contains { token in
            guard case .startTag(let name, let attrs, _) = token, name == "meta" else {
                return false
            }
            return attrs.contains { $0.name == "name" && $0.value?.lowercased() == "viewport" }
        }
        guard !hasViewport else { return html }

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
            return html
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
        return HTMLTokenizer.serialize(tokens)
    }
}
