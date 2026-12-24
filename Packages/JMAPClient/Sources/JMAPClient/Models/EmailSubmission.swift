import Foundation

/// RFC 8621 §7 `EmailSubmission` undo status (forward-compatible with unknown server values).
public enum UndoStatus: Sendable, Hashable {
    case pending
    case final
    case canceled
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "pending": self = .pending
        case "final": self = .final
        case "canceled": self = .canceled
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .pending: return "pending"
        case .final: return "final"
        case .canceled: return "canceled"
        case .unknown(let value): return value
        }
    }
}

extension UndoStatus: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// RFC 8621 §7 SMTP delivery state (forward-compatible with unknown server values).
public enum DeliveryState: Sendable, Hashable {
    case queued
    case yes
    case no
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "queued": self = .queued
        case "yes": self = .yes
        case "no": self = .no
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .queued: return "queued"
        case .yes: return "yes"
        case .no: return "no"
        case .unknown(let value): return value
        }
    }
}

extension DeliveryState: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// RFC 8621 §7 MDN display state (forward-compatible with unknown server values).
public enum DisplayedState: Sendable, Hashable {
    case yes
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "yes": self = .yes
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .yes: return "yes"
        case .unknown(let value): return value
        }
    }
}

extension DisplayedState: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// RFC 8621 §7 `DeliveryStatus` object.
public struct DeliveryStatus: Sendable, Equatable, Codable {
    public let smtpReply: String
    public let delivered: DeliveryState
    public let displayed: DisplayedState

    public init(smtpReply: String, delivered: DeliveryState, displayed: DisplayedState) {
        self.smtpReply = smtpReply
        self.delivered = delivered
        self.displayed = displayed
    }
}

/// RFC 8621 §7 `Address` object for SMTP envelope (`mailFrom` / `rcptTo`) with optional ESMTP parameters (`HOLDFOR`, `HOLDUNTIL`, etc.).
public struct EnvelopeAddress: Sendable, Equatable {
    public let email: String
    public let parameters: [String: String?]?

    public init(email: String, parameters: [String: String?]? = nil) {
        self.email = MailAddress.ascii(email)
        self.parameters = parameters
    }

    /// Creates a `mailFrom` address with RFC 4865 `HOLDFOR` (delay in seconds, e.g. undo-send hold).
    public static func mailFrom(_ email: String, holdForSeconds: Int) -> EnvelopeAddress {
        EnvelopeAddress(
            email: email,
            parameters: ["HOLDFOR": String(max(0, holdForSeconds))]
        )
    }

    /// Creates a `mailFrom` address with RFC 4865 `HOLDUNTIL` (scheduled send UTC timestamp in RFC 3339 format).
    public static func mailFrom(_ email: String, holdUntil date: Date) -> EnvelopeAddress {
        EnvelopeAddress(
            email: email,
            parameters: ["HOLDUNTIL": JMAPCoding.formatUTCDate(date)]
        )
    }

    /// Creates a `rcptTo` address.
    public static func rcptTo(_ email: String, parameters: [String: String?]? = nil) -> EnvelopeAddress {
        EnvelopeAddress(email: email, parameters: parameters)
    }
}

extension EnvelopeAddress: Codable {
    private enum CodingKeys: String, CodingKey {
        case email, parameters
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.email = try container.decode(String.self, forKey: .email)
        if container.contains(.parameters) {
            if (try? container.decodeNil(forKey: .parameters)) == true {
                self.parameters = nil
            } else {
                self.parameters = try container.decode([String: String?].self, forKey: .parameters)
            }
        } else {
            self.parameters = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(email, forKey: .email)
        if let parameters {
            try container.encode(parameters, forKey: .parameters)
        } else {
            try container.encodeNil(forKey: .parameters)
        }
    }
}

/// RFC 8621 §7 `Envelope` object containing BOTH `mailFrom` and `rcptTo`.
/// Per RFC 8621 §7, when an explicit `envelope` is provided (e.g., for `FUTURERELEASE` `HOLDFOR`/`HOLDUNTIL`),
/// `rcptTo` MUST be non-empty.
public struct Envelope: Sendable, Equatable, Codable {
    public let mailFrom: EnvelopeAddress
    public let rcptTo: [EnvelopeAddress]

    public init(mailFrom: EnvelopeAddress, rcptTo: [EnvelopeAddress]) {
        self.mailFrom = mailFrom
        self.rcptTo = rcptTo
    }

    /// Validated initializer throwing `JMAPError.invalidRequest` if `rcptTo` is empty or `mailFrom.email` is blank.
    public static func validated(mailFrom: EnvelopeAddress, rcptTo: [EnvelopeAddress]) throws -> Envelope {
        guard !rcptTo.isEmpty else {
            throw JMAPError.invalidRequest("EmailSubmission Envelope requires at least one rcptTo address")
        }
        return Envelope(mailFrom: mailFrom, rcptTo: rcptTo)
    }

    /// Convenience factory for delayed send (`HOLDFOR` seconds) with explicit `mailFrom` and `rcptTo`.
    public static func holdFor(
        seconds: Int,
        mailFrom: String,
        rcptTo recipients: [String]
    ) throws -> Envelope {
        try validated(
            mailFrom: .mailFrom(mailFrom, holdForSeconds: seconds),
            rcptTo: recipients.map { .rcptTo($0) }
        )
    }

    /// Convenience factory for scheduled send (`HOLDUNTIL` UTC timestamp) with explicit `mailFrom` and `rcptTo`.
    public static func holdUntil(
        date: Date,
        mailFrom: String,
        rcptTo recipients: [String]
    ) throws -> Envelope {
        try validated(
            mailFrom: .mailFrom(mailFrom, holdUntil: date),
            rcptTo: recipients.map { .rcptTo($0) }
        )
    }
}

/// RFC 8621 §7 `EmailSubmission` object.
public struct EmailSubmission: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let identityId: String?
    public let emailId: String?
    public let threadId: String?
    public let envelope: Envelope?
    public let sendAt: Date?
    public let undoStatus: UndoStatus?
    public let deliveryStatus: [String: DeliveryStatus]?
    public let dsnBlobIds: [String]?
    public let mdnBlobIds: [String]?

    public init(
        id: String,
        identityId: String? = nil,
        emailId: String? = nil,
        threadId: String? = nil,
        envelope: Envelope? = nil,
        sendAt: Date? = nil,
        undoStatus: UndoStatus? = nil,
        deliveryStatus: [String: DeliveryStatus]? = nil,
        dsnBlobIds: [String]? = nil,
        mdnBlobIds: [String]? = nil
    ) {
        self.id = id
        self.identityId = identityId
        self.emailId = emailId
        self.threadId = threadId
        self.envelope = envelope
        self.sendAt = sendAt
        self.undoStatus = undoStatus
        self.deliveryStatus = deliveryStatus
        self.dsnBlobIds = dsnBlobIds
        self.mdnBlobIds = mdnBlobIds
    }
}

/// Payload for creating an `EmailSubmission` in `EmailSubmission/set`.
public struct EmailSubmissionCreate: Sendable, Equatable, Codable {
    public let identityId: String
    public let emailId: String
    public let envelope: Envelope?

    public init(identityId: String, emailId: String, envelope: Envelope? = nil) {
        self.identityId = identityId
        self.emailId = emailId
        self.envelope = envelope
    }
}

/// RFC 8621 §7.4 `EmailSubmission/query` filter condition.
public struct EmailSubmissionFilterCondition: Sendable, Equatable, Codable {
    public let identityIds: [String]?
    public let emailIds: [String]?
    public let threadIds: [String]?
    public let undoStatus: UndoStatus?
    public let before: Date?
    public let after: Date?

    public init(
        identityIds: [String]? = nil,
        emailIds: [String]? = nil,
        threadIds: [String]? = nil,
        undoStatus: UndoStatus? = nil,
        before: Date? = nil,
        after: Date? = nil
    ) {
        self.identityIds = identityIds
        self.emailIds = emailIds
        self.threadIds = threadIds
        self.undoStatus = undoStatus
        self.before = before
        self.after = after
    }
}

public typealias EmailSubmissionFilter = JMAPFilter<EmailSubmissionFilterCondition>

public struct EmailSubmissionQueryRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let filter: EmailSubmissionFilter?
    public let sort: [Comparator]?
    public let position: Int?
    public let anchor: String?
    public let anchorOffset: Int?
    public let limit: Int?
    public let calculateTotal: Bool?

    public init(
        accountId: String,
        filter: EmailSubmissionFilter? = nil,
        sort: [Comparator]? = nil,
        position: Int? = nil,
        anchor: String? = nil,
        anchorOffset: Int? = nil,
        limit: Int? = nil,
        calculateTotal: Bool? = nil
    ) {
        self.accountId = accountId
        self.filter = filter
        self.sort = sort
        self.position = position
        self.anchor = anchor
        self.anchorOffset = anchorOffset
        self.limit = limit
        self.calculateTotal = calculateTotal
    }
}

public struct EmailSubmissionSetRequest: Sendable, Encodable {
    public let accountId: String
    public let ifInState: String?
    public let create: [String: EmailSubmissionCreate]?
    public let update: [String: PatchObject]?
    public let destroy: [String]?
    public let onSuccessUpdateEmail: [String: PatchObject]?
    public let onSuccessDestroyEmail: [String]?

    public init(
        accountId: String,
        ifInState: String? = nil,
        create: [String: EmailSubmissionCreate]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil,
        onSuccessUpdateEmail: [String: PatchObject]? = nil,
        onSuccessDestroyEmail: [String]? = nil
    ) {
        self.accountId = accountId
        self.ifInState = ifInState
        self.create = create
        self.update = update
        self.destroy = destroy
        self.onSuccessUpdateEmail = onSuccessUpdateEmail
        self.onSuccessDestroyEmail = onSuccessDestroyEmail
    }
}

/// Typed `PatchObject` helper for canceling a pending `EmailSubmission`.
public extension PatchObject {
    static func cancelEmailSubmission() -> PatchObject {
        PatchObject(["undoStatus": .string(UndoStatus.canceled.rawValue)])
    }
}

// MARK: - JMAPClient EmailSubmission Methods

public extension JMAPClient {
    func queryEmailSubmissions(
        accountId: String? = nil,
        filter: EmailSubmissionFilter? = nil,
        sort: [Comparator]? = nil,
        position: Int? = nil,
        anchor: String? = nil,
        anchorOffset: Int? = nil,
        limit: Int? = nil,
        calculateTotal: Bool? = nil
    ) async throws -> QueryResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.submission)
        let request = EmailSubmissionQueryRequest(
            accountId: resolved,
            filter: filter,
            sort: sort,
            position: position,
            anchor: anchor,
            anchorOffset: anchorOffset,
            limit: limit,
            calculateTotal: calculateTotal
        )
        return try await executeSingle(
            method: "EmailSubmission/query",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.submission]
        )
    }

    func getEmailSubmissions(
        accountId: String? = nil,
        ids: [String]? = nil,
        properties: [String]? = nil
    ) async throws -> GetResponse<EmailSubmission> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.submission)
        return try await executeChunkedGet(
            method: "EmailSubmission/get",
            accountId: resolved,
            ids: ids,
            properties: properties,
            using: [JMAPCapability.core, JMAPCapability.submission]
        )
    }

    func getEmailSubmissionChanges(
        accountId: String? = nil,
        sinceState: String,
        maxChanges: Int? = nil
    ) async throws -> ChangesResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.submission)
        let request = ChangesRequest(accountId: resolved, sinceState: sinceState, maxChanges: maxChanges)
        return try await executeSingle(
            method: "EmailSubmission/changes",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.submission]
        )
    }

    func setEmailSubmissions(
        accountId: String? = nil,
        ifInState: String? = nil,
        create: [String: EmailSubmissionCreate]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil,
        onSuccessUpdateEmail: [String: PatchObject]? = nil,
        onSuccessDestroyEmail: [String]? = nil
    ) async throws -> SetResponse<EmailSubmission> {
        if let create {
            for (creationId, submission) in create {
                if let envelope = submission.envelope, envelope.rcptTo.isEmpty {
                    throw JMAPError.invalidRequest(
                        "EmailSubmission '\(creationId)' includes an explicit envelope with empty rcptTo"
                    )
                }
            }
        }

        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.submission)
        let request = EmailSubmissionSetRequest(
            accountId: resolved,
            ifInState: ifInState,
            create: create,
            update: update,
            destroy: destroy,
            onSuccessUpdateEmail: onSuccessUpdateEmail,
            onSuccessDestroyEmail: onSuccessDestroyEmail
        )
        var capabilities = [JMAPCapability.core, JMAPCapability.submission]
        if onSuccessUpdateEmail != nil || onSuccessDestroyEmail != nil {
            capabilities.append(JMAPCapability.mail)
        }
        return try await executeSingle(
            method: "EmailSubmission/set",
            arguments: request,
            using: capabilities
        )
    }

    /// Cancels a pending delayed/scheduled submission by patching `undoStatus` to `"canceled"`.
    func cancelEmailSubmission(
        id: String,
        accountId: String? = nil
    ) async throws -> SetResponse<EmailSubmission> {
        try await setEmailSubmissions(
            accountId: accountId,
            update: [id: .cancelEmailSubmission()]
        )
    }
}
