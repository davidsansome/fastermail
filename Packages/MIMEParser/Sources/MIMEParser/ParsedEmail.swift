import Foundation

/// A single unfolded RFC 5322 / MIME header field.
public struct MIMEHeader: Hashable, Sendable, Codable {
    /// Original header field name preserving case (e.g., `"Content-Type"`).
    public let name: String
    /// Unfolded header value with surrounding linear whitespace trimmed.
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Ordered collection of MIME headers supporting fast case-insensitive lookup.
public struct MIMEHeaders: Hashable, Sendable, Codable {
    public let all: [MIMEHeader]

    public init(_ headers: [MIMEHeader] = []) {
        self.all = headers
    }

    /// Returns the first value matching `name` case-insensitively.
    public func firstValue(for name: String) -> String? {
        let needle = name.lowercased()
        for header in all where header.name.lowercased() == needle {
            return header.value
        }
        return nil
    }

    /// Returns all values matching `name` case-insensitively, preserving header order.
    public func values(for name: String) -> [String] {
        let needle = name.lowercased()
        return all.compactMap { $0.name.lowercased() == needle ? $0.value : nil }
    }

    /// Convenience case-insensitive lookup returning the first matching header value.
    public subscript(_ name: String) -> String? {
        firstValue(for: name)
    }

    /// Returns true if any header matches `name` case-insensitively.
    public func contains(_ name: String) -> Bool {
        firstValue(for: name) != nil
    }

    public var isEmpty: Bool {
        all.isEmpty
    }

    public var count: Int {
        all.count
    }
}

/// A parsed RFC 5322 email address (`Display Name <user@example.com>`).
public struct EmailAddress: Hashable, Sendable, Codable {
    /// Decoded optional display name (RFC 2047 decoded and unquoted).
    public let name: String?
    /// Addr-spec (`local-part@domain`).
    public let address: String

    public init(name: String? = nil, address: String) {
        self.name = name?.isEmpty == true ? nil : name
        self.address = address
    }

    /// Human-readable representation suitable for display.
    public var displayString: String {
        if let name, !name.isEmpty {
            return "\(name) <\(address)>"
        }
        return address
    }
}

/// Parsed MIME `Content-Type` header.
public struct ContentType: Hashable, Sendable, Codable {
    /// Lowercased top-level media type (e.g., `"text"`, `"multipart"`, `"application"`).
    public let type: String
    /// Lowercased subtype (e.g., `"plain"`, `"html"`, `"mixed"`, `"pdf"`).
    public let subtype: String
    /// Lowercased parameter names mapped to decoded parameter values (RFC 2231 & RFC 2047 aware).
    public let parameters: [String: String]

    public static let textPlainASCII = ContentType(
        type: "text",
        subtype: "plain",
        parameters: ["charset": "us-ascii"]
    )

    public static let messageRFC822 = ContentType(
        type: "message",
        subtype: "rfc822",
        parameters: [:]
    )

    public init(type: String, subtype: String, parameters: [String: String] = [:]) {
        self.type = type.lowercased()
        self.subtype = subtype.lowercased()
        self.parameters = parameters
    }

    /// Full lowercased MIME type string (e.g., `"text/html"`).
    public var mimeType: String {
        "\(type)/\(subtype)"
    }

    public var charset: String? {
        parameters["charset"]
    }

    public var boundary: String? {
        parameters["boundary"]
    }

    public var name: String? {
        parameters["name"]
    }

    public var isMultipart: Bool {
        type == "multipart"
    }

    public var isMessageRFC822: Bool {
        type == "message" && (subtype == "rfc822" || subtype == "global")
    }
}

/// Parsed MIME `Content-Disposition` header.
public struct ContentDisposition: Hashable, Sendable, Codable {
    /// Lowercased disposition type (e.g., `"inline"`, `"attachment"`).
    public let dispositionType: String
    /// Lowercased parameter names mapped to decoded parameter values (RFC 2231 & RFC 2047 aware).
    public let parameters: [String: String]

    public init(dispositionType: String, parameters: [String: String] = [:]) {
        self.dispositionType = dispositionType.lowercased()
        self.parameters = parameters
    }

    public var filename: String? {
        parameters["filename"]
    }

    public var isAttachment: Bool {
        dispositionType == "attachment"
    }

    public var isInline: Bool {
        dispositionType == "inline"
    }
}

/// An inline MIME resource referenced by `Content-ID` (`cid:`), typically inside `multipart/related`.
public struct InlinePart: Hashable, Sendable, Codable {
    /// Normalized Content-ID with enclosing `<` and `>` stripped.
    public let contentID: String
    public let mimeType: String
    public let filename: String?
    public let contentLocation: String?
    public let data: Data
    public let headers: MIMEHeaders

    public var size: Int {
        data.count
    }

    public init(
        contentID: String,
        mimeType: String,
        filename: String? = nil,
        contentLocation: String? = nil,
        data: Data,
        headers: MIMEHeaders = MIMEHeaders()
    ) {
        self.contentID = contentID
        self.mimeType = mimeType
        self.filename = filename
        self.contentLocation = contentLocation
        self.data = data
        self.headers = headers
    }
}

/// A file or embedded-message attachment extracted from a MIME message.
public struct MIMEAttachment: Hashable, Sendable, Codable {
    public let filename: String
    public let mimeType: String
    /// Normalized Content-ID (if the part also carried a `Content-ID`).
    public let contentID: String?
    public let isInline: Bool
    public let data: Data
    public let headers: MIMEHeaders
    /// Recursively parsed email when this attachment is a `message/rfc822` (`.eml`) part.
    public let embeddedEmail: ParsedEmail?

    public var size: Int {
        data.count
    }

    public init(
        filename: String,
        mimeType: String,
        contentID: String? = nil,
        isInline: Bool = false,
        data: Data,
        headers: MIMEHeaders = MIMEHeaders(),
        embeddedEmail: ParsedEmail? = nil
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.contentID = contentID
        self.isInline = isInline
        self.data = data
        self.headers = headers
        self.embeddedEmail = embeddedEmail
    }
}

/// Parsed `List-Unsubscribe` and `List-Unsubscribe-Post` header data (RFC 2369 / RFC 8058).
public struct ListUnsubscribeHeader: Hashable, Sendable, Codable {
    /// HTTP/HTTPS unsubscribe endpoints extracted from angle-bracketed entries.
    public let httpURLs: [URL]
    /// `mailto:` unsubscribe targets extracted from angle-bracketed entries (without `mailto:` prefix if pure address, or full raw URI in `mailtoURIs`).
    public let mailtoURIs: [String]
    /// All raw angle-bracketed entries in original order.
    public let rawEntries: [String]
    /// Raw value of the `List-Unsubscribe-Post` header, if present.
    public let oneClickPostValue: String?
    /// True when `List-Unsubscribe-Post` indicates `List-Unsubscribe=One-Click` and at least one HTTPS URL is present.
    ///
    /// - Important: This flag reflects header syntax only. Per RFC 8058, callers MUST also verify
    ///   a passing DKIM result from the topmost trusted receiving-MTA `Authentication-Results` header
    ///   and a matching `DKIM-Signature` whose `h=` covers both `list-unsubscribe` and `list-unsubscribe-post`
    ///   before issuing an automatic one-click POST.
    public let supportsOneClickPost: Bool

    public init(
        httpURLs: [URL],
        mailtoURIs: [String],
        rawEntries: [String],
        oneClickPostValue: String?,
        supportsOneClickPost: Bool
    ) {
        self.httpURLs = httpURLs
        self.mailtoURIs = mailtoURIs
        self.rawEntries = rawEntries
        self.oneClickPostValue = oneClickPostValue
        self.supportsOneClickPost = supportsOneClickPost
    }
}

/// A single method evaluation inside an RFC 8601 `Authentication-Results` header.
public struct AuthenticationResultEntry: Hashable, Sendable, Codable {
    /// Lowercased authentication method (e.g., `"dkim"`, `"spf"`, `"dmarc"`, `"arc"`).
    public let method: String
    /// Lowercased outcome (e.g., `"pass"`, `"fail"`, `"none"`, `"neutral"`, `"softfail"`, `"temperror"`, `"permerror"`).
    public let result: String
    /// Optional reason string from `reason=...` or comment.
    public let reason: String?
    /// Lowercased property keys (e.g., `"header.d"`, `"header.s"`, `"header.i"`, `"smtp.mailfrom"`).
    public let properties: [String: String]

    public init(
        method: String,
        result: String,
        reason: String? = nil,
        properties: [String: String] = [:]
    ) {
        self.method = method.lowercased()
        self.result = result.lowercased()
        self.reason = reason
        self.properties = properties
    }
}

/// Parsed RFC 8601 `Authentication-Results` header.
///
/// - Important: Senders can forge lower `Authentication-Results` headers. Security decisions
///   MUST inspect only the topmost `Authentication-Results` header whose `authservID` matches
///   your trusted receiving MTA.
public struct AuthenticationResultsHeader: Hashable, Sendable, Codable {
    /// The authentication service identifier (first token before `;`).
    public let authservID: String
    /// Optional authres-version integer.
    public let version: Int?
    /// Parsed method results.
    public let results: [AuthenticationResultEntry]

    public init(
        authservID: String,
        version: Int? = nil,
        results: [AuthenticationResultEntry] = []
    ) {
        self.authservID = authservID
        self.version = version
        self.results = results
    }
}

/// Parsed RFC 6376 `DKIM-Signature` header.
public struct DKIMSignatureHeader: Hashable, Sendable, Codable {
    public let version: String?
    public let algorithm: String?
    public let domain: String?
    public let selector: String?
    public let canonicalization: String?
    /// Lowercased list of header names signed in `h=`.
    public let signedHeaders: [String]
    public let bodyHash: String?
    public let signature: String?
    public let timestamp: Int?
    public let expiration: Int?
    /// All tag-value pairs keyed by lowercased tag name.
    public let tags: [String: String]

    public init(
        version: String? = nil,
        algorithm: String? = nil,
        domain: String? = nil,
        selector: String? = nil,
        canonicalization: String? = nil,
        signedHeaders: [String] = [],
        bodyHash: String? = nil,
        signature: String? = nil,
        timestamp: Int? = nil,
        expiration: Int? = nil,
        tags: [String: String] = [:]
    ) {
        self.version = version
        self.algorithm = algorithm
        self.domain = domain
        self.selector = selector
        self.canonicalization = canonicalization
        self.signedHeaders = signedHeaders
        self.bodyHash = bodyHash
        self.signature = signature
        self.timestamp = timestamp
        self.expiration = expiration
        self.tags = tags
    }

    /// Returns true if every header name in `headerNames` is covered by `h=` (case-insensitive).
    public func signsHeaders(_ headerNames: [String]) -> Bool {
        let covered = Set(signedHeaders)
        return headerNames.allSatisfy { covered.contains($0.lowercased()) }
    }
}

/// Fully parsed offline RFC 5322 / MIME email message.
public struct ParsedEmail: Hashable, Sendable, Codable {
    public let headers: MIMEHeaders
    public let subject: String?
    public let from: [EmailAddress]
    public let sender: EmailAddress?
    public let replyTo: [EmailAddress]
    public let to: [EmailAddress]
    public let cc: [EmailAddress]
    public let bcc: [EmailAddress]
    public let date: Date?
    public let rawDate: String?
    public let messageID: String?
    public let inReplyTo: String?
    public let references: [String]
    public let contentType: ContentType
    public let textBody: String?
    public let htmlBody: String?
    /// Inline parts (e.g., images referenced by `cid:`) keyed by normalized Content-ID (without `< >`).
    public let inlineParts: [String: InlinePart]
    /// Attachments extracted from this message, including nested `message/rfc822` `.eml` attachments.
    public let attachments: [MIMEAttachment]
    public let listUnsubscribe: ListUnsubscribeHeader?
    public let authenticationResults: [AuthenticationResultsHeader]
    public let dkimSignatures: [DKIMSignatureHeader]
    /// Non-fatal limit or format issues encountered when parsing in lenient mode.
    public let warnings: [MIMEParserError]
    /// True if any part or payload was truncated or skipped due to configured `MIMEParserLimits`.
    public let isTruncated: Bool

    public init(
        headers: MIMEHeaders,
        subject: String?,
        from: [EmailAddress],
        sender: EmailAddress?,
        replyTo: [EmailAddress],
        to: [EmailAddress],
        cc: [EmailAddress],
        bcc: [EmailAddress],
        date: Date?,
        rawDate: String?,
        messageID: String?,
        inReplyTo: String?,
        references: [String],
        contentType: ContentType,
        textBody: String?,
        htmlBody: String?,
        inlineParts: [String: InlinePart],
        attachments: [MIMEAttachment],
        listUnsubscribe: ListUnsubscribeHeader?,
        authenticationResults: [AuthenticationResultsHeader],
        dkimSignatures: [DKIMSignatureHeader],
        warnings: [MIMEParserError] = [],
        isTruncated: Bool = false
    ) {
        self.headers = headers
        self.subject = subject
        self.from = from
        self.sender = sender
        self.replyTo = replyTo
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.date = date
        self.rawDate = rawDate
        self.messageID = messageID
        self.inReplyTo = inReplyTo
        self.references = references
        self.contentType = contentType
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.inlineParts = inlineParts
        self.attachments = attachments
        self.listUnsubscribe = listUnsubscribe
        self.authenticationResults = authenticationResults
        self.dkimSignatures = dkimSignatures
        self.warnings = warnings
        self.isTruncated = isTruncated
    }

    /// Looks up an inline part by Content-ID, normalizing optional `<...>` brackets and `cid:` prefix.
    public func inlinePart(forContentID rawCID: String) -> InlinePart? {
        let normalized = Self.normalizeContentID(rawCID)
        if let exact = inlineParts[normalized] {
            return exact
        }
        let lower = normalized.lowercased()
        for (key, part) in inlineParts where key.lowercased() == lower {
            return part
        }
        return nil
    }

    /// Convenience list of recursively parsed embedded `.eml` (`message/rfc822`) messages.
    public var embeddedEmails: [ParsedEmail] {
        attachments.compactMap(\.embeddedEmail)
    }

    /// Normalizes a Content-ID by trimming whitespace, `cid:` scheme prefix (percent-decoding
    /// per RFC 2392 when `cid:` is present), and angle brackets.
    public static func normalizeContentID(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("cid:") {
            let afterScheme = String(s.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            s = afterScheme.removingPercentEncoding ?? afterScheme
        }
        if s.hasPrefix("<") {
            s.removeFirst()
        }
        if s.hasSuffix(">") {
            s.removeLast()
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
