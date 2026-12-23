import Foundation

/// Standard RFC 8621 / IMAP email keywords.
public enum EmailKeyword: Sendable {
    public static let seen = "$seen"
    public static let flagged = "$flagged"
    public static let draft = "$draft"
    public static let answered = "$answered"
    public static let forwarded = "$forwarded"
    public static let phishing = "$phishing"
    public static let junk = "$junk"
    public static let notJunk = "$notjunk"
    public static let mdnSent = "$mdnsent"
}

/// Commonly requested `Email/get` property names, including parsed header properties.
public enum EmailProperty: Sendable {
    public static let id = "id"
    public static let blobId = "blobId"
    public static let threadId = "threadId"
    public static let mailboxIds = "mailboxIds"
    public static let keywords = "keywords"
    public static let size = "size"
    public static let receivedAt = "receivedAt"
    public static let messageId = "messageId"
    public static let inReplyTo = "inReplyTo"
    public static let references = "references"
    public static let sender = "sender"
    public static let from = "from"
    public static let to = "to"
    public static let cc = "cc"
    public static let bcc = "bcc"
    public static let replyTo = "replyTo"
    public static let subject = "subject"
    public static let sentAt = "sentAt"
    public static let hasAttachment = "hasAttachment"
    public static let preview = "preview"
    public static let bodyStructure = "bodyStructure"
    public static let bodyValues = "bodyValues"
    public static let textBody = "textBody"
    public static let htmlBody = "htmlBody"
    public static let attachments = "attachments"
    public static let headers = "headers"

    // Parsed RFC 8621 §4.1.3 header properties
    public static let headerListUnsubscribeAsURLs = "header:List-Unsubscribe:asURLs"
    public static let headerListUnsubscribePost = "header:List-Unsubscribe-Post"
    /// Note: Under RFC 8621 §4.1.3, omitting `:all` returns the *last* (bottom-most) header, which a sender can forge.
    /// Prefer `headerAuthenticationResultsAll` for trust decisions so the top-most MX header (index 0) is inspected.
    public static let headerAuthenticationResults = "header:Authentication-Results"
    public static let headerAuthenticationResultsAll = "header:Authentication-Results:all"
    /// Base64 SVG logo of a sender that passed BIMI, added by the receiving server.
    public static let headerBIMIIndicator = "header:BIMI-Indicator"
    /// Note: Prefer `headerDKIMSignatureAll` so all DKIM signatures (top-most first) are inspected.
    public static let headerDKIMSignature = "header:DKIM-Signature"
    public static let headerDKIMSignatureAll = "header:DKIM-Signature:all"
}

/// RFC 8621 §4.1.3 `EmailHeader`.
public struct EmailHeader: Sendable, Equatable, Codable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// RFC 8621 §4.1.4 `EmailBodyPart`.
public struct EmailBodyPart: Sendable, Equatable, Codable {
    public let partId: String?
    public let blobId: String?
    public let size: Int64?
    public let headers: [EmailHeader]?
    public let name: String?
    public let type: String?
    public let charset: String?
    public let disposition: String?
    public let cid: String?
    public let language: [String]?
    public let location: String?
    public let subParts: [EmailBodyPart]?

    public init(
        partId: String? = nil,
        blobId: String? = nil,
        size: Int64? = nil,
        headers: [EmailHeader]? = nil,
        name: String? = nil,
        type: String? = nil,
        charset: String? = nil,
        disposition: String? = nil,
        cid: String? = nil,
        language: [String]? = nil,
        location: String? = nil,
        subParts: [EmailBodyPart]? = nil
    ) {
        self.partId = partId
        self.blobId = blobId
        self.size = size
        self.headers = headers
        self.name = name
        self.type = type
        self.charset = charset
        self.disposition = disposition
        self.cid = cid
        self.language = language
        self.location = location
        self.subParts = subParts
    }
}

/// RFC 8621 §4.1.4 `EmailBodyValue`.
public struct EmailBodyValue: Sendable, Equatable, Codable {
    public let value: String
    public let isEncodingProblem: Bool
    public let isTruncated: Bool

    public init(value: String, isEncodingProblem: Bool = false, isTruncated: Bool = false) {
        self.value = value
        self.isEncodingProblem = isEncodingProblem
        self.isTruncated = isTruncated
    }

    private enum CodingKeys: String, CodingKey {
        case value, isEncodingProblem, isTruncated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.value = try container.decode(String.self, forKey: .value)
        self.isEncodingProblem = try container.decodeIfPresent(Bool.self, forKey: .isEncodingProblem) ?? false
        self.isTruncated = try container.decodeIfPresent(Bool.self, forKey: .isTruncated) ?? false
    }
}

/// RFC 8621 §4.1 `Email` object, including first-class support for parsed security/unsubscribe headers.
public struct Email: Sendable, Equatable, Identifiable {
    public let id: String
    public let blobId: String?
    public let threadId: String?
    public let mailboxIds: [String: Bool]?
    public let keywords: [String: Bool]?
    public let size: Int64?
    public let receivedAt: Date?
    public let messageId: [String]?
    public let inReplyTo: [String]?
    public let references: [String]?
    public let sender: [EmailAddress]?
    public let from: [EmailAddress]?
    public let to: [EmailAddress]?
    public let cc: [EmailAddress]?
    public let bcc: [EmailAddress]?
    public let replyTo: [EmailAddress]?
    public let subject: String?
    public let sentAt: Date?
    public let hasAttachment: Bool?
    public let preview: String?
    public let bodyStructure: EmailBodyPart?
    public let bodyValues: [String: EmailBodyValue]?
    public let textBody: [EmailBodyPart]?
    public let htmlBody: [EmailBodyPart]?
    public let attachments: [EmailBodyPart]?
    public let headers: [EmailHeader]?

    /// Decoded from `header:List-Unsubscribe:asURLs`.
    public let listUnsubscribeURLs: [String]?
    /// Decoded from `header:List-Unsubscribe-Post`.
    public let listUnsubscribePost: String?
    /// Decoded from `header:Authentication-Results` (first value if array).
    public let authenticationResults: String?
    /// Decoded from `header:Authentication-Results:all` (or single value wrapped).
    public let authenticationResultsAll: [String]?
    /// Decoded from `header:DKIM-Signature` (first value if array).
    public let dkimSignature: String?
    /// Decoded from `header:DKIM-Signature:all` (or single value wrapped).
    public let dkimSignatures: [String]?
    /// Any additional dynamic `header:*` properties requested via `Email/get`.
    public let extraHeaders: [String: JSONValue]

    public init(
        id: String,
        blobId: String? = nil,
        threadId: String? = nil,
        mailboxIds: [String: Bool]? = nil,
        keywords: [String: Bool]? = nil,
        size: Int64? = nil,
        receivedAt: Date? = nil,
        messageId: [String]? = nil,
        inReplyTo: [String]? = nil,
        references: [String]? = nil,
        sender: [EmailAddress]? = nil,
        from: [EmailAddress]? = nil,
        to: [EmailAddress]? = nil,
        cc: [EmailAddress]? = nil,
        bcc: [EmailAddress]? = nil,
        replyTo: [EmailAddress]? = nil,
        subject: String? = nil,
        sentAt: Date? = nil,
        hasAttachment: Bool? = nil,
        preview: String? = nil,
        bodyStructure: EmailBodyPart? = nil,
        bodyValues: [String: EmailBodyValue]? = nil,
        textBody: [EmailBodyPart]? = nil,
        htmlBody: [EmailBodyPart]? = nil,
        attachments: [EmailBodyPart]? = nil,
        headers: [EmailHeader]? = nil,
        listUnsubscribeURLs: [String]? = nil,
        listUnsubscribePost: String? = nil,
        authenticationResults: String? = nil,
        authenticationResultsAll: [String]? = nil,
        dkimSignature: String? = nil,
        dkimSignatures: [String]? = nil,
        extraHeaders: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.blobId = blobId
        self.threadId = threadId
        self.mailboxIds = mailboxIds
        self.keywords = keywords
        self.size = size
        self.receivedAt = receivedAt
        self.messageId = messageId
        self.inReplyTo = inReplyTo
        self.references = references
        self.sender = sender
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.subject = subject
        self.sentAt = sentAt
        self.hasAttachment = hasAttachment
        self.preview = preview
        self.bodyStructure = bodyStructure
        self.bodyValues = bodyValues
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.attachments = attachments
        self.headers = headers
        self.listUnsubscribeURLs = listUnsubscribeURLs
        self.listUnsubscribePost = listUnsubscribePost
        self.authenticationResults = authenticationResults
        self.authenticationResultsAll = authenticationResultsAll
        self.dkimSignature = dkimSignature
        self.dkimSignatures = dkimSignatures
        self.extraHeaders = extraHeaders
    }

    public var isSeen: Bool { keywords?[EmailKeyword.seen] == true }
    public var isFlagged: Bool { keywords?[EmailKeyword.flagged] == true }
    public var isDraft: Bool { keywords?[EmailKeyword.draft] == true }
}

extension Email: Codable {
    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private enum CodingKeys: String, CodingKey {
        case id, blobId, threadId, mailboxIds, keywords, size, receivedAt
        case messageId, inReplyTo, references, sender, from, to, cc, bcc, replyTo
        case subject, sentAt, hasAttachment, preview
        case bodyStructure, bodyValues, textBody, htmlBody, attachments, headers
        case listUnsubscribeURLs = "header:List-Unsubscribe:asURLs"
        case listUnsubscribePost = "header:List-Unsubscribe-Post"
        case authenticationResults = "header:Authentication-Results"
        case authenticationResultsAll = "header:Authentication-Results:all"
        case dkimSignature = "header:DKIM-Signature"
        case dkimSignatures = "header:DKIM-Signature:all"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Email/parse responses may omit `id`; default to empty string in that case.
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.blobId = try container.decodeIfPresent(String.self, forKey: .blobId)
        self.threadId = try container.decodeIfPresent(String.self, forKey: .threadId)
        self.mailboxIds = try container.decodeIfPresent([String: Bool].self, forKey: .mailboxIds)
        self.keywords = try container.decodeIfPresent([String: Bool].self, forKey: .keywords)
        self.size = try container.decodeIfPresent(Int64.self, forKey: .size)
        self.receivedAt = try container.decodeIfPresent(Date.self, forKey: .receivedAt)
        self.messageId = try container.decodeIfPresent([String].self, forKey: .messageId)
        self.inReplyTo = try container.decodeIfPresent([String].self, forKey: .inReplyTo)
        self.references = try container.decodeIfPresent([String].self, forKey: .references)
        self.sender = try container.decodeIfPresent([EmailAddress].self, forKey: .sender)
        self.from = try container.decodeIfPresent([EmailAddress].self, forKey: .from)
        self.to = try container.decodeIfPresent([EmailAddress].self, forKey: .to)
        self.cc = try container.decodeIfPresent([EmailAddress].self, forKey: .cc)
        self.bcc = try container.decodeIfPresent([EmailAddress].self, forKey: .bcc)
        self.replyTo = try container.decodeIfPresent([EmailAddress].self, forKey: .replyTo)
        self.subject = try container.decodeIfPresent(String.self, forKey: .subject)
        self.sentAt = try container.decodeIfPresent(Date.self, forKey: .sentAt)
        self.hasAttachment = try container.decodeIfPresent(Bool.self, forKey: .hasAttachment)
        self.preview = try container.decodeIfPresent(String.self, forKey: .preview)
        self.bodyStructure = try container.decodeIfPresent(EmailBodyPart.self, forKey: .bodyStructure)
        self.bodyValues = try container.decodeIfPresent([String: EmailBodyValue].self, forKey: .bodyValues)
        self.textBody = try container.decodeIfPresent([EmailBodyPart].self, forKey: .textBody)
        self.htmlBody = try container.decodeIfPresent([EmailBodyPart].self, forKey: .htmlBody)
        self.attachments = try container.decodeIfPresent([EmailBodyPart].self, forKey: .attachments)
        self.headers = try container.decodeIfPresent([EmailHeader].self, forKey: .headers)

        self.listUnsubscribeURLs = try container.decodeIfPresent([String].self, forKey: .listUnsubscribeURLs)
        self.listUnsubscribePost = try container.decodeIfPresent(String.self, forKey: .listUnsubscribePost)

        // Authentication-Results: ALWAYS prefer :all (first/top-most MX header) over single form (last/sender-forged)
        let arrayAuthRes = (try? container.decodeIfPresent([String].self, forKey: .authenticationResultsAll))
            ?? (try? container.decodeIfPresent([String].self, forKey: .authenticationResults))
        let singleAuthRes = try? container.decodeIfPresent(String.self, forKey: .authenticationResults)
        self.authenticationResults = arrayAuthRes?.first ?? singleAuthRes
        self.authenticationResultsAll = arrayAuthRes ?? singleAuthRes.map { [$0] }

        // DKIM-Signature: ALWAYS prefer :all (top-most first) over single form
        let arrayDKIM = (try? container.decodeIfPresent([String].self, forKey: .dkimSignatures))
            ?? (try? container.decodeIfPresent([String].self, forKey: .dkimSignature))
        let singleDKIM = try? container.decodeIfPresent(String.self, forKey: .dkimSignature)
        self.dkimSignature = arrayDKIM?.first ?? singleDKIM
        self.dkimSignatures = arrayDKIM ?? singleDKIM.map { [$0] }

        // Capture any additional header:* properties
        let knownHeaderKeys: Set<String> = [
            EmailProperty.headerListUnsubscribeAsURLs,
            EmailProperty.headerListUnsubscribePost,
            EmailProperty.headerAuthenticationResults,
            EmailProperty.headerAuthenticationResultsAll,
            EmailProperty.headerDKIMSignature,
            EmailProperty.headerDKIMSignatureAll,
        ]
        var extras: [String: JSONValue] = [:]
        if let dynamic = try? decoder.container(keyedBy: DynamicKey.self) {
            for key in dynamic.allKeys where key.stringValue.hasPrefix("header:") && !knownHeaderKeys.contains(key.stringValue) {
                if let val = try? dynamic.decode(JSONValue.self, forKey: key) {
                    extras[key.stringValue] = val
                }
            }
        }
        self.extraHeaders = extras
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(blobId, forKey: .blobId)
        try container.encodeIfPresent(threadId, forKey: .threadId)
        try container.encodeIfPresent(mailboxIds, forKey: .mailboxIds)
        try container.encodeIfPresent(keywords, forKey: .keywords)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(receivedAt, forKey: .receivedAt)
        try container.encodeIfPresent(messageId, forKey: .messageId)
        try container.encodeIfPresent(inReplyTo, forKey: .inReplyTo)
        try container.encodeIfPresent(references, forKey: .references)
        try container.encodeIfPresent(sender, forKey: .sender)
        try container.encodeIfPresent(from, forKey: .from)
        try container.encodeIfPresent(to, forKey: .to)
        try container.encodeIfPresent(cc, forKey: .cc)
        try container.encodeIfPresent(bcc, forKey: .bcc)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        try container.encodeIfPresent(subject, forKey: .subject)
        try container.encodeIfPresent(sentAt, forKey: .sentAt)
        try container.encodeIfPresent(hasAttachment, forKey: .hasAttachment)
        try container.encodeIfPresent(preview, forKey: .preview)
        try container.encodeIfPresent(bodyStructure, forKey: .bodyStructure)
        try container.encodeIfPresent(bodyValues, forKey: .bodyValues)
        try container.encodeIfPresent(textBody, forKey: .textBody)
        try container.encodeIfPresent(htmlBody, forKey: .htmlBody)
        try container.encodeIfPresent(attachments, forKey: .attachments)
        try container.encodeIfPresent(headers, forKey: .headers)
        try container.encodeIfPresent(listUnsubscribeURLs, forKey: .listUnsubscribeURLs)
        try container.encodeIfPresent(listUnsubscribePost, forKey: .listUnsubscribePost)
        try container.encodeIfPresent(authenticationResults, forKey: .authenticationResults)
        try container.encodeIfPresent(authenticationResultsAll, forKey: .authenticationResultsAll)
        try container.encodeIfPresent(dkimSignature, forKey: .dkimSignature)
        try container.encodeIfPresent(dkimSignatures, forKey: .dkimSignatures)
        if !extraHeaders.isEmpty {
            var dynamic = encoder.container(keyedBy: DynamicKey.self)
            for (k, v) in extraHeaders {
                if let key = DynamicKey(stringValue: k) {
                    try dynamic.encode(v, forKey: key)
                }
            }
        }
    }
}

/// Payload for creating an Email draft/message via `Email/set`.
public struct EmailCreate: Sendable, Equatable, Codable {
    public let mailboxIds: [String: Bool]
    public let keywords: [String: Bool]?
    public let receivedAt: Date?
    public let from: [EmailAddress]?
    public let sender: [EmailAddress]?
    public let to: [EmailAddress]?
    public let cc: [EmailAddress]?
    public let bcc: [EmailAddress]?
    public let replyTo: [EmailAddress]?
    public let subject: String?
    public let sentAt: Date?
    public let inReplyTo: [String]?
    public let references: [String]?
    public let bodyStructure: EmailBodyPart?
    public let bodyValues: [String: EmailBodyValue]?
    public let textBody: [EmailBodyPart]?
    public let htmlBody: [EmailBodyPart]?
    public let attachments: [EmailBodyPart]?
    public let headers: [EmailHeader]?

    public init(
        mailboxIds: [String: Bool],
        keywords: [String: Bool]? = nil,
        receivedAt: Date? = nil,
        from: [EmailAddress]? = nil,
        sender: [EmailAddress]? = nil,
        to: [EmailAddress]? = nil,
        cc: [EmailAddress]? = nil,
        bcc: [EmailAddress]? = nil,
        replyTo: [EmailAddress]? = nil,
        subject: String? = nil,
        sentAt: Date? = nil,
        inReplyTo: [String]? = nil,
        references: [String]? = nil,
        bodyStructure: EmailBodyPart? = nil,
        bodyValues: [String: EmailBodyValue]? = nil,
        textBody: [EmailBodyPart]? = nil,
        htmlBody: [EmailBodyPart]? = nil,
        attachments: [EmailBodyPart]? = nil,
        headers: [EmailHeader]? = nil
    ) {
        self.mailboxIds = mailboxIds
        self.keywords = keywords
        self.receivedAt = receivedAt
        self.from = from
        self.sender = sender
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.subject = subject
        self.sentAt = sentAt
        self.inReplyTo = inReplyTo
        self.references = references
        self.bodyStructure = bodyStructure
        self.bodyValues = bodyValues
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.attachments = attachments
        self.headers = headers
    }

    enum CodingKeys: String, CodingKey {
        case mailboxIds, keywords, receivedAt, from, sender, to, cc, bcc, replyTo
        case subject, sentAt, inReplyTo, references, bodyStructure, bodyValues
        case textBody, htmlBody, attachments, headers
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.mailboxIds = try container.decode([String: Bool].self, forKey: .mailboxIds)
        self.keywords = try container.decodeIfPresent([String: Bool].self, forKey: .keywords)
        self.receivedAt = try container.decodeIfPresent(Date.self, forKey: .receivedAt)
        self.from = try container.decodeIfPresent([EmailAddress].self, forKey: .from)
        self.sender = try container.decodeIfPresent([EmailAddress].self, forKey: .sender)
        self.to = try container.decodeIfPresent([EmailAddress].self, forKey: .to)
        self.cc = try container.decodeIfPresent([EmailAddress].self, forKey: .cc)
        self.bcc = try container.decodeIfPresent([EmailAddress].self, forKey: .bcc)
        self.replyTo = try container.decodeIfPresent([EmailAddress].self, forKey: .replyTo)
        self.subject = try container.decodeIfPresent(String.self, forKey: .subject)
        if let sentAtString = try? container.decodeIfPresent(String.self, forKey: .sentAt) {
            self.sentAt = JMAPCoding.parseRFC3339Date(sentAtString)
        } else {
            self.sentAt = try container.decodeIfPresent(Date.self, forKey: .sentAt)
        }
        self.inReplyTo = try container.decodeIfPresent([String].self, forKey: .inReplyTo)
        self.references = try container.decodeIfPresent([String].self, forKey: .references)
        self.bodyStructure = try container.decodeIfPresent(EmailBodyPart.self, forKey: .bodyStructure)
        self.bodyValues = try container.decodeIfPresent([String: EmailBodyValue].self, forKey: .bodyValues)
        self.textBody = try container.decodeIfPresent([EmailBodyPart].self, forKey: .textBody)
        self.htmlBody = try container.decodeIfPresent([EmailBodyPart].self, forKey: .htmlBody)
        self.attachments = try container.decodeIfPresent([EmailBodyPart].self, forKey: .attachments)
        self.headers = try container.decodeIfPresent([EmailHeader].self, forKey: .headers)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mailboxIds, forKey: .mailboxIds)
        try container.encodeIfPresent(keywords, forKey: .keywords)
        try container.encodeIfPresent(receivedAt, forKey: .receivedAt)
        try container.encodeIfPresent(from, forKey: .from)
        try container.encodeIfPresent(sender, forKey: .sender)
        try container.encodeIfPresent(to, forKey: .to)
        try container.encodeIfPresent(cc, forKey: .cc)
        try container.encodeIfPresent(bcc, forKey: .bcc)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        try container.encodeIfPresent(subject, forKey: .subject)
        if let sentAt {
            try container.encode(JMAPCoding.formatLocalDate(sentAt), forKey: .sentAt)
        }
        try container.encodeIfPresent(inReplyTo, forKey: .inReplyTo)
        try container.encodeIfPresent(references, forKey: .references)
        try container.encodeIfPresent(bodyStructure, forKey: .bodyStructure)
        try container.encodeIfPresent(bodyValues, forKey: .bodyValues)
        try container.encodeIfPresent(textBody, forKey: .textBody)
        try container.encodeIfPresent(htmlBody, forKey: .htmlBody)
        try container.encodeIfPresent(attachments, forKey: .attachments)
        try container.encodeIfPresent(headers, forKey: .headers)
    }
}

/// RFC 8621 §4.4.1 `Email/query` FilterCondition.
public struct EmailFilterCondition: Sendable, Equatable, Codable {
    public let inMailbox: String?
    public let inMailboxOtherThan: [String]?
    public let before: Date?
    public let after: Date?
    public let minSize: Int64?
    public let maxSize: Int64?
    public let allInThreadHaveKeyword: String?
    public let someInThreadHaveKeyword: String?
    public let noneInThreadHaveKeyword: String?
    public let hasKeyword: String?
    public let notKeyword: String?
    public let hasAttachment: Bool?
    public let text: String?
    public let from: String?
    public let to: String?
    public let cc: String?
    public let bcc: String?
    public let subject: String?
    public let body: String?
    public let header: [String]?

    public init(
        inMailbox: String? = nil,
        inMailboxOtherThan: [String]? = nil,
        before: Date? = nil,
        after: Date? = nil,
        minSize: Int64? = nil,
        maxSize: Int64? = nil,
        allInThreadHaveKeyword: String? = nil,
        someInThreadHaveKeyword: String? = nil,
        noneInThreadHaveKeyword: String? = nil,
        hasKeyword: String? = nil,
        notKeyword: String? = nil,
        hasAttachment: Bool? = nil,
        text: String? = nil,
        from: String? = nil,
        to: String? = nil,
        cc: String? = nil,
        bcc: String? = nil,
        subject: String? = nil,
        body: String? = nil,
        header: [String]? = nil
    ) {
        self.inMailbox = inMailbox
        self.inMailboxOtherThan = inMailboxOtherThan
        self.before = before
        self.after = after
        self.minSize = minSize
        self.maxSize = maxSize
        self.allInThreadHaveKeyword = allInThreadHaveKeyword
        self.someInThreadHaveKeyword = someInThreadHaveKeyword
        self.noneInThreadHaveKeyword = noneInThreadHaveKeyword
        self.hasKeyword = hasKeyword
        self.notKeyword = notKeyword
        self.hasAttachment = hasAttachment
        self.text = text
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.header = header
    }
}

public typealias EmailFilter = JMAPFilter<EmailFilterCondition>

public struct EmailQueryRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let filter: EmailFilter?
    public let sort: [Comparator]?
    public let position: Int?
    public let anchor: String?
    public let anchorOffset: Int?
    public let limit: Int?
    public let calculateTotal: Bool?
    public let collapseThreads: Bool?

    public init(
        accountId: String,
        filter: EmailFilter? = nil,
        sort: [Comparator]? = nil,
        position: Int? = nil,
        anchor: String? = nil,
        anchorOffset: Int? = nil,
        limit: Int? = nil,
        calculateTotal: Bool? = nil,
        collapseThreads: Bool? = nil
    ) {
        self.accountId = accountId
        self.filter = filter
        self.sort = sort
        self.position = position
        self.anchor = anchor
        self.anchorOffset = anchorOffset
        self.limit = limit
        self.calculateTotal = calculateTotal
        self.collapseThreads = collapseThreads
    }
}

public struct EmailQueryChangesRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let filter: EmailFilter?
    public let sort: [Comparator]?
    public let sinceQueryState: String
    public let maxChanges: Int?
    public let upToId: String?
    public let calculateTotal: Bool?
    public let collapseThreads: Bool?

    public init(
        accountId: String,
        filter: EmailFilter? = nil,
        sort: [Comparator]? = nil,
        sinceQueryState: String,
        maxChanges: Int? = nil,
        upToId: String? = nil,
        calculateTotal: Bool? = nil,
        collapseThreads: Bool? = nil
    ) {
        self.accountId = accountId
        self.filter = filter
        self.sort = sort
        self.sinceQueryState = sinceQueryState
        self.maxChanges = maxChanges
        self.upToId = upToId
        self.calculateTotal = calculateTotal
        self.collapseThreads = collapseThreads
    }
}

public struct EmailParseRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let blobIds: [String]
    public let properties: [String]?
    public let bodyProperties: [String]?
    public let fetchTextBodyValues: Bool?
    public let fetchHTMLBodyValues: Bool?
    public let fetchAllBodyValues: Bool?
    public let maxBodyValueBytes: Int?

    public init(
        accountId: String,
        blobIds: [String],
        properties: [String]? = nil,
        bodyProperties: [String]? = nil,
        fetchTextBodyValues: Bool? = nil,
        fetchHTMLBodyValues: Bool? = nil,
        fetchAllBodyValues: Bool? = nil,
        maxBodyValueBytes: Int? = nil
    ) {
        self.accountId = accountId
        self.blobIds = blobIds
        self.properties = properties
        self.bodyProperties = bodyProperties
        self.fetchTextBodyValues = fetchTextBodyValues
        self.fetchHTMLBodyValues = fetchHTMLBodyValues
        self.fetchAllBodyValues = fetchAllBodyValues
        self.maxBodyValueBytes = maxBodyValueBytes
    }
}

public struct EmailParseResponse: Sendable, Equatable, Codable {
    public let accountId: String
    public let parsed: [String: Email]?
    public let notParsable: [String]?
    public let notFound: [String]?

    public init(
        accountId: String,
        parsed: [String: Email]? = nil,
        notParsable: [String]? = nil,
        notFound: [String]? = nil
    ) {
        self.accountId = accountId
        self.parsed = parsed
        self.notParsable = notParsable
        self.notFound = notFound
    }
}

/// Typed `PatchObject` helpers for `Email/set` updates using RFC 6901 JSON Pointer patch paths.
public extension PatchObject {
    /// Sets or removes a keyword via `"keywords/<escapedKeyword>"` (`true` to set, `null` to unset).
    mutating func setKeyword(_ keyword: String, present: Bool) {
        let path = JSONPointer.patchPath("keywords", keyword)
        patches[path] = present ? .bool(true) : .null
    }

    /// Adds or removes a mailbox membership via `"mailboxIds/<escapedMailboxId>"` (`true` to add, `null` to remove).
    mutating func setMailbox(_ mailboxId: String, included: Bool) {
        let path = JSONPointer.patchPath("mailboxIds", mailboxId)
        patches[path] = included ? .bool(true) : .null
    }

    /// Replaces the entire `mailboxIds` dictionary on the Email.
    mutating func replaceMailboxes(_ mailboxIds: [String]) {
        var map: [String: JSONValue] = [:]
        for id in mailboxIds {
            map[id] = .bool(true)
        }
        patches["mailboxIds"] = .object(map)
    }

    static func emailSeen(_ seen: Bool) -> PatchObject {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.seen, present: seen)
        return patch
    }

    static func emailFlagged(_ flagged: Bool) -> PatchObject {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.flagged, present: flagged)
        return patch
    }

    static func moveEmail(from sourceMailboxId: String, to destinationMailboxId: String) -> PatchObject {
        var patch = PatchObject()
        patch.setMailbox(sourceMailboxId, included: false)
        patch.setMailbox(destinationMailboxId, included: true)
        return patch
    }
}

// MARK: - JMAPClient Email Methods

public extension JMAPClient {
    func queryEmails(
        accountId: String? = nil,
        filter: EmailFilter? = nil,
        sort: [Comparator]? = nil,
        position: Int? = nil,
        anchor: String? = nil,
        anchorOffset: Int? = nil,
        limit: Int? = nil,
        calculateTotal: Bool? = nil,
        collapseThreads: Bool? = nil
    ) async throws -> QueryResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = EmailQueryRequest(
            accountId: resolved,
            filter: filter,
            sort: sort,
            position: position,
            anchor: anchor,
            anchorOffset: anchorOffset,
            limit: limit,
            calculateTotal: calculateTotal,
            collapseThreads: collapseThreads
        )
        return try await executeSingle(
            method: "Email/query",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func queryEmailChanges(
        accountId: String? = nil,
        filter: EmailFilter? = nil,
        sort: [Comparator]? = nil,
        sinceQueryState: String,
        maxChanges: Int? = nil,
        upToId: String? = nil,
        calculateTotal: Bool? = nil,
        collapseThreads: Bool? = nil
    ) async throws -> QueryChangesResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = EmailQueryChangesRequest(
            accountId: resolved,
            filter: filter,
            sort: sort,
            sinceQueryState: sinceQueryState,
            maxChanges: maxChanges,
            upToId: upToId,
            calculateTotal: calculateTotal,
            collapseThreads: collapseThreads
        )
        return try await executeSingle(
            method: "Email/queryChanges",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func getEmails(
        accountId: String? = nil,
        ids: [String],
        properties: [String]? = nil,
        bodyProperties: [String]? = nil,
        fetchTextBodyValues: Bool? = nil,
        fetchHTMLBodyValues: Bool? = nil,
        fetchAllBodyValues: Bool? = nil,
        maxBodyValueBytes: Int? = nil
    ) async throws -> GetResponse<Email> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        var extra: [String: JSONValue] = [:]
        if let bodyProperties {
            extra["bodyProperties"] = .array(bodyProperties.map { .string($0) })
        }
        if let fetchTextBodyValues {
            extra["fetchTextBodyValues"] = .bool(fetchTextBodyValues)
        }
        if let fetchHTMLBodyValues {
            extra["fetchHTMLBodyValues"] = .bool(fetchHTMLBodyValues)
        }
        if let fetchAllBodyValues {
            extra["fetchAllBodyValues"] = .bool(fetchAllBodyValues)
        }
        if let maxBodyValueBytes {
            extra["maxBodyValueBytes"] = .int(Int64(maxBodyValueBytes))
        }
        return try await executeChunkedGet(
            method: "Email/get",
            accountId: resolved,
            ids: ids,
            properties: properties,
            extraArguments: extra,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func getEmailChanges(
        accountId: String? = nil,
        sinceState: String,
        maxChanges: Int? = nil
    ) async throws -> ChangesResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = ChangesRequest(accountId: resolved, sinceState: sinceState, maxChanges: maxChanges)
        return try await executeSingle(
            method: "Email/changes",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func setEmails(
        accountId: String? = nil,
        ifInState: String? = nil,
        create: [String: EmailCreate]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil
    ) async throws -> SetResponse<Email> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = SetRequest(
            accountId: resolved,
            ifInState: ifInState,
            create: create,
            update: update,
            destroy: destroy
        )
        return try await executeSingle(
            method: "Email/set",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func parseEmails(
        accountId: String? = nil,
        blobIds: [String],
        properties: [String]? = nil,
        bodyProperties: [String]? = nil,
        fetchTextBodyValues: Bool? = nil,
        fetchHTMLBodyValues: Bool? = nil,
        fetchAllBodyValues: Bool? = nil,
        maxBodyValueBytes: Int? = nil
    ) async throws -> EmailParseResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = EmailParseRequest(
            accountId: resolved,
            blobIds: blobIds,
            properties: properties,
            bodyProperties: bodyProperties,
            fetchTextBodyValues: fetchTextBodyValues,
            fetchHTMLBodyValues: fetchHTMLBodyValues,
            fetchAllBodyValues: fetchAllBodyValues,
            maxBodyValueBytes: maxBodyValueBytes
        )
        return try await executeSingle(
            method: "Email/parse",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }
}
