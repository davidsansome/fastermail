import DesignSystem
import Foundation
import HTMLRendering

// MARK: - Quoted Text Detection & Collapse

/// Thin adapter preserving the view-layer `QuotedTextExtraction` shape while delegating
/// all quote detection and trailing-only collapsing to `HTMLRendering.QuotedTextCollapser`.
struct QuotedTextExtraction: Sendable, Equatable {
    let hasQuotedText: Bool
    let collapsedBody: String
    let expandedBody: String
    let quotedBody: String?

    init(
        hasQuotedText: Bool,
        collapsedBody: String,
        expandedBody: String,
        quotedBody: String? = nil
    ) {
        self.hasQuotedText = hasQuotedText
        self.collapsedBody = collapsedBody
        self.expandedBody = expandedBody
        self.quotedBody = quotedBody
    }
}

enum QuotedTextProcessor {
    static func processHTML(
        _ rawHTML: String,
        subject: String? = nil,
        senderEmail: String? = nil,
        hasReplyHeader: Bool = false,
        priorMessages: [PriorThreadMessage] = []
    ) -> QuotedTextExtraction {
        let result = QuotedTextCollapser.collapseHTML(
            rawHTML,
            subject: subject,
            senderEmail: senderEmail,
            hasReplyHeader: hasReplyHeader,
            priorMessages: priorMessages
        )
        return QuotedTextExtraction(
            hasQuotedText: result.hasQuotedText,
            collapsedBody: result.collapsedHTML ?? rawHTML,
            expandedBody: result.expandedHTML ?? rawHTML,
            quotedBody: result.quotedHTML
        )
    }

    static func processPlainText(
        _ rawText: String,
        subject: String? = nil,
        senderEmail: String? = nil,
        hasReplyHeader: Bool = false,
        priorMessages: [PriorThreadMessage] = []
    ) -> QuotedTextExtraction {
        let result = QuotedTextCollapser.collapsePlainText(
            rawText,
            subject: subject,
            senderEmail: senderEmail,
            hasReplyHeader: hasReplyHeader,
            priorMessages: priorMessages
        )
        return QuotedTextExtraction(
            hasQuotedText: result.hasQuotedText,
            collapsedBody: result.collapsedPlainText ?? rawText,
            expandedBody: result.expandedPlainText ?? rawText,
            quotedBody: result.quotedPlainText
        )
    }
}

// MARK: - Anti-Phishing Link Inspector

/// Suspicious link metadata surfaced in a confirmation alert before opening in Safari.
struct SuspiciousLinkWarning: Identifiable, Sendable, Equatable {
    let id = UUID()
    let destinationURL: URL
    let destinationHost: String
    let displayedText: String
    let reason: String
}

enum LinkPhishingInspector {
    /// Prefix used for host-only conservative fallback keys in `anchorTextMap`.
    private static let hostFallbackPrefix = "__host__:"

    /// Extracts a lookup table mapping canonicalized `href` strings (plus host-only fallback keys)
    /// to visible anchor texts from sanitized HTML.
    static func extractAnchorTexts(from sanitizedHTML: String) -> [String: [String]] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?is)<a\b[^>]*\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))[^>]*>([\s\S]*?)</a>"#
        ) else {
            return [:]
        }

        let ns = sanitizedHTML as NSString
        let matches = regex.matches(in: sanitizedHTML, range: NSRange(location: 0, length: ns.length))
        var map: [String: [String]] = [:]

        for match in matches {
            let hrefRange: NSRange
            if match.range(at: 1).location != NSNotFound {
                hrefRange = match.range(at: 1)
            } else if match.range(at: 2).location != NSNotFound {
                hrefRange = match.range(at: 2)
            } else if match.range(at: 3).location != NSNotFound {
                hrefRange = match.range(at: 3)
            } else {
                continue
            }

            let rawHref = decodeBasicEntities(ns.substring(with: hrefRange))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawInner = ns.substring(with: match.range(at: 4))
            let visibleText = decodeBasicEntities(
                rawInner.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            )
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !rawHref.isEmpty, !visibleText.isEmpty else { continue }
            if let canonical = canonicalizeURLString(rawHref) {
                map[canonical.key, default: []].append(visibleText)
                if let host = canonical.host, !host.isEmpty {
                    map[hostFallbackPrefix + host, default: []].append(visibleText)
                }
            } else {
                map[rawHref, default: []].append(visibleText)
            }
        }

        return map
    }

    /// Inspects a tapped URL against its extracted visible anchor texts (and host characteristics)
    /// to detect potential phishing / spoofed-domain links.
    static func inspect(url: URL, anchorTextMap: [String: [String]]) -> SuspiciousLinkWarning? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let actualHost = url.host?.lowercased(),
              !actualHost.isEmpty else {
            return nil
        }

        let canonicalKey = canonicalizeURL(url)?.key ?? url.absoluteString
        let exactTexts = anchorTextMap[canonicalKey] ?? []
        // Conservative fallback: if canonical URL didn't match an entry (e.g. WebKit normalized query/spaces differently),
        // also inspect anchor texts extracted for links targeting the same host.
        let texts = exactTexts.isEmpty ? (anchorTextMap[hostFallbackPrefix + actualHost] ?? []) : exactTexts

        for text in texts {
            if let displayedHost = extractHostLookalike(from: text) {
                if !hostsMatchSafely(displayed: displayedHost, actual: actualHost) {
                    return SuspiciousLinkWarning(
                        destinationURL: url,
                        destinationHost: actualHost,
                        displayedText: text,
                        reason: "The link text appears to point to “\(displayedHost)”, but this link actually opens “\(actualHost)”."
                    )
                }
            }
        }

        // Flag internationalized punycode domains (homograph risk).
        if actualHost.contains("xn--") {
            return SuspiciousLinkWarning(
                destinationURL: url,
                destinationHost: actualHost,
                displayedText: texts.first ?? url.absoluteString,
                reason: "This link uses an encoded international domain name (“\(actualHost)”). Confirm before opening."
            )
        }

        return nil
    }

    /// Canonicalizes both author `href` values and WebKit's `request.url` identically:
    /// lowercased scheme & host, stripped default port (`:80`/`:443`), stripped fragment,
    /// normalized percent-encoding on path & query, and normalized empty/root path.
    private static func canonicalizeURLString(_ raw: String) -> (key: String, host: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed) {
            return canonicalizeURL(url)
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
           let url = URL(string: encoded) {
            return canonicalizeURL(url)
        }
        return nil
    }

    private static func canonicalizeURL(_ url: URL) -> (key: String, host: String?)? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let scheme = components.scheme?.lowercased()
        components.scheme = scheme
        let host = components.host?.lowercased()
        components.host = host

        // Strip default ports
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }

        // Strip fragment
        components.fragment = nil

        // Normalize percent-encoding by round-tripping decoded path/query through URLComponents
        if let decodedPath = components.percentEncodedPath.removingPercentEncoding {
            components.path = decodedPath == "/" ? "" : decodedPath
        } else if components.path == "/" {
            components.path = ""
        }
        if let items = components.queryItems {
            components.queryItems = items
        }

        guard let normalizedString = components.url?.absoluteString else {
            return nil
        }
        return (key: normalizedString, host: host)
    }

    /// Detects whether visible anchor text looks like a URL or domain name (e.g. `https://fastmail.com` or `paypal.com/login`).
    private static func extractHostLookalike(from visibleText: String) -> String? {
        let trimmed = visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("@") else { return nil }

        // Direct URL with scheme
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = url.host?.lowercased(),
           host.contains(".") {
            return host
        }

        // Bare domain or domain/path without spaces (e.g., "fastmail.com", "www.bank.co.uk/verify")
        let domainPattern = #"^(?:www\.)?([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+)(?::\d+)?(?:/[^\s]*)?$"#
        if let regex = try? NSRegularExpression(pattern: domainPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
           match.range(at: 1).location != NSNotFound {
            let candidate = (trimmed as NSString).substring(with: match.range(at: 1)).lowercased()
            // Avoid false positives on file extensions like "report.pdf" or "notes.txt".
            let nonDomainExtensions: Set<String> = [
                "pdf", "doc", "docx", "xls", "xlsx", "png", "jpg", "jpeg", "gif", "txt", "zip", "eml", "csv"
            ]
            if let tld = candidate.split(separator: ".").last.map(String.init),
               !nonDomainExtensions.contains(tld),
               tld.count >= 2 {
                return candidate
            }
        }

        return nil
    }

    /// Compares displayed and actual hostnames by organizational domain (eTLD+1) so bare public suffixes
    /// like `co.uk` never match `evil.co.uk` and distinct `github.io` tenants never match each other.
    private static func hostsMatchSafely(displayed: String, actual: String) -> Bool {
        let d = stripWWW(displayed.lowercased())
        let a = stripWWW(actual.lowercased())
        if d == a { return true }
        return DKIMUnsubscribeValidator.areOrganizationallyAligned(d, a)
    }

    private static func stripWWW(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func decodeBasicEntities(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}

// MARK: - Off-Main-Thread Email Body Rendering Builder

struct RenderedMessagePayload: Sendable, Equatable {
    let rendered: RenderedEmailHTML
    let hasQuotedText: Bool
    let anchorTexts: [String: [String]]
}

struct EmailRenderInput: Sendable, Equatable {
    let htmlBody: String?
    let textBody: String?
    let preview: String
    let subject: String
    let senderEmail: String?
    let hasReplyHeader: Bool
    let priorMessages: [PriorThreadMessage]
    let isDarkMode: Bool
    let forceLightMode: Bool
    let showQuotedText: Bool
    let trackerBlockingEnabled: Bool
    let loadRemoteImages: Bool
    let imageProxyRewriter: ImageProxyRewriter?

    init(
        htmlBody: String?,
        textBody: String?,
        preview: String,
        subject: String = "",
        senderEmail: String? = nil,
        hasReplyHeader: Bool = false,
        priorMessages: [PriorThreadMessage] = [],
        isDarkMode: Bool,
        forceLightMode: Bool,
        showQuotedText: Bool,
        trackerBlockingEnabled: Bool,
        loadRemoteImages: Bool,
        imageProxyRewriter: ImageProxyRewriter?
    ) {
        self.htmlBody = htmlBody
        self.textBody = textBody
        self.preview = preview
        self.subject = subject
        self.senderEmail = senderEmail
        self.hasReplyHeader = hasReplyHeader
        self.priorMessages = priorMessages
        self.isDarkMode = isDarkMode
        self.forceLightMode = forceLightMode
        self.showQuotedText = showQuotedText
        self.trackerBlockingEnabled = trackerBlockingEnabled
        self.loadRemoteImages = loadRemoteImages
        self.imageProxyRewriter = imageProxyRewriter
    }
}

enum EmailBodyDocumentBuilder {
    /// Builds a `DarkModeStyler` aligned with Fastermail's dark thread card surface (`#14171D`)
    /// and `ThemePalette.Tokens` ink/accent colors.
    static var themeDarkModeStyler: DarkModeStyler {
        DarkModeStyler(
            backgroundColor: "#14171D",
            surfaceColor: "#1C212A",
            textColor: ThemePalette.Tokens.textPrimary.dark.hexString,
            secondaryTextColor: ThemePalette.Tokens.textSecondary.dark.hexString,
            linkColor: ThemePalette.Tokens.accent.dark.hexString,
            borderColor: "rgba(255, 255, 255, 0.10)"
        )
    }

    /// Runs Fastermail's full rendering pipeline off the main thread.
    static func render(_ input: EmailRenderInput) -> RenderedMessagePayload {
        let baseLightText = ThemePalette.Tokens.textPrimary.light.hexString
        let baseLightSecondary = ThemePalette.Tokens.textSecondary.light.hexString
        let baseLightLink = ThemePalette.Tokens.accent.light.hexString
        let baseLightBorder = ThemePalette.Tokens.borderSubtle.light.hexString

        let baseCSS = """
        <style id="fastermail-base-layout">
          html, body {
            margin: 0;
            padding: 0;
            height: auto !important;
            min-height: 0 !important;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            font-size: 15px;
            line-height: 1.5;
            color: \(baseLightText);
            background-color: transparent;
            -webkit-text-size-adjust: 100%;
            overflow-wrap: break-word;
            word-wrap: break-word;
          }
          body {
            display: flow-root;
          }
          body > :first-child {
            margin-top: 0;
          }
          body > :last-child {
            margin-bottom: 0;
          }
          img {
            max-width: 100%;
            height: auto;
          }
          table {
            max-width: 100%;
          }
          a {
            color: \(baseLightLink);
          }
          blockquote {
            margin: 10px 0 10px 4px;
            padding: 2px 0 2px 12px;
            border-left: 3px solid \(baseLightBorder);
            color: \(baseLightSecondary);
          }
          pre, code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 13px;
            white-space: pre-wrap;
            word-break: break-word;
          }
        </style>
        """

        let rawHTML: String
        let hasQuotedText: Bool

        if let htmlBody = input.htmlBody, !htmlBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let extraction = QuotedTextProcessor.processHTML(
                htmlBody,
                subject: input.subject,
                senderEmail: input.senderEmail,
                hasReplyHeader: input.hasReplyHeader,
                priorMessages: input.priorMessages
            )
            hasQuotedText = extraction.hasQuotedText
            let selectedHTML = input.showQuotedText ? extraction.expandedBody : extraction.collapsedBody
            rawHTML = injectBaseCSS(baseCSS, into: selectedHTML)
        } else {
            let textSource: String
            if let textBody = input.textBody, !textBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textSource = textBody
            } else if !input.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textSource = input.preview
            } else {
                textSource = "(No message content)"
            }
            let extraction = QuotedTextProcessor.processPlainText(
                textSource,
                subject: input.subject,
                senderEmail: input.senderEmail,
                hasReplyHeader: input.hasReplyHeader,
                priorMessages: input.priorMessages
            )
            hasQuotedText = extraction.hasQuotedText
            let selectedText = input.showQuotedText ? extraction.expandedBody : extraction.collapsedBody
            rawHTML = plainTextToHTML(selectedText, baseCSS: baseCSS)
        }

        let options = HTMLRenderOptions(
            isDarkMode: input.isDarkMode,
            forceLightMode: input.forceLightMode,
            loadRemoteImages: input.loadRemoteImages,
            injectViewportMeta: true
        )

        let rendered: RenderedEmailHTML
        if input.trackerBlockingEnabled {
            let pipeline = HTMLRenderingPipeline(
                imageProxyRewriter: input.imageProxyRewriter,
                trackerStripper: TrackerStripper(),
                darkModeStyler: themeDarkModeStyler
            )
            rendered = pipeline.render(rawHTML, options: options)
        } else {
            rendered = renderWithoutTrackerStripping(
                rawHTML,
                rewriter: input.imageProxyRewriter,
                options: options
            )
        }

        let anchorTexts = LinkPhishingInspector.extractAnchorTexts(from: rendered.html)
        return RenderedMessagePayload(
            rendered: rendered,
            hasQuotedText: hasQuotedText,
            anchorTexts: anchorTexts
        )
    }

    /// Output of rendering a single email body for embedding inside Declarative Shadow DOM
    /// (`<template shadowrootmode="open">`) in the single-WebView thread document.
    struct ShadowDOMRenderedEmail: Sendable, Equatable {
        let mainShadowHTML: String
        let quotedShadowHTML: String?
        let hasQuotedText: Bool
        let hasRemoteImages: Bool
        let blockedTrackerCount: Int
        let blockedDomains: [String]
        let supportsNativeDarkMode: Bool
        let darkModeStrategy: DarkModeStrategy
        let contentSecurityPolicy: String
        let anchorTexts: [String: [String]]
    }

    /// Runs Fastermail's full sanitization, tracker-stripping, image-proxy, and dark-mode pipeline
    /// and prepares isolated Shadow DOM fragments for the main body and optional collapsible quoted body.
    static func renderForShadowDOM(_ input: EmailRenderInput) -> ShadowDOMRenderedEmail {
        let baseLightText = ThemePalette.Tokens.textPrimary.light.hexString
        let baseLightSecondary = ThemePalette.Tokens.textSecondary.light.hexString
        let baseLightLink = ThemePalette.Tokens.accent.light.hexString
        let baseLightBorder = ThemePalette.Tokens.borderSubtle.light.hexString

        let baseCSS = """
        <style id="fastermail-base-layout">
          :host, html, body, .fm-email-root {
            margin: 0;
            padding: 0;
            height: auto !important;
            min-height: 0 !important;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            font-size: 15px;
            line-height: 1.5;
            color: \(baseLightText);
            background-color: transparent;
            -webkit-text-size-adjust: 100%;
            overflow-wrap: break-word;
            word-wrap: break-word;
          }
          :host {
            display: block;
          }
          .fm-email-root {
            display: flow-root;
          }
          .fm-email-root > :first-child {
            margin-top: 0;
          }
          .fm-email-root > :last-child {
            margin-bottom: 0;
          }
          img {
            max-width: 100%;
            height: auto;
          }
          table {
            max-width: 100%;
          }
          a {
            color: \(baseLightLink);
          }
          blockquote {
            margin: 10px 0 10px 4px;
            padding: 2px 0 2px 12px;
            border-left: 3px solid \(baseLightBorder);
            color: \(baseLightSecondary);
          }
          pre, code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 13px;
            white-space: pre-wrap;
            word-break: break-word;
          }
        </style>
        """

        let mainRawHTML: String
        let quotedRawHTML: String?
        let hasQuotedText: Bool

        if let htmlBody = input.htmlBody, !htmlBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let extraction = QuotedTextProcessor.processHTML(
                htmlBody,
                subject: input.subject,
                senderEmail: input.senderEmail,
                hasReplyHeader: input.hasReplyHeader,
                priorMessages: input.priorMessages
            )
            hasQuotedText = extraction.hasQuotedText
            mainRawHTML = injectBaseCSS(baseCSS, into: extraction.collapsedBody)
            if extraction.hasQuotedText, let quoted = extraction.quotedBody, !quoted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                quotedRawHTML = injectBaseCSS(baseCSS, into: quoted)
            } else {
                quotedRawHTML = nil
            }
        } else {
            let textSource: String
            if let textBody = input.textBody, !textBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textSource = textBody
            } else if !input.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textSource = input.preview
            } else {
                textSource = "(No message content)"
            }
            let extraction = QuotedTextProcessor.processPlainText(
                textSource,
                subject: input.subject,
                senderEmail: input.senderEmail,
                hasReplyHeader: input.hasReplyHeader,
                priorMessages: input.priorMessages
            )
            hasQuotedText = extraction.hasQuotedText
            mainRawHTML = plainTextToHTML(extraction.collapsedBody, baseCSS: baseCSS)
            if extraction.hasQuotedText, let quoted = extraction.quotedBody, !quoted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                quotedRawHTML = plainTextToHTML(quoted, baseCSS: baseCSS)
            } else {
                quotedRawHTML = nil
            }
        }

        let options = HTMLRenderOptions(
            isDarkMode: input.isDarkMode,
            forceLightMode: input.forceLightMode,
            loadRemoteImages: input.loadRemoteImages,
            injectViewportMeta: false
        )

        func runPipeline(_ html: String) -> RenderedEmailHTML {
            if input.trackerBlockingEnabled {
                let pipeline = HTMLRenderingPipeline(
                    imageProxyRewriter: input.imageProxyRewriter,
                    trackerStripper: TrackerStripper(),
                    darkModeStyler: themeDarkModeStyler
                )
                return pipeline.render(html, options: options)
            } else {
                return renderWithoutTrackerStripping(
                    html,
                    rewriter: input.imageProxyRewriter,
                    options: options
                )
            }
        }

        let mainRendered = runPipeline(mainRawHTML)
        let quotedRendered = quotedRawHTML.map(runPipeline)

        let mainShadow = HTMLRenderingPipeline.extractShadowRootFragment(
            from: mainRendered.html,
            isDarkMode: input.isDarkMode,
            forceLightMode: input.forceLightMode,
            loadRemoteImages: input.loadRemoteImages
        )
        let quotedShadow = quotedRendered.map {
            HTMLRenderingPipeline.extractShadowRootFragment(
                from: $0.html,
                isDarkMode: input.isDarkMode,
                forceLightMode: input.forceLightMode,
                loadRemoteImages: input.loadRemoteImages
            )
        }

        var mergedAnchors = LinkPhishingInspector.extractAnchorTexts(from: mainRendered.html)
        if let quotedHTML = quotedRendered?.html {
            let quotedAnchors = LinkPhishingInspector.extractAnchorTexts(from: quotedHTML)
            for (k, v) in quotedAnchors {
                mergedAnchors[k, default: []].append(contentsOf: v)
            }
        }

        var domains = mainRendered.blockedDomains
        if let qDomains = quotedRendered?.blockedDomains {
            for d in qDomains where !domains.contains(d) {
                domains.append(d)
            }
        }

        return ShadowDOMRenderedEmail(
            mainShadowHTML: mainShadow,
            quotedShadowHTML: quotedShadow,
            hasQuotedText: hasQuotedText && quotedShadow != nil,
            hasRemoteImages: mainRendered.hasRemoteImages || (quotedRendered?.hasRemoteImages ?? false),
            blockedTrackerCount: mainRendered.blockedTrackerCount + (quotedRendered?.blockedTrackerCount ?? 0),
            blockedDomains: domains,
            supportsNativeDarkMode: mainRendered.supportsNativeDarkMode,
            darkModeStrategy: mainRendered.darkModeStrategy,
            contentSecurityPolicy: mainRendered.contentSecurityPolicy,
            anchorTexts: mergedAnchors
        )
    }

    private static func renderWithoutTrackerStripping(
        _ rawHTML: String,
        rewriter: ImageProxyRewriter?,
        options: HTMLRenderOptions
    ) -> RenderedEmailHTML {
        let allowRemoteProxy = options.loadRemoteImages && rewriter != nil
        let allowDirectRemote = options.loadRemoteImages && rewriter == nil
        let sanitizer = HTMLSanitizer(
            proxyBaseURL: allowRemoteProxy ? rewriter?.proxyBaseURL : nil,
            allowDirectRemoteImages: allowDirectRemote
        )
        let sanitized = sanitizer.sanitize(rawHTML)
        let withCIDs = CIDURLUtility.rewriteCIDReferences(in: sanitized)
        let afterProxy: String
        var held = false
        if allowRemoteProxy, let rewriter {
            afterProxy = rewriter.rewriteHTML(withCIDs, now: options.now)
        } else if options.loadRemoteImages {
            afterProxy = withCIDs
        } else {
            (afterProxy, held) = HTMLSanitizer.holdingBackRemoteImages(in: withCIDs)
        }
        let darkResult = themeDarkModeStyler.apply(
            to: afterProxy,
            isDarkMode: options.isDarkMode,
            forceLightMode: options.forceLightMode
        )
        let checked = HTMLSanitizer.enforcingPolicy(in: darkResult.html, holdingImages: !options.loadRemoteImages)
        let finalHTML: String
        if options.injectViewportMeta,
           checked.html.range(of: #"name\s*=\s*["']viewport["']"#, options: [.regularExpression, .caseInsensitive]) == nil,
           let headClose = checked.html.range(of: "</head>", options: [.caseInsensitive]) {
            var copy = checked.html
            copy.insert(contentsOf: "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">", at: headClose.lowerBound)
            finalHTML = copy
        } else {
            finalHTML = checked.html
        }
        let hasRemote = held || checked.held || options.loadRemoteImages && afterProxy.range(of: #"(?i)src\s*=\s*["']https?://"#, options: .regularExpression) != nil
        return RenderedEmailHTML(
            html: finalHTML,
            blockedTrackerCount: 0,
            blockedDomains: [],
            hasRemoteImages: hasRemote,
            supportsNativeDarkMode: darkResult.supportsNativeDarkMode,
            darkModeStrategy: darkResult.strategy,
            contentSecurityPolicy: sanitizer.contentSecurityPolicy
        )
    }

    private static func injectBaseCSS(_ baseCSS: String, into html: String) -> String {
        if let headRange = html.range(of: #"(?i)<head(?:\s[^>]*)?>"#, options: .regularExpression) {
            let prefix = String(html[..<headRange.lowerBound])
            let strippedPrefix = prefix
                .replacingOccurrences(of: #"(?is)<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)<!doctype[^>]*>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)<html(?:\s[^>]*)?>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if strippedPrefix.isEmpty {
                var copy = html
                copy.insert(contentsOf: baseCSS, at: headRange.upperBound)
                return copy
            }
        }
        return "<!DOCTYPE html><html><head><meta charset=\"utf-8\">\(baseCSS)</head><body>\(html)</body></html>"
    }

    private static func plainTextToHTML(_ text: String, baseCSS: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")

        // Linkify plain https:// / http:// URLs safely while preserving line breaks.
        let linked = linkifyPlainText(escaped)

        // Format leading `>` quoted lines inside subtle blockquote styling.
        let lines = linked.components(separatedBy: "\n")
        var bodyChunks: [String] = []
        var quoteBuffer: [String] = []

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            bodyChunks.append("<blockquote>\(quoteBuffer.joined(separator: "<br>"))</blockquote>")
            quoteBuffer.removeAll()
        }

        for line in lines {
            if line.hasPrefix("&gt;") {
                let stripped = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                quoteBuffer.append(stripped)
            } else {
                flushQuote()
                bodyChunks.append(line)
            }
        }
        flushQuote()

        let htmlBody = bodyChunks.joined(separator: "<br>")
        return """
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8">\(baseCSS)</head>
        <body style="white-space:normal;">\(htmlBody)</body>
        </html>
        """
    }

    private static func linkifyPlainText(_ escapedText: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"https?://[^\s<>"')\]}]+"#,
            options: [.caseInsensitive]
        ) else {
            return escapedText
        }
        let ns = escapedText as NSString
        let matches = regex.matches(in: escapedText, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return escapedText }

        var result = escapedText
        for match in matches.reversed() {
            let matched = ns.substring(with: match.range)
            if let range = Range(match.range, in: result) {
                result.replaceSubrange(range, with: "<a href=\"\(matched)\">\(matched)</a>")
            }
        }
        return result
    }
}
