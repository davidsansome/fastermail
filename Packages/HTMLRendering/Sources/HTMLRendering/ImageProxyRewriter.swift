import CryptoKit
import Foundation

/// Rewrites remote `http://` and `https://` image URLs in HTML emails to signed Fastermail
/// Safe Image Proxy URLs using CryptoKit `HMAC<SHA256>`.
///
/// Proxy URL format:
/// `<proxyBaseURL>/img?did=<deviceId>&u=<base64url>&exp=<nextWeekBucketEnd>&sig=<base64url-hmac>`
///
/// Where:
/// - `u` is unpadded RFC 4648 §5 base64url of the UTF-8 target image URL
/// - `exp` is the Unix timestamp of the end of the *next* 7-day UTC bucket
///   (`(floor(now / 604800) + 2) * 604800`), keeping rewritten URLs stable across an entire week
///   for high `URLCache` hit rates while retaining at least 7 days of validity across rollovers
/// - `sig` is unpadded base64url of `HMAC-SHA256(deviceKey, "v1|" + u + "|" + exp)`
public struct ImageProxyRewriter: Sendable, Equatable {
    /// Duration of one weekly cache bucket in seconds (7 days = 604,800 s).
    public static let weekBucketSeconds: Int64 = 7 * 24 * 60 * 60

    /// Base URL of the Fastermail proxy (e.g. `https://proxy.fastermail.app`).
    public let proxyBaseURL: URL
    /// Per-device identifier passed in the `did` query parameter.
    public let deviceId: String
    /// Raw per-device HMAC key bytes (typically 32 bytes derived by the proxy at registration).
    private let deviceKeyData: Data

    /// Creates a rewriter with raw `deviceKey` bytes.
    public init(proxyBaseURL: URL, deviceId: String, deviceKey: Data) {
        self.proxyBaseURL = proxyBaseURL
        self.deviceId = deviceId
        self.deviceKeyData = deviceKey
    }

    /// Creates a rewriter from a `CryptoKit.SymmetricKey`.
    public init(proxyBaseURL: URL, deviceId: String, deviceKey: SymmetricKey) {
        let data = deviceKey.withUnsafeBytes { Data($0) }
        self.init(proxyBaseURL: proxyBaseURL, deviceId: deviceId, deviceKey: data)
    }

    /// Creates a rewriter from a base64url-encoded (padded or unpadded) `deviceKey` string
    /// as returned by `POST /push/register`.
    public init?(proxyBaseURL: URL, deviceId: String, base64URLDeviceKey: String) {
        guard let data = Base64URL.decode(base64URLDeviceKey), !data.isEmpty else {
            return nil
        }
        self.init(proxyBaseURL: proxyBaseURL, deviceId: deviceId, deviceKey: data)
    }

    // MARK: - Bucket & Signing

    /// Computes the end of the *next* weekly UTC bucket (`(floor(now / 604800) + 2) * 604800`).
    ///
    /// Guarantees:
    /// - Constant output for all timestamps within the same weekly bucket (`URLCache`-friendly)
    /// - Always strictly in the future with 7 to 14 days remaining (never expires mid-load across a rollover
    ///   and always within the proxy's 14-day maximum `exp` window)
    public static func nextWeekBucketEnd(for date: Date = Date()) -> Int64 {
        let unixSeconds = Int64(floor(date.timeIntervalSince1970))
        let currentBucket: Int64
        if unixSeconds >= 0 {
            currentBucket = unixSeconds / weekBucketSeconds
        } else {
            currentBucket = (unixSeconds - weekBucketSeconds + 1) / weekBucketSeconds
        }
        return (currentBucket + 2) * weekBucketSeconds
    }

    /// Computes unpadded base64url `HMAC-SHA256(deviceKey, "v1|" + u + "|" + exp)`.
    public func computeSignature(encodedURL u: String, expires exp: Int64) -> String {
        let message = "v1|\(u)|\(exp)"
        let key = SymmetricKey(data: deviceKeyData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return Base64URL.encode(Data(mac))
    }

    /// Computes unpadded base64url `HMAC-SHA256(deviceKey, "v1|unsub|" + u + "|" + exp)`
    /// for the authenticated one-click unsubscribe proxy (`POST /unsub`).
    public func computeUnsubscribeSignature(encodedURL u: String, expires exp: Int64) -> String {
        let message = "v1|unsub|\(u)|\(exp)"
        let key = SymmetricKey(data: deviceKeyData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return Base64URL.encode(Data(mac))
    }

    /// Verifies a proxy image signature (`v1|u|exp`) using CryptoKit constant-time comparison.
    public func verifySignature(_ sig: String, encodedURL u: String, expires exp: Int64) -> Bool {
        guard let sigData = Base64URL.decode(sig) else { return false }
        let message = "v1|\(u)|\(exp)"
        let key = SymmetricKey(data: deviceKeyData)
        return HMAC<SHA256>.isValidAuthenticationCode(sigData, authenticating: Data(message.utf8), using: key)
    }

    /// Rewrites a single remote `http://` or `https://` image URL to a signed proxy URL.
    ///
    /// Security invariants:
    /// - Returns `nil` if `targetURL` is not an `http://` or `https://` URL (e.g. `fastermail-cid:` or `data:`).
    /// - Never blindly passes through inbound URLs already pointing at `proxyBaseURL/img`: decodes `u`,
    ///   rejects malformed/nested proxy URLs, runs tracker detection on the inner URL, and re-signs with
    ///   THIS device's `deviceId` and `deviceKey`.
    /// - Refuses to proxy any URL flagged by `trackerStripper.isTrackerURL(_:)`.
    public func proxiedURL(
        for targetURL: URL,
        now: Date = Date(),
        trackerStripper: TrackerStripper? = TrackerStripper()
    ) -> URL? {
        guard let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = targetURL.host, !host.isEmpty else {
            return nil
        }

        // Never blindly trust inbound URLs pointing at our proxy's `/img` endpoint:
        // decode `u`, verify it's a safe non-proxy http(s) URL, run tracker checks, and re-sign with this device's key.
        let effectiveTargetURL: URL
        if isAlreadyProxied(targetURL) {
            guard let decodedInner = decodeInnerTargetURL(fromProxyURL: targetURL),
                  !isAlreadyProxied(decodedInner) else {
                return nil
            }
            effectiveTargetURL = decodedInner
        } else {
            effectiveTargetURL = targetURL
        }

        // Skip proxying any tracker URL (direct or unwrapped from an inbound proxy URL).
        if let trackerStripper, trackerStripper.isTrackerURL(effectiveTargetURL) {
            return nil
        }

        let u = Base64URL.encode(Data(effectiveTargetURL.absoluteString.utf8))
        let exp = Self.nextWeekBucketEnd(for: now)
        let sig = computeSignature(encodedURL: u, expires: exp)

        return buildProxyEndpointURL(pathSuffix: "/img", u: u, exp: exp, sig: sig)
    }

    /// Builds a signed URL for the authenticated one-click unsubscribe proxy (`POST /unsub`).
    public func proxiedUnsubscribeURL(for targetURL: URL, now: Date = Date()) -> URL? {
        guard let scheme = targetURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = targetURL.host, !host.isEmpty else {
            return nil
        }
        let u = Base64URL.encode(Data(targetURL.absoluteString.utf8))
        let exp = Self.nextWeekBucketEnd(for: now)
        let sig = computeUnsubscribeSignature(encodedURL: u, expires: exp)

        return buildProxyEndpointURL(pathSuffix: "/unsub", u: u, exp: exp, sig: sig)
    }

    /// Builds a signed URL for the icon of the website at `domain` (`GET /icon`).
    public func siteIconURL(forDomain domain: String, now: Date = Date()) -> URL? {
        let u = Base64URL.encode(Data(domain.utf8))
        let exp = Self.nextWeekBucketEnd(for: now)
        let key = SymmetricKey(data: deviceKeyData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data("v1|icon|\(u)|\(exp)".utf8), using: key)
        return buildProxyEndpointURL(pathSuffix: "/icon", u: u, exp: exp, sig: Base64URL.encode(Data(mac)))
    }

    /// Rewrites all remaining safe `http://`/`https://` `<img src>`, `<input src>`, `<source src>`,
    /// `srcset` (`<img>`/`<source>`), `background`, and `poster` attributes, and CSS `url()` values, in the
    /// HTML to signed proxy URLs.
    ///
    /// Tracker URLs and malformed/tracker inbound `/img` URLs are stripped instead of proxied or passed through.
    public func rewriteHTML(
        _ html: String,
        now: Date = Date(),
        trackerStripper: TrackerStripper? = TrackerStripper()
    ) -> String {
        let tokens = HTMLTokenizer.tokenize(html)
        var rewritten: [HTMLToken] = []
        rewritten.reserveCapacity(tokens.count)

        for token in tokens {
            switch token {
            case .startTag(let name, let attributes, let selfClosing):
                let newAttrs = rewriteAttributes(
                    attributes,
                    tagName: name,
                    now: now,
                    trackerStripper: trackerStripper
                )
                rewritten.append(.startTag(name: name, attributes: newAttrs, selfClosing: selfClosing))
            case .rawTextElement(let name, let attributes, let content) where name == "style":
                let newCSS = rewriteCSS(content, now: now, trackerStripper: trackerStripper)
                rewritten.append(.rawTextElement(name: name, attributes: attributes, content: newCSS))
            default:
                rewritten.append(token)
            }
        }

        return HTMLTokenizer.serialize(rewritten)
    }

    // MARK: - Helpers

    private enum URLRewriteOutcome {
        case rewritten(String)
        case strip
        case keepOriginal
    }

    private func rewriteAttributes(
        _ attributes: [HTMLAttribute],
        tagName: String,
        now: Date,
        trackerStripper: TrackerStripper?
    ) -> [HTMLAttribute] {
        var result: [HTMLAttribute] = []
        result.reserveCapacity(attributes.count)

        for attr in attributes {
            switch attr.name {
            case "src" where tagName == "img" || tagName == "input" || tagName == "source":
                guard let raw = attr.value else {
                    result.append(attr)
                    continue
                }
                switch rewriteSingleURLString(raw, now: now, trackerStripper: trackerStripper) {
                case .rewritten(let proxied):
                    result.append(HTMLAttribute(name: attr.name, value: proxied))
                case .keepOriginal:
                    result.append(attr)
                case .strip:
                    continue
                }

            case "background", "poster":
                guard let raw = attr.value else {
                    result.append(attr)
                    continue
                }
                switch rewriteSingleURLString(raw, now: now, trackerStripper: trackerStripper) {
                case .rewritten(let proxied):
                    result.append(HTMLAttribute(name: attr.name, value: proxied))
                case .keepOriginal:
                    result.append(attr)
                case .strip:
                    continue
                }

            case "style":
                let css = attr.value.map { rewriteCSS($0, now: now, trackerStripper: trackerStripper) }
                result.append(HTMLAttribute(name: attr.name, value: css))

            case "srcset":
                if let raw = attr.value {
                    let candidates = HTMLSanitizer.parseSrcset(raw)
                    var mapped: [String] = []
                    mapped.reserveCapacity(candidates.count)
                    for candidate in candidates {
                        let resolvedURL: String?
                        switch rewriteSingleURLString(candidate.url, now: now, trackerStripper: trackerStripper) {
                        case .rewritten(let proxied):
                            resolvedURL = proxied
                        case .keepOriginal:
                            resolvedURL = candidate.url
                        case .strip:
                            resolvedURL = nil
                        }
                        if let urlStr = resolvedURL {
                            if let desc = candidate.descriptor, !desc.isEmpty {
                                mapped.append("\(urlStr) \(desc)")
                            } else {
                                mapped.append(urlStr)
                            }
                        }
                    }
                    if !mapped.isEmpty {
                        result.append(HTMLAttribute(name: "srcset", value: mapped.joined(separator: ", ")))
                    }
                } else {
                    result.append(attr)
                }

            default:
                result.append(attr)
            }
        }

        return result
    }

    private static let cssRemoteURLRegex = try? NSRegularExpression(
        pattern: #"url\(\s*(["']?)((?:https?:)?//[^"'()\\\s]+)\1\s*\)"#,
        options: .caseInsensitive
    )

    /// Rewrites remote `url(...)` values, such as background images. URLs written with CSS escapes are left
    /// alone, so the content rules block them.
    private func rewriteCSS(_ css: String, now: Date, trackerStripper: TrackerStripper?) -> String {
        guard css.contains("//"), let regex = Self.cssRemoteURLRegex else { return css }
        var result = css
        for match in regex.matches(in: css, range: NSRange(css.startIndex..., in: css)).reversed() {
            guard let fullRange = Range(match.range, in: css),
                  let urlRange = Range(match.range(at: 2), in: css) else { continue }
            let replacement: String
            switch rewriteSingleURLString(String(css[urlRange]), now: now, trackerStripper: trackerStripper) {
            case .rewritten(let proxied): replacement = "url(\"\(proxied)\")"
            case .strip: replacement = "none"
            case .keepOriginal: continue
            }
            result.replaceSubrange(fullRange, with: replacement)
        }
        return result
    }

    private func rewriteSingleURLString(
        _ raw: String,
        now: Date,
        trackerStripper: TrackerStripper?
    ) -> URLRewriteOutcome {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .keepOriginal }
        let normalized = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .keepOriginal
        }
        guard let proxied = proxiedURL(for: url, now: now, trackerStripper: trackerStripper) else {
            return .strip
        }
        return .rewritten(proxied.absoluteString)
    }

    private func decodeInnerTargetURL(fromProxyURL url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let encodedU = components.queryItems?.first(where: { $0.name == "u" })?.value,
              let decodedData = Base64URL.decode(encodedU),
              let decodedString = String(data: decodedData, encoding: .utf8) else {
            return nil
        }
        let trimmed = decodedString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let innerURL = URL(string: trimmed),
              let scheme = innerURL.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = innerURL.host, !host.isEmpty else {
            return nil
        }
        return innerURL
    }

    private func isAlreadyProxied(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == proxyBaseURL.scheme?.lowercased(),
              url.host?.lowercased() == proxyBaseURL.host?.lowercased(),
              url.port == proxyBaseURL.port else {
            return false
        }
        let basePath = proxyBaseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let expectedPrefix = basePath.isEmpty ? "/img" : "/\(basePath)/img"
        return url.path == expectedPrefix || url.path.hasPrefix(expectedPrefix + "/")
    }

    private func buildProxyEndpointURL(pathSuffix: String, u: String, exp: Int64, sig: String) -> URL? {
        guard var components = URLComponents(url: proxyBaseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let existingPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanSuffix = pathSuffix.hasPrefix("/") ? pathSuffix : "/\(pathSuffix)"
        components.path = existingPath.isEmpty ? cleanSuffix : "/\(existingPath)\(cleanSuffix)"
        components.queryItems = [
            URLQueryItem(name: "did", value: deviceId),
            URLQueryItem(name: "u", value: u),
            URLQueryItem(name: "exp", value: String(exp)),
            URLQueryItem(name: "sig", value: sig),
        ]
        return components.url
    }
}

/// Unpadded RFC 4648 §5 Base64URL encoding and decoding helpers.
public enum Base64URL {
    /// Encodes raw bytes as unpadded base64url (`+` -> `-`, `/` -> `_`, `=` stripped).
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decodes padded or unpadded base64url strings into raw bytes.
    public static func decode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}
