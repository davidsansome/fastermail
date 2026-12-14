import Foundation

/// Reason why RFC 8058 one-click POST was downgraded to a safer fallback (`mailto:` or web link).
public enum UnsubscribeFallbackReason: String, Sendable, Equatable {
    case missingOneClickPostHeader
    case missingHTTPSUnsubscribeURL
    case missingTrustedDKIMPass
    case dkimSignatureMissingUnsubscribeHeaders
}

/// Safe unsubscribe action determined by ``DKIMUnsubscribeValidator``.
public enum UnsubscribeDecision: Sendable, Equatable {
    /// RFC 8058 one-click `POST` (`List-Unsubscribe=One-Click`) is cryptographically authenticated
    /// via Fastmail's `Authentication-Results` (`dkim=pass`) and a matching `DKIM-Signature`
    /// covering both `list-unsubscribe` and `list-unsubscribe-post`.
    case oneClickPost(url: URL, fallbackMailto: URL?, verifiedDomain: String?)
    /// One-click POST is not permitted; fall back to sending a `mailto:` unsubscribe message
    /// (with optional web link alternative).
    case mailtoFallback(url: URL, webURL: URL?, reason: UnsubscribeFallbackReason)
    /// One-click POST is not permitted and no `mailto:` URL is available; open the web URL interactively.
    case webLinkFallback(url: URL, reason: UnsubscribeFallbackReason)
    /// No valid `List-Unsubscribe` URLs are present.
    case unavailable
}

/// Parsed `dkim=...` clause from a trusted `Authentication-Results` header (RFC 8601).
public struct DKIMAuthResult: Sendable, Equatable {
    public let authservID: String
    public let result: String
    public let headerDomain: String?
    public let headerSelector: String?
    public let headerSignaturePrefix: String?

    public var isPass: Bool {
        result.lowercased() == "pass"
    }
}

/// Parsed `DKIM-Signature` header (RFC 6376).
public struct ParsedDKIMSignature: Sendable, Equatable {
    public let domain: String?
    public let selector: String?
    public let signedHeaders: [String]
    public let signatureValue: String?

    public var coversListUnsubscribeHeaders: Bool {
        let lowerSet = Set(signedHeaders.map { $0.lowercased() })
        return lowerSet.contains("list-unsubscribe") && lowerSet.contains("list-unsubscribe-post")
    }
}

/// Validates RFC 8058 one-click unsubscribe eligibility using Fastmail's `Authentication-Results`
/// and `DKIM-Signature` headers.
///
/// Prevents attackers from injecting forged `List-Unsubscribe` URLs or spoofed
/// `Authentication-Results` headers into mailing-list / forwarded emails by requiring:
/// 1. An `Authentication-Results` header with a trusted Fastmail `authserv-id` reporting `dkim=pass`
/// 2. A matching `DKIM-Signature` whose `h=` tag covers both `list-unsubscribe` and `list-unsubscribe-post`
/// 3. `List-Unsubscribe-Post` containing `List-Unsubscribe=One-Click`
/// 4. An `https://` URL in `List-Unsubscribe` (plain `http://` is never eligible for one-click POST)
public struct DKIMUnsubscribeValidator: Sendable, Equatable {
    /// Trusted `authserv-id` domain suffixes for Fastmail's inbound MTAs.
    public static let defaultFastmailAuthservDomains: [String] = [
        "messagingengine.com",
        "fastmail.com",
        "fastmail.fm",
    ]

    public let trustedAuthservDomains: [String]

    public init(trustedAuthservDomains: [String] = DKIMUnsubscribeValidator.defaultFastmailAuthservDomains) {
        self.trustedAuthservDomains = trustedAuthservDomains.map { $0.lowercased() }
    }

    /// Evaluates unsubscribe headers and decides whether RFC 8058 one-click POST is safe,
    /// or falls back to `mailto:` / interactive web link.
    public func validate(
        authenticationResults: [String],
        dkimSignatures: [String],
        listUnsubscribeURLs: [String],
        listUnsubscribePost: String?
    ) -> UnsubscribeDecision {
        let parsedURLs = listUnsubscribeURLs.compactMap { raw -> URL? in
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, let url = URL(string: cleaned), let scheme = url.scheme?.lowercased() else {
                return nil
            }
            if scheme == "https" || scheme == "http" {
                guard let host = url.host, !host.isEmpty else { return nil }
                return url
            }
            if scheme == "mailto" {
                return url
            }
            return nil
        }

        let httpsURL = parsedURLs.first { $0.scheme?.lowercased() == "https" }
        let webURL = httpsURL ?? parsedURLs.first { $0.scheme?.lowercased() == "http" }
        let mailtoURL = parsedURLs.first { $0.scheme?.lowercased() == "mailto" }

        guard webURL != nil || mailtoURL != nil else {
            return .unavailable
        }

        func fallback(_ reason: UnsubscribeFallbackReason) -> UnsubscribeDecision {
            if let mailtoURL {
                return .mailtoFallback(url: mailtoURL, webURL: webURL, reason: reason)
            }
            if let webURL {
                return .webLinkFallback(url: webURL, reason: reason)
            }
            return .unavailable
        }

        // 1. Require RFC 8058 `List-Unsubscribe=One-Click` header.
        guard Self.isOneClickPostHeader(listUnsubscribePost) else {
            return fallback(.missingOneClickPostHeader)
        }

        // 2. RFC 8058 requires an `https://` target URL.
        guard let httpsURL else {
            return fallback(.missingHTTPSUnsubscribeURL)
        }

        // 3. Parse trusted Fastmail `Authentication-Results` headers for `dkim=pass`.
        let passingDKIMResults = authenticationResults
            .flatMap { parseAuthenticationResults($0) }
            .filter { $0.isPass }

        guard !passingDKIMResults.isEmpty else {
            return fallback(.missingTrustedDKIMPass)
        }

        // 4. Parse `DKIM-Signature` headers and verify a passing signature covers BOTH
        //    `list-unsubscribe` and `list-unsubscribe-post`.
        let parsedSignatures = dkimSignatures.map(Self.parseDKIMSignature)
        let coveringSignatures = parsedSignatures.filter { $0.coversListUnsubscribeHeaders }

        guard !coveringSignatures.isEmpty else {
            return fallback(.dkimSignatureMissingUnsubscribeHeaders)
        }

        for passResult in passingDKIMResults {
            if let matchedSig = coveringSignatures.first(where: { Self.signature($0, matches: passResult) }) {
                return .oneClickPost(
                    url: httpsURL,
                    fallbackMailto: mailtoURL,
                    verifiedDomain: matchedSig.domain ?? passResult.headerDomain
                )
            }
        }

        return fallback(.dkimSignatureMissingUnsubscribeHeaders)
    }

    /// Convenience overload that parses a raw RFC 2369 `List-Unsubscribe` header string
    /// (e.g. `"<https://example.com/unsub>, <mailto:unsub@example.com>"`).
    public func validate(
        authenticationResults: [String],
        dkimSignatures: [String],
        rawListUnsubscribe: String?,
        listUnsubscribePost: String?
    ) -> UnsubscribeDecision {
        let urls = rawListUnsubscribe.map(Self.parseListUnsubscribeHeader) ?? []
        return validate(
            authenticationResults: authenticationResults,
            dkimSignatures: dkimSignatures,
            listUnsubscribeURLs: urls,
            listUnsubscribePost: listUnsubscribePost
        )
    }

    // MARK: - Header Parsers

    /// Extracts angle-bracketed URLs from a raw RFC 2369 `List-Unsubscribe` header.
    public static func parseListUnsubscribeHeader(_ header: String) -> [String] {
        let unfolded = unfoldHeader(header)
        var urls: [String] = []
        var idx = unfolded.startIndex
        while idx < unfolded.endIndex {
            if unfolded[idx] == "<" {
                let start = unfolded.index(after: idx)
                if let end = unfolded[start...].firstIndex(of: ">") {
                    let candidate = unfolded[start..<end]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty {
                        urls.append(candidate)
                    }
                    idx = unfolded.index(after: end)
                    continue
                }
            }
            idx = unfolded.index(after: idx)
        }
        return urls
    }

    /// Returns `true` if `List-Unsubscribe-Post` specifies `List-Unsubscribe=One-Click` (RFC 8058 §3.1).
    public static func isOneClickPostHeader(_ header: String?) -> Bool {
        guard let header else { return false }
        let unfolded = unfoldHeader(header)
        let parts = unfolded.split(separator: ";")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if let eq = trimmed.firstIndex(of: "=") {
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if key == "list-unsubscribe" && value == "one-click" {
                    return true
                }
            }
        }
        return false
    }

    /// Parses `dkim=...` clauses from an `Authentication-Results` header if its `authserv-id` is trusted.
    public func parseAuthenticationResults(_ header: String) -> [DKIMAuthResult] {
        let unfolded = Self.stripRFC5322Comments(Self.unfoldHeader(header))
        let segments = unfolded.split(separator: ";", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let firstSegment = segments.first, !firstSegment.isEmpty else {
            return []
        }

        // First token of segment 0 is the `authserv-id` (optional trailing version number separated by space).
        let authservToken = firstSegment.split(whereSeparator: { $0.isWhitespace }).first
            .map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            .lowercased() ?? ""

        guard isTrustedAuthservID(authservToken) else {
            return []
        }

        var results: [DKIMAuthResult] = []
        for segment in segments.dropFirst() where !segment.isEmpty {
            let tokens = tokenizeAuthResultSegment(segment)
            guard let first = tokens.first else { continue }
            let methodPair = first.split(separator: "=", maxSplits: 1)
            guard methodPair.count == 2 else { continue }
            let method = methodPair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let outcome = methodPair[1].trimmingCharacters(in: .whitespaces).lowercased()
            guard method == "dkim" else { continue }

            var headerD: String?
            var headerS: String?
            var headerB: String?

            for prop in tokens.dropFirst() {
                let kv = prop.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                let rawVal = kv[1].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                switch key {
                case "header.d":
                    headerD = rawVal.lowercased()
                case "header.s":
                    headerS = rawVal.lowercased()
                case "header.b":
                    headerB = rawVal.filter { !$0.isWhitespace }
                default:
                    break
                }
            }

            results.append(
                DKIMAuthResult(
                    authservID: authservToken,
                    result: outcome,
                    headerDomain: headerD,
                    headerSelector: headerS,
                    headerSignaturePrefix: headerB
                )
            )
        }

        return results
    }

    /// Parses a raw RFC 6376 `DKIM-Signature` header value into domain, selector, signed headers (`h=`), and signature (`b=`).
    public static func parseDKIMSignature(_ header: String) -> ParsedDKIMSignature {
        let unfolded = unfoldHeader(header)
        var domain: String?
        var selector: String?
        var signedHeaders: [String] = []
        var signatureValue: String?

        for part in unfolded.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let tag = part[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = part[part.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)

            switch tag {
            case "d":
                domain = value.lowercased()
            case "s":
                selector = value.lowercased()
            case "h":
                signedHeaders = value
                    .split(separator: ":")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            case "b":
                signatureValue = value.filter { !$0.isWhitespace }
            default:
                break
            }
        }

        return ParsedDKIMSignature(
            domain: domain,
            selector: selector,
            signedHeaders: signedHeaders,
            signatureValue: signatureValue
        )
    }

    // MARK: - Helpers

    public func isTrustedAuthservID(_ authservID: String) -> Bool {
        let host = authservID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return false }
        for trusted in trustedAuthservDomains {
            if host == trusted || host.hasSuffix("." + trusted) {
                return true
            }
        }
        return false
    }

    private static func signature(_ sig: ParsedDKIMSignature, matches auth: DKIMAuthResult) -> Bool {
        if let authDomain = auth.headerDomain {
            guard let sigDomain = sig.domain, sigDomain == authDomain else {
                return false
            }
        }
        if let authSelector = auth.headerSelector {
            guard let sigSelector = sig.selector, sigSelector == authSelector else {
                return false
            }
        }
        if let authB = auth.headerSignaturePrefix, !authB.isEmpty {
            guard let sigB = sig.signatureValue, sigB.hasPrefix(authB) else {
                return false
            }
        }
        return true
    }

    private static func unfoldHeader(_ header: String) -> String {
        header
            .replacingOccurrences(of: "\r\n ", with: " ")
            .replacingOccurrences(of: "\r\n\t", with: " ")
            .replacingOccurrences(of: "\n ", with: " ")
            .replacingOccurrences(of: "\n\t", with: " ")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// Strips RFC 5322 parenthesized comments `( ... )` respecting nested parens and quoted strings.
    private static func stripRFC5322Comments(_ input: String) -> String {
        var out = String()
        out.reserveCapacity(input.count)
        let chars = Array(input)
        var i = 0
        var commentDepth = 0
        var inQuotes = false

        while i < chars.count {
            let c = chars[i]
            if commentDepth > 0 {
                if c == "\\" && i + 1 < chars.count {
                    i += 2
                    continue
                }
                if c == "(" { commentDepth += 1 }
                else if c == ")" {
                    commentDepth -= 1
                    if commentDepth == 0 {
                        out.append(" ")
                    }
                }
                i += 1
                continue
            }

            if inQuotes {
                out.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    out.append(chars[i])
                } else if c == "\"" {
                    inQuotes = false
                }
                i += 1
                continue
            }

            if c == "\"" {
                inQuotes = true
                out.append(c)
            } else if c == "(" {
                commentDepth = 1
            } else {
                out.append(c)
            }
            i += 1
        }
        return out
    }

    /// Splits a single `Authentication-Results` resinfo segment into `key=value` tokens,
    /// keeping quoted values intact.
    private func tokenizeAuthResultSegment(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = String()
        var inQuotes = false
        let chars = Array(segment)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                current.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    current.append(chars[i])
                } else if c == "\"" {
                    inQuotes = false
                }
            } else if c == "\"" {
                inQuotes = true
                current.append(c)
            } else if c.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(c)
            }
            i += 1
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}
