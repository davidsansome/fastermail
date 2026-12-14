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
    /// Returns `nil` if `targetURL` is not an `http://` or `https://` URL (e.g. `fastermail-cid:` or `data:`),
    /// or returns `targetURL` unchanged if it already points to `proxyBaseURL`.
    public func proxiedURL(for targetURL: URL, now: Date = Date()) -> URL? {
        guard let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = targetURL.host, !host.isEmpty else {
            return nil
        }

        // Avoid double-proxying URLs that already point to our proxy origin + /img
        if isAlreadyProxied(targetURL) {
            return targetURL
        }

        let u = Base64URL.encode(Data(targetURL.absoluteString.utf8))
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

    /// Rewrites all remaining safe `http://`/`https://` `<img src>`, `srcset` (`<img>`/`<source>`),
    /// `background`, and `poster` attributes in the HTML to signed proxy URLs.
    public func rewriteHTML(_ html: String, now: Date = Date()) -> String {
        let tokens = HTMLTokenizer.tokenize(html)
        var rewritten: [HTMLToken] = []
        rewritten.reserveCapacity(tokens.count)

        for token in tokens {
            switch token {
            case .startTag(let name, let attributes, let selfClosing):
                let newAttrs = rewriteAttributes(attributes, tagName: name, now: now)
                rewritten.append(.startTag(name: name, attributes: newAttrs, selfClosing: selfClosing))
            default:
                rewritten.append(token)
            }
        }

        return HTMLTokenizer.serialize(rewritten)
    }

    // MARK: - Helpers

    private func rewriteAttributes(
        _ attributes: [HTMLAttribute],
        tagName: String,
        now: Date
    ) -> [HTMLAttribute] {
        var result: [HTMLAttribute] = []
        result.reserveCapacity(attributes.count)

        for attr in attributes {
            switch attr.name {
            case "src" where tagName == "img" || tagName == "input" || tagName == "source":
                if let raw = attr.value, let proxied = rewriteSingleURLString(raw, now: now) {
                    result.append(HTMLAttribute(name: attr.name, value: proxied))
                } else {
                    result.append(attr)
                }

            case "background", "poster":
                if let raw = attr.value, let proxied = rewriteSingleURLString(raw, now: now) {
                    result.append(HTMLAttribute(name: attr.name, value: proxied))
                } else {
                    result.append(attr)
                }

            case "srcset":
                if let raw = attr.value {
                    let candidates = HTMLSanitizer.parseSrcset(raw)
                    let mapped = candidates.map { candidate -> String in
                        let urlStr = rewriteSingleURLString(candidate.url, now: now) ?? candidate.url
                        if let desc = candidate.descriptor, !desc.isEmpty {
                            return "\(urlStr) \(desc)"
                        }
                        return urlStr
                    }
                    result.append(HTMLAttribute(name: "srcset", value: mapped.joined(separator: ", ")))
                } else {
                    result.append(attr)
                }

            default:
                result.append(attr)
            }
        }

        return result
    }

    private func rewriteSingleURLString(_ raw: String, now: Date) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard let url = URL(string: normalized),
              let proxied = proxiedURL(for: url, now: now) else {
            return nil
        }
        return proxied.absoluteString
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
