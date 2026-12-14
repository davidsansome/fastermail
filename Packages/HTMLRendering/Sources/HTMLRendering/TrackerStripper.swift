import Foundation

/// Output of ``TrackerStripper/strip(_:)``.
public struct TrackerStripResult: Sendable, Equatable {
    /// HTML with tracking pixels and tracker images removed.
    public let html: String
    /// Total number of tracking elements stripped from the message.
    public let blockedTrackerCount: Int
    /// Deduplicated hostnames of blocked tracker URLs (ordered by first appearance) for UI pills.
    public let blockedDomains: [String]
    /// Full URLs of stripped tracking images (useful for auditing and testing).
    public let blockedURLs: [String]

    public init(
        html: String,
        blockedTrackerCount: Int,
        blockedDomains: [String],
        blockedURLs: [String] = []
    ) {
        self.html = html
        self.blockedTrackerCount = blockedTrackerCount
        self.blockedDomains = blockedDomains
        self.blockedURLs = blockedURLs
    }
}

/// Strips known email tracking pixels and heuristic spy pixels from HTML emails.
///
/// Combines:
/// 1. A curated built-in list of major email tracking domains and host/path patterns
///    (SendGrid, Mailchimp, HubSpot, Klaviyo, Salesforce/ExactTarget/Pardot, Mailgun,
///    Mixmax, Superhuman, Mailtrack, Constant Contact, Iterable, Braze, Postmark,
///    Campaign Monitor, Amazon SES, Intercom, Customer.io, Marketo, ConvertKit, etc.).
/// 2. Heuristic spy-pixel detection:
///    - Tiny dimensions (`width <= 2 && height <= 2` via attributes or inline CSS)
///    - Hidden styling (`display: none`, `visibility: hidden`, `opacity: 0`, or HTML `hidden` attribute)
///    - Tracking URL paths (`/open`, `/pixel`, `/track`, `/beacon`, etc.)
public struct TrackerStripper: Sendable {
    /// Additional user-configured tracker domains (matched by exact host or subdomain).
    public let extraTrackerDomains: Set<String>

    public init(extraTrackerDomains: Set<String> = []) {
        self.extraTrackerDomains = Set(extraTrackerDomains.map { $0.lowercased() })
    }

    /// Built-in curated tracker domain suffixes (exact host or subdomain match).
    public static let knownTrackerDomainSuffixes: [String] = [
        // SendGrid
        "sendgrid.net",
        "sendgrid.com",
        // Mailchimp
        "list-manage.com",
        "list-manage1.com",
        "list-manage2.com",
        // HubSpot / Sidekick
        "hubspotemail.net",
        "hubspotlinks.com",
        "hubspot-analytics.com",
        "hubspotopen.com",
        "track.hubspot.com",
        "hs-analytics.net",
        "hsms06.com",
        "sidekickopen.com",
        // Klaviyo
        "klaviyomail.com",
        "klclick.com",
        "klclick1.com",
        "klclick2.com",
        "klclick3.com",
        // Salesforce / ExactTarget / Pardot
        "exacttarget.com",
        "salesforceiq.com",
        "pardot.com",
        // Mailgun
        "mailgun.org",
        "mailgun.net",
        // Mixmax
        "email.mixmax.com",
        "track.mixmax.com",
        // Superhuman
        "r.superhuman.com",
        // Mailtrack
        "mailtrack.io",
        "mltrk.io",
        // Constant Contact
        "rs6.net",
        "constantcontact.com",
        // Iterable
        "links.iterable.com",
        // Braze / Appboy
        "braze.com",
        "braze.eu",
        "appboy.com",
        // Postmark
        "pstmrk.it",
        "mtasv.net",
        // Campaign Monitor
        "createsend.com",
        "createsend1.com",
        "createsend2.com",
        "createsend3.com",
        "createsend4.com",
        "createsend5.com",
        "cmail1.com",
        "cmail2.com",
        "cmail19.com",
        "cmail20.com",
        // Other major email tracking & analytics platforms
        "awstrack.me",
        "t.yesware.com",
        "yesware.com",
        "bl-1.com",
        "mailstat.us",
        "mailfoogae.appspot.com",
        "salesloft.com",
        "salesloftlinks.com",
        "outrch.com",
        "mktotracking.com",
        "mktoresp.com",
        "intercom-mail.com",
        "track.customer.io",
        "customeriomail.com",
        "sailthru.com",
        "spgo.io",
        "sparkpostmail.com",
        "emltrk.com",
        "returnpath.net",
        "google-analytics.com",
        "px.ads.linkedin.com",
        "ad.doubleclick.net",
        "open.convertkit-mail.com",
        "open.convertkit-mail2.com",
        "open.convertkit-mail4.com",
        "activehosted.com",
        "sendibtd.com",
        "sendibt2.com",
        "sendibt3.com",
    ]

    /// Host prefix/substring patterns for numbered tracker subdomains (e.g. `sidekickopen81.com`, `cmail14.com`).
    private static let trackerHostPatterns: [String] = [
        #"^(?:[a-z0-9-]+\.)?sidekickopen[0-9]*\.com$"#,
        #"^(?:[a-z0-9-]+\.)?cmail[0-9]+\.com$"#,
        #"^(?:[a-z0-9-]+\.)?createsend[0-9]*\.com$"#,
        #"^(?:[a-z0-9-]+\.)?klclick[0-9]*\.com$"#,
        #"^(?:[a-z0-9-]+\.)?open\.convertkit-mail[0-9]*\.com$"#,
        #"^(?:[a-z0-9-]+\.)?ablinks?\."#,
        #"^email\.mg\."#,
    ]

    /// Host+path patterns for multi-purpose domains where only specific paths are trackers.
    private static let trackerHostPathRules: [(hostSuffix: String, pathPrefix: String)] = [
        ("facebook.com", "/tr"),
        ("superhuman.com", "/r/"),
        ("app.mixmax.com", "/api/track"),
        ("substack.com", "/o/"),
        ("beehiiv.com", "/o/"),
        ("iterable.com", "/e/o"),
        ("salesforce.com", "/servlet/servlet.imageserver"),
    ]

    /// Strips tracking `<img>` (and `<source>` with tracker `srcset`) elements from the given HTML.
    public func strip(_ html: String) -> TrackerStripResult {
        let tokens = HTMLTokenizer.tokenize(html)
        var output: [HTMLToken] = []
        output.reserveCapacity(tokens.count)

        var blockedCount = 0
        var blockedDomains: [String] = []
        var seenDomains: Set<String> = []
        var blockedURLs: [String] = []

        func recordBlocked(url: URL?, rawURL: String) {
            blockedCount += 1
            blockedURLs.append(rawURL)
            if let host = url?.host?.lowercased(), !host.isEmpty {
                if seenDomains.insert(host).inserted {
                    blockedDomains.append(host)
                }
            }
        }

        for token in tokens {
            switch token {
            case .startTag(let name, let attributes, _) where name == "img":
                if let rawSrc = attributeValue("src", in: attributes),
                   let remoteURL = parseRemoteHTTPURL(rawSrc) {
                    if isTrackerImage(url: remoteURL, attributes: attributes) {
                        recordBlocked(url: remoteURL, rawURL: rawSrc)
                        continue
                    }
                } else if let rawSrcset = attributeValue("srcset", in: attributes) {
                    let candidates = HTMLSanitizer.parseSrcset(rawSrcset)
                    let remoteCandidates = candidates.compactMap { candidate -> (String, URL)? in
                        guard let url = parseRemoteHTTPURL(candidate.url) else { return nil }
                        return (candidate.url, url)
                    }
                    if !remoteCandidates.isEmpty && remoteCandidates.allSatisfy({ isTrackerImage(url: $0.1, attributes: attributes) }) {
                        recordBlocked(url: remoteCandidates.first?.1, rawURL: remoteCandidates.first?.0 ?? rawSrcset)
                        continue
                    }
                }
                output.append(token)

            case .startTag(let name, let attributes, _) where name == "source":
                if let rawSrcset = attributeValue("srcset", in: attributes) {
                    let candidates = HTMLSanitizer.parseSrcset(rawSrcset)
                    let remoteCandidates = candidates.compactMap { candidate -> (String, URL)? in
                        guard let url = parseRemoteHTTPURL(candidate.url) else { return nil }
                        return (candidate.url, url)
                    }
                    if !remoteCandidates.isEmpty && remoteCandidates.allSatisfy({ isTrackerURL($0.1) }) {
                        recordBlocked(url: remoteCandidates.first?.1, rawURL: remoteCandidates.first?.0 ?? rawSrcset)
                        continue
                    }
                }
                output.append(token)

            default:
                output.append(token)
            }
        }

        return TrackerStripResult(
            html: HTMLTokenizer.serialize(output),
            blockedTrackerCount: blockedCount,
            blockedDomains: blockedDomains,
            blockedURLs: blockedURLs
        )
    }

    /// Returns `true` if the given remote image URL matches a known tracker domain or tracking path pattern.
    public func isTrackerURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }

        // 1. Extra configured domains
        for domain in extraTrackerDomains {
            if host == domain || host.hasSuffix("." + domain) {
                return true
            }
        }

        // 2. Built-in tracker domain suffixes
        for suffix in Self.knownTrackerDomainSuffixes {
            if host == suffix || host.hasSuffix("." + suffix) {
                return true
            }
        }

        // 3. Numbered/patterned tracker subdomains
        for pattern in Self.trackerHostPatterns {
            if host.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }

        // 4. Multi-purpose host + path rules
        let lowerPath = url.path.lowercased()
        for rule in Self.trackerHostPathRules {
            if (host == rule.hostSuffix || host.hasSuffix("." + rule.hostSuffix))
                && lowerPath.hasPrefix(rule.pathPrefix) {
                return true
            }
        }

        // 5. Generic tracking path heuristics (`/open`, `/pixel`, `/track`, `/beacon`)
        if hasTrackerPath(lowerPath) {
            return true
        }

        return false
    }

    // MARK: - Spy-Pixel Heuristics

    private func isTrackerImage(url: URL, attributes: [HTMLAttribute]) -> Bool {
        if isTrackerURL(url) {
            return true
        }
        if isHiddenElement(attributes: attributes) {
            return true
        }
        if isTinyTrackingPixel(attributes: attributes) {
            return true
        }
        return false
    }

    private func hasTrackerPath(_ lowerPath: String) -> Bool {
        guard !lowerPath.isEmpty else { return false }

        // Split path into segments (e.g. "/wf/open" -> ["wf", "open"], "/pixel.gif" -> ["pixel.gif"])
        let segments = lowerPath.split(separator: "/").map(String.init)
        let exactOrExtensionBases: Set<String> = ["open", "pixel", "track", "beacon", "spy", "1x1"]
        let imageExtensions: Set<String> = ["gif", "png", "jpg", "jpeg", "webp", "bmp", "ico", "php", "jsp", "aspx", "ashx", "cgi"]

        for segment in segments {
            if exactOrExtensionBases.contains(segment) {
                return true
            }
            if let dotIdx = segment.lastIndex(of: ".") {
                let stem = String(segment[..<dotIdx])
                let ext = String(segment[segment.index(after: dotIdx)...])
                if exactOrExtensionBases.contains(stem) && imageExtensions.contains(ext) {
                    return true
                }
            }
        }

        // Common encoded open-tracking prefixes (e.g. Mailgun `/o/eJ...`, SendGrid `/wf/open`, `/t/o/`)
        if lowerPath.hasPrefix("/t/o/") || lowerPath.hasPrefix("/wf/open") {
            return true
        }

        return false
    }

    private func isHiddenElement(attributes: [HTMLAttribute]) -> Bool {
        for attr in attributes {
            if attr.name == "hidden" {
                return true
            }
            if attr.name == "style", let style = attr.value {
                let decls = parseInlineStyle(style)
                if let display = decls["display"], display == "none" {
                    return true
                }
                if let visibility = decls["visibility"], visibility == "hidden" || visibility == "collapse" {
                    return true
                }
                if let opacity = decls["opacity"], let val = Double(opacity), val <= 0.0 {
                    return true
                }
            }
        }
        return false
    }

    private func isTinyTrackingPixel(attributes: [HTMLAttribute]) -> Bool {
        let styleDecls = attributeValue("style", in: attributes).map(parseInlineStyle) ?? [:]

        let attrWidth = attributeValue("width", in: attributes).flatMap(parsePixelDimension)
        let attrHeight = attributeValue("height", in: attributes).flatMap(parsePixelDimension)
        let cssWidth = styleDecls["width"].flatMap(parsePixelDimension)
        let cssHeight = styleDecls["height"].flatMap(parsePixelDimension)

        // Inline CSS overrides HTML width/height attributes when both are present.
        let effectiveWidth = cssWidth ?? attrWidth
        let effectiveHeight = cssHeight ?? attrHeight

        if let w = effectiveWidth, let h = effectiveHeight {
            return w <= 2.0 && h <= 2.0
        }

        // Explicit 0 width or 0 height (e.g., `width: 0` or `height="0"`) is always invisible.
        if let w = effectiveWidth, w == 0.0 {
            return true
        }
        if let h = effectiveHeight, h == 0.0 {
            return true
        }

        // Check max-width/max-height <= 2 simultaneously
        if let mw = styleDecls["max-width"].flatMap(parsePixelDimension),
           let mh = styleDecls["max-height"].flatMap(parsePixelDimension),
           mw <= 2.0 && mh <= 2.0 {
            return true
        }

        return false
    }

    private func parseInlineStyle(_ style: String) -> [String: String] {
        var result: [String: String] = [:]
        for declaration in style.split(separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let prop = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var val = declaration[declaration.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            // Strip trailing `!important`
            if let bangRange = val.range(of: "!important") {
                val = String(val[..<bangRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !prop.isEmpty {
                result[prop] = val
            }
        }
        return result
    }

    private func parsePixelDimension(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        // Reject percentages like "100%" or "1%" — not fixed spy-pixel dimensions.
        if trimmed.hasSuffix("%") { return nil }

        let stripped: String
        if trimmed.hasSuffix("px") {
            stripped = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespaces)
        } else if trimmed.hasSuffix("pt") {
            stripped = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespaces)
        } else {
            stripped = trimmed
        }
        return Double(stripped)
    }

    private func attributeValue(_ name: String, in attributes: [HTMLAttribute]) -> String? {
        attributes.first(where: { $0.name == name })?.value
    }

    private func parseRemoteHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
}
