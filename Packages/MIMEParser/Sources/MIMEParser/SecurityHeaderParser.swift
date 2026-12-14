import Foundation

/// Parses email security and list-management headers:
/// - `List-Unsubscribe` & `List-Unsubscribe-Post` (RFC 2369 / RFC 8058)
/// - `Authentication-Results` (RFC 8601)
/// - `DKIM-Signature` (RFC 6376)
public enum SecurityHeaderParser: Sendable {
    // MARK: - List-Unsubscribe / List-Unsubscribe-Post

    /// Parses `List-Unsubscribe` and optional `List-Unsubscribe-Post` headers.
    public static func parseListUnsubscribe(
        listUnsubscribe: String?,
        listUnsubscribePost: String?
    ) -> ListUnsubscribeHeader? {
        guard let rawUnsub = listUnsubscribe?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawUnsub.isEmpty else {
            return nil
        }

        // Extract `<...>` entries while ignoring `(comments)` only OUTSIDE angle brackets,
        // so valid URLs containing parentheses (e.g. `<https://x.test/u?id=(abc)>`) are preserved verbatim.
        let rawEntries = extractAngleBracketEntries(rawUnsub)

        var httpURLs: [URL] = []
        var mailtoURIs: [String] = []

        for entry in rawEntries {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
                if let url = URL(string: trimmed) {
                    httpURLs.append(url)
                }
            } else if lower.hasPrefix("mailto:") {
                mailtoURIs.append(trimmed)
            }
        }

        let postValue = listUnsubscribePost?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasOneClickPost: Bool
        if let postValue {
            let normalizedPost = HeaderParser.stripComments(postValue)
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\t", with: "")
                .lowercased()
            hasOneClickPost = normalizedPost.contains("list-unsubscribe=one-click")
        } else {
            hasOneClickPost = false
        }

        let hasHTTPS = httpURLs.contains { $0.scheme?.lowercased() == "https" }
        let supportsOneClick = hasOneClickPost && hasHTTPS

        return ListUnsubscribeHeader(
            httpURLs: httpURLs,
            mailtoURIs: mailtoURIs,
            rawEntries: rawEntries,
            oneClickPostValue: postValue?.isEmpty == true ? nil : postValue,
            supportsOneClickPost: supportsOneClick
        )
    }

    private static func extractAngleBracketEntries(_ input: String) -> [String] {
        var entries: [String] = []
        var current = ""
        var insideAngle = false
        var commentDepth = 0
        var escaped = false

        for ch in input {
            if insideAngle {
                if ch == ">" {
                    insideAngle = false
                    if !current.isEmpty {
                        entries.append(current)
                    }
                    current = ""
                } else if ch.isWhitespace {
                    // RFC 2369: whitespace inside angle-bracketed URIs (including CRLF `\r\n` clusters from header folding) is ignored.
                    continue
                } else {
                    current.append(ch)
                }
                continue
            }

            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && commentDepth > 0 {
                escaped = true
                continue
            }
            if ch == "(" {
                commentDepth += 1
                continue
            }
            if ch == ")" && commentDepth > 0 {
                commentDepth -= 1
                continue
            }
            if commentDepth == 0 && ch == "<" {
                insideAngle = true
                current = ""
            }
        }
        return entries
    }

    // MARK: - Authentication-Results (RFC 8601)

    /// Parses a single RFC 8601 `Authentication-Results` header value.
    public static func parseAuthenticationResults(_ rawValue: String) -> AuthenticationResultsHeader? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let cleaned = HeaderParser.stripComments(trimmed)
        let segments = HeaderParser.splitSemicolonSeparated(cleaned)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = segments.first else { return nil }

        // First segment: `authserv-id [authres-version]`
        let firstTokens = tokenizeAuthTokens(first)
        guard let authservID = firstTokens.first, !authservID.isEmpty else { return nil }
        let version: Int? = firstTokens.count >= 2 ? Int(firstTokens[1]) : nil

        var entries: [AuthenticationResultEntry] = []
        for segment in segments.dropFirst() {
            if segment.lowercased() == "none" {
                continue
            }
            if let entry = parseAuthResultSegment(segment) {
                entries.append(entry)
            }
        }

        return AuthenticationResultsHeader(
            authservID: authservID,
            version: version,
            results: entries
        )
    }

    private static func parseAuthResultSegment(_ segment: String) -> AuthenticationResultEntry? {
        let tokens = tokenizeAuthTokens(segment)
        guard !tokens.isEmpty else { return nil }

        // First item is `method[/version]=result` (possibly with spaces around `=`).
        var pairs: [(String, String)] = []
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if let eqIdx = tok.firstIndex(of: "=") {
                let key = String(tok[..<eqIdx])
                var val = String(tok[tok.index(after: eqIdx)...])
                if val.isEmpty && idx + 1 < tokens.count {
                    idx += 1
                    val = tokens[idx]
                }
                pairs.append((key, HeaderParser.unquoteParameterValue(val)))
                idx += 1
            } else if idx + 2 < tokens.count && tokens[idx + 1] == "=" {
                pairs.append((tok, HeaderParser.unquoteParameterValue(tokens[idx + 2])))
                idx += 3
            } else {
                idx += 1
            }
        }

        guard let firstPair = pairs.first else {
            return nil
        }

        // Strip optional `/version` on method (e.g. `dkim/1` -> `dkim`).
        let methodRaw = firstPair.0.split(separator: "/", maxSplits: 1).first.map(String.init) ?? firstPair.0
        let method = methodRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let result = firstPair.1.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !method.isEmpty, !result.isEmpty else { return nil }

        var reason: String?
        var properties: [String: String] = [:]

        for (key, value) in pairs.dropFirst() {
            let lowerKey = key.lowercased()
            if lowerKey == "reason" {
                reason = value
            } else if !lowerKey.isEmpty {
                properties[lowerKey] = value
            }
        }

        return AuthenticationResultEntry(
            method: method,
            result: result,
            reason: reason,
            properties: properties
        )
    }

    /// Tokenizes an `Authentication-Results` segment by whitespace while keeping quoted strings intact.
    private static func tokenizeAuthTokens(_ input: String) -> [String] {
        var tokens: [String] = []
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
            if !inQuotes && (ch == " " || ch == "\t" || ch == "\r" || ch == "\n") {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    // MARK: - DKIM-Signature (RFC 6376)

    /// Parses a single RFC 6376 `DKIM-Signature` header value.
    public static func parseDKIMSignature(_ rawValue: String) -> DKIMSignatureHeader? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let segments = trimmed.split(separator: ";", omittingEmptySubsequences: true)
        var tags: [String: String] = [:]

        for segment in segments {
            let part = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = String(part[part.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            tags[key] = val
        }

        guard !tags.isEmpty else { return nil }

        let signedHeaders: [String]
        if let hTag = tags["h"] {
            signedHeaders = hTag
                .split(separator: ":")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        } else {
            signedHeaders = []
        }

        let compactBase64: (String?) -> String? = { val in
            guard let val else { return nil }
            return val.filter { $0 != " " && $0 != "\t" && $0 != "\r" && $0 != "\n" }
        }

        return DKIMSignatureHeader(
            version: tags["v"],
            algorithm: tags["a"],
            domain: tags["d"]?.lowercased(),
            selector: tags["s"],
            canonicalization: tags["c"],
            signedHeaders: signedHeaders,
            bodyHash: compactBase64(tags["bh"]),
            signature: compactBase64(tags["b"]),
            timestamp: tags["t"].flatMap(Int.init),
            expiration: tags["x"].flatMap(Int.init),
            tags: tags
        )
    }
}
