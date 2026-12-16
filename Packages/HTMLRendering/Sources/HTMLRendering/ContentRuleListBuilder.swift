import Foundation
#if canImport(WebKit)
import WebKit
#endif

/// Builds WebKit `WKContentRuleList` JSON rules implementing a strict default-deny network policy.
///
/// Every network request (`srcset`, `<picture><source>`, CSS `url()`, `@import`, `@font-face`,
/// `image-set()`, `<script>`, `fetch`, beacons, and any sanitizer bypass) is blocked unless
/// explicitly allowed:
/// 1. `about:` documents (for `loadHTMLString(_:baseURL: nil)`)
/// 2. `fastermail-cid:` inline attachments served locally by ``CIDSchemeHandler``
/// 3. Safe raster `data:image/*` inline images (never `data:image/svg+xml` or `data:text/html`)
/// 4. The configured Fastermail safe image proxy origin (images only, when remote images are enabled)
public struct ContentRuleListBuilder: Sendable, Equatable {
    /// Allowed proxy scheme (`"https"` or `"http"`).
    public let proxyScheme: String?
    /// Allowed proxy host (e.g. `"proxy.fastermail.app"` or `"127.0.0.1"`).
    public let proxyHost: String?
    /// Optional non-default proxy port (e.g. local test server port).
    public let proxyPort: Int?
    /// Optional path prefix on the proxy host (defaults to `"/img"` to restrict loads to the image proxy endpoint).
    public let proxyPathPrefix: String?
    /// Whether proxied remote images are allowed (set to `false` when remote image loading is disabled).
    public let allowProxiedImages: Bool
    /// When `true` and no proxy host rule is emitted, permits direct `https://` image loads (`resourceType: ["image"]`)
    /// so remote images still load when the optional image proxy has not been configured/registered yet.
    public let allowDirectHTTPSImages: Bool

    /// Creates a rule builder allowing `fastermail-cid:` and optionally an HTTPS proxy host.
    public init(
        proxyHost: String? = nil,
        proxyPathPrefix: String? = "/img",
        allowProxiedImages: Bool = true,
        allowDirectHTTPSImages: Bool = false
    ) {
        if let raw = proxyHost?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://"),
               let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(),
               let host = url.host,
               !host.isEmpty {
                self.proxyScheme = scheme
                self.proxyHost = host.lowercased()
                self.proxyPort = url.port
            } else {
                self.proxyScheme = "https"
                self.proxyHost = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
                self.proxyPort = nil
            }
        } else {
            self.proxyScheme = nil
            self.proxyHost = nil
            self.proxyPort = nil
        }
        self.proxyPathPrefix = proxyPathPrefix
        self.allowProxiedImages = allowProxiedImages
        self.allowDirectHTTPSImages = allowDirectHTTPSImages
    }

    /// Creates a rule builder from a full proxy base URL (supports both production `https://`
    /// and local `http://127.0.0.1:<port>` test servers).
    public init(
        proxyBaseURL: URL?,
        proxyPathPrefix: String? = "/img",
        allowProxiedImages: Bool = true,
        allowDirectHTTPSImages: Bool = false
    ) {
        if let url = proxyBaseURL,
           let scheme = url.scheme?.lowercased(),
           (scheme == "https" || scheme == "http"),
           let host = url.host,
           !host.isEmpty {
            self.proxyScheme = scheme
            self.proxyHost = host.lowercased()
            self.proxyPort = url.port
            let basePath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let prefix = proxyPathPrefix, !prefix.isEmpty {
                let cleanPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                self.proxyPathPrefix = basePath.isEmpty ? "/\(cleanPrefix)" : "/\(basePath)/\(cleanPrefix)"
            } else {
                self.proxyPathPrefix = basePath.isEmpty ? nil : "/\(basePath)"
            }
        } else {
            self.proxyScheme = nil
            self.proxyHost = nil
            self.proxyPort = nil
            self.proxyPathPrefix = proxyPathPrefix
        }
        self.allowProxiedImages = allowProxiedImages
        self.allowDirectHTTPSImages = allowDirectHTTPSImages
    }

    /// Structured representation of a single WebKit content-blocking rule.
    public struct Rule: Codable, Sendable, Equatable {
        public struct Trigger: Codable, Sendable, Equatable {
            public let urlFilter: String
            public let resourceType: [String]?

            enum CodingKeys: String, CodingKey {
                case urlFilter = "url-filter"
                case resourceType = "resource-type"
            }

            public init(urlFilter: String, resourceType: [String]? = nil) {
                self.urlFilter = urlFilter
                self.resourceType = resourceType
            }
        }

        public struct Action: Codable, Sendable, Equatable {
            public let type: String

            public init(type: String) {
                self.type = type
            }
        }

        public let trigger: Trigger
        public let action: Action

        public init(trigger: Trigger, action: Action) {
            self.trigger = trigger
            self.action = action
        }
    }

    /// Builds the ordered array of WebKit content-blocking rules.
    ///
    /// Note: WebKit content rule lists evaluate rules sequentially and do not support regex
    /// alternation (`|`) or lookaheads (`(?!...)`). Therefore we emit a catch-all `block` rule
    /// first, followed by explicit `ignore-previous-rules` allow rules for permitted schemes/origins.
    public func buildRules() -> [Rule] {
        var rules: [Rule] = []

        // 1. Default-deny: block ALL loads of every resource type.
        rules.append(
            Rule(
                trigger: .init(urlFilter: ".*"),
                action: .init(type: "block")
            )
        )

        // 2. Allow local about: documents for `WKWebView.loadHTMLString(_:baseURL: nil)`.
        rules.append(
            Rule(
                trigger: .init(urlFilter: "^about:", resourceType: ["document"]),
                action: .init(type: "ignore-previous-rules")
            )
        )

        // 3. Allow local `fastermail-cid:` inline attachment loads (served via CIDSchemeHandler).
        rules.append(
            Rule(
                trigger: .init(urlFilter: "^fastermail-cid:"),
                action: .init(type: "ignore-previous-rules")
            )
        )

        // 4. Allow safe raster `data:image/*` images (never SVG or HTML).
        let safeRasterSubtypes = ["png", "jpeg", "jpg", "gif", "webp", "avif", "bmp", "x-icon"]
        for subtype in safeRasterSubtypes {
            rules.append(
                Rule(
                    trigger: .init(
                        urlFilter: "^data:image/\(subtype)[;,]",
                        resourceType: ["image"]
                    ),
                    action: .init(type: "ignore-previous-rules")
                )
            )
        }

        // 5. Allow image loads from the configured Fastermail proxy host, or direct HTTPS images
        //    when remote images are enabled without an active proxy key.
        if allowProxiedImages, let scheme = proxyScheme, let host = proxyHost, !host.isEmpty {
            let escapedHost = Self.escapeRegexLiteral(host)
            let portPattern = proxyPort.map { ":\($0)" } ?? ""
            let pathPattern: String
            if let prefix = proxyPathPrefix, !prefix.isEmpty {
                let normalizedPrefix = prefix.hasPrefix("/") ? prefix : "/\(prefix)"
                pathPattern = Self.escapeRegexLiteral(normalizedPrefix) + "[/?]"
            } else {
                pathPattern = "/"
            }
            let filter = "^\(scheme)://\(escapedHost)\(portPattern)\(pathPattern)"
            rules.append(
                Rule(
                    trigger: .init(urlFilter: filter, resourceType: ["image"]),
                    action: .init(type: "ignore-previous-rules")
                )
            )
        } else if allowDirectHTTPSImages {
            rules.append(
                Rule(
                    trigger: .init(urlFilter: "^https://", resourceType: ["image"]),
                    action: .init(type: "ignore-previous-rules")
                )
            )
        }

        return rules
    }

    /// Serializes the rule list to UTF-8 JSON suitable for `WKContentRuleListStore.compileContentRuleList`.
    public func buildJSON(prettyPrinted: Bool = false) throws -> String {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        let data = try encoder.encode(buildRules())
        guard let json = String(data: data, encoding: .utf8) else {
            throw ContentRuleListError.encodingFailed
        }
        return json
    }

    /// Deterministic cache identifier for `WKContentRuleListStore`.
    public var ruleListIdentifier: String {
        let originPart: String
        if allowProxiedImages, let scheme = proxyScheme, let host = proxyHost {
            let portPart = proxyPort.map { "-\($0)" } ?? ""
            originPart = "\(scheme)-\(host)\(portPart)"
        } else if allowDirectHTTPSImages {
            originPart = "direct-https-images"
        } else {
            originPart = "no-remote-images"
        }
        return "com.davidsansome.fastermail.rules.v1.\(originPart)"
    }

    #if canImport(WebKit)
    /// Compiles this rule list into a `WKContentRuleList` using the given `WKContentRuleListStore`.
    @MainActor
    public func compile(
        identifier: String? = nil,
        store: WKContentRuleListStore? = nil
    ) async throws -> WKContentRuleList {
        let json = try buildJSON()
        let resolvedStore = store ?? WKContentRuleListStore.default()
        guard let resolvedStore else {
            throw ContentRuleListError.storeUnavailable
        }
        let id = identifier ?? ruleListIdentifier
        return try await withCheckedThrowingContinuation { continuation in
            resolvedStore.compileContentRuleList(
                forIdentifier: id,
                encodedContentRuleList: json
            ) { ruleList, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let ruleList {
                    continuation.resume(returning: ruleList)
                } else {
                    continuation.resume(throwing: ContentRuleListError.compilationReturnedNil)
                }
            }
        }
    }
    #endif

    private static func escapeRegexLiteral(_ literal: String) -> String {
        let metacharacters: Set<Character> = [".", "^", "$", "*", "+", "?", "(", ")", "[", "]", "{", "}", "\\", "|"]
        var escaped = String()
        escaped.reserveCapacity(literal.count + 4)
        for ch in literal {
            if metacharacters.contains(ch) {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        return escaped
    }
}

public enum ContentRuleListError: Error, Sendable, Equatable {
    case encodingFailed
    case storeUnavailable
    case compilationReturnedNil
}
