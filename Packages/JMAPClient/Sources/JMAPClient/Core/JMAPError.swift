import Foundation

/// Top-level error type thrown by `JMAPClient`, `JMAPBlobTransfer`, and `JMAPEventSource`.
public enum JMAPError: Error, Sendable, Equatable {
    /// HTTP 401 Unauthorized (invalid or expired bearer token).
    case unauthorized(message: String?)

    /// HTTP 429 Too Many Requests, with optional `Retry-After` interval in seconds.
    case rateLimited(retryAfter: TimeInterval?)

    /// RFC 7807 / RFC 8620 §3.6.1 request-level problem details error.
    case requestProblem(JMAPProblemDetails)

    /// Unexpected non-2xx HTTP response.
    case httpStatus(code: Int, body: String?)

    /// A JMAP method invocation returned an `"error"` response tuple (RFC 8620 §3.6.2).
    case methodError(JMAPMethodError)

    /// One or more items failed in a `/set` call (RFC 8620 §5.3).
    case setErrors(
        notCreated: [String: JMAPSetError],
        notUpdated: [String: JMAPSetError],
        notDestroyed: [String: JMAPSetError]
    )

    /// The requested capability URN is not advertised by the server or account.
    case unsupportedCapability(String)

    /// Session discovery has not been performed yet, or no primary account exists for the capability.
    case missingAccount(capability: String)

    /// The server response did not contain the expected method response for a call ID.
    case missingMethodResponse(callId: String, expectedMethod: String)

    /// Client-side validation failure (e.g., empty `Envelope.rcptTo`, invalid URL template, or call batch exceeding `maxCallsInRequest`).
    case invalidRequest(String)

    /// Encoding or decoding failure.
    case codingError(String)

    /// Underlying transport/network error (e.g., `URLError` description).
    case transportError(String)
}

extension JMAPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unauthorized(let message):
            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Unauthorized (HTTP 401): \(message)"
            }
            return "Unauthorized (HTTP 401). Check that your Fastmail API token is valid and has Mail access."
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "Rate limited by Fastmail (HTTP 429). Retry after \(Int(ceil(retryAfter)))s."
            }
            return "Rate limited by Fastmail (HTTP 429). Please try again shortly."
        case .requestProblem(let problem):
            return problem.detail ?? problem.title ?? "JMAP request error: \(problem.type)"
        case .httpStatus(let code, let body):
            if let body, !body.isEmpty {
                return "Server returned HTTP \(code): \(body)"
            }
            return "Server returned HTTP \(code)."
        case .methodError(let err):
            return err.description ?? "JMAP method error: \(err.type.rawValue)"
        case .setErrors(let notCreated, let notUpdated, let notDestroyed):
            let first = notCreated.values.first ?? notUpdated.values.first ?? notDestroyed.values.first
            return first?.description ?? "JMAP update failed (\(first?.type.rawValue ?? "unknown"))."
        case .unsupportedCapability(let capability):
            return "Server does not support required capability: \(capability)"
        case .missingAccount(let capability):
            return "No account available for capability: \(capability)"
        case .missingMethodResponse(_, let expectedMethod):
            return "Server response was missing expected \(expectedMethod) data."
        case .invalidRequest(let detail):
            return detail
        case .codingError(let detail):
            return "Failed to parse JMAP response: \(detail)"
        case .transportError(let detail):
            return detail
        }
    }
}

/// RFC 7807 Problem Details object returned for JMAP request-level HTTP errors (RFC 8620 §3.6.1).
public struct JMAPProblemDetails: Sendable, Equatable, Codable {
    public let type: String
    public let status: Int?
    public let title: String?
    public let detail: String?
    public let limit: String?

    public init(
        type: String,
        status: Int? = nil,
        title: String? = nil,
        detail: String? = nil,
        limit: String? = nil
    ) {
        self.type = type
        self.status = status
        self.title = title
        self.detail = detail
        self.limit = limit
    }

    public var isRequestTooLarge: Bool {
        type == "urn:ietf:params:jmap:error:limit" && limit == "maxSizeRequest"
    }

    public var isUnknownCapability: Bool {
        type == "urn:ietf:params:jmap:error:unknownCapability"
    }
}

/// Known JMAP method-level error types (RFC 8620 §3.6.2 + RFC 8621).
public enum JMAPMethodErrorType: Sendable, Hashable {
    case serverUnavailable
    case serverFail
    case serverPartialFail
    case unknownMethod
    case invalidArguments
    case invalidResultReference
    case forbidden
    case accountNotFound
    case accountNotSupportedByMethod
    case accountReadOnly
    case cannotCalculateChanges
    case stateMismatch
    case requestTooLarge
    case anchorNotFound
    case unsupportedSort
    case unsupportedFilter
    case tooManyChanges
    case fromAccountNotFound
    case fromAccountNotSupportedByMethod
    case mailboxHasEmail
    case mailboxHasChild
    case forbiddenFrom
    case cannotUnsend
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "serverUnavailable": self = .serverUnavailable
        case "serverFail": self = .serverFail
        case "serverPartialFail": self = .serverPartialFail
        case "unknownMethod": self = .unknownMethod
        case "invalidArguments": self = .invalidArguments
        case "invalidResultReference": self = .invalidResultReference
        case "forbidden": self = .forbidden
        case "accountNotFound": self = .accountNotFound
        case "accountNotSupportedByMethod": self = .accountNotSupportedByMethod
        case "accountReadOnly": self = .accountReadOnly
        case "cannotCalculateChanges": self = .cannotCalculateChanges
        case "stateMismatch": self = .stateMismatch
        case "requestTooLarge": self = .requestTooLarge
        case "anchorNotFound": self = .anchorNotFound
        case "unsupportedSort": self = .unsupportedSort
        case "unsupportedFilter": self = .unsupportedFilter
        case "tooManyChanges": self = .tooManyChanges
        case "fromAccountNotFound": self = .fromAccountNotFound
        case "fromAccountNotSupportedByMethod": self = .fromAccountNotSupportedByMethod
        case "mailboxHasEmail": self = .mailboxHasEmail
        case "mailboxHasChild": self = .mailboxHasChild
        case "forbiddenFrom": self = .forbiddenFrom
        case "cannotUnsend": self = .cannotUnsend
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .serverUnavailable: return "serverUnavailable"
        case .serverFail: return "serverFail"
        case .serverPartialFail: return "serverPartialFail"
        case .unknownMethod: return "unknownMethod"
        case .invalidArguments: return "invalidArguments"
        case .invalidResultReference: return "invalidResultReference"
        case .forbidden: return "forbidden"
        case .accountNotFound: return "accountNotFound"
        case .accountNotSupportedByMethod: return "accountNotSupportedByMethod"
        case .accountReadOnly: return "accountReadOnly"
        case .cannotCalculateChanges: return "cannotCalculateChanges"
        case .stateMismatch: return "stateMismatch"
        case .requestTooLarge: return "requestTooLarge"
        case .anchorNotFound: return "anchorNotFound"
        case .unsupportedSort: return "unsupportedSort"
        case .unsupportedFilter: return "unsupportedFilter"
        case .tooManyChanges: return "tooManyChanges"
        case .fromAccountNotFound: return "fromAccountNotFound"
        case .fromAccountNotSupportedByMethod: return "fromAccountNotSupportedByMethod"
        case .mailboxHasEmail: return "mailboxHasEmail"
        case .mailboxHasChild: return "mailboxHasChild"
        case .forbiddenFrom: return "forbiddenFrom"
        case .cannotUnsend: return "cannotUnsend"
        case .unknown(let value): return value
        }
    }
}

extension JMAPMethodErrorType: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Decoded payload of a JMAP `["error", { "type": "...", "description": "..." }, callId]` response.
public struct JMAPMethodError: Error, Sendable, Equatable, Codable {
    public let type: JMAPMethodErrorType
    public let description: String?
    public let arguments: [String]?

    public init(type: JMAPMethodErrorType, description: String? = nil, arguments: [String]? = nil) {
        self.type = type
        self.description = description
        self.arguments = arguments
    }
}

/// Known JMAP `/set` per-object error types (RFC 8620 §5.3 + RFC 8621).
public enum JMAPSetErrorType: Sendable, Hashable {
    case forbidden
    case overQuota
    case tooLarge
    case rateLimit
    case notFound
    case invalidPatch
    case willDestroy
    case invalidProperties
    case singleton
    case alreadyExists
    case stateMismatch
    case mailboxHasEmail
    case mailboxHasChild
    case forbiddenFrom
    case cannotUnsend
    case invalidEmail
    case tooManyKeywords
    case tooManyMailboxes
    case forbiddenMailFrom
    case forbiddenToSend
    case forbiddenRcptTo
    case maxRecipients
    case size
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "forbidden": self = .forbidden
        case "overQuota": self = .overQuota
        case "tooLarge": self = .tooLarge
        case "rateLimit": self = .rateLimit
        case "notFound": self = .notFound
        case "invalidPatch": self = .invalidPatch
        case "willDestroy": self = .willDestroy
        case "invalidProperties": self = .invalidProperties
        case "singleton": self = .singleton
        case "alreadyExists": self = .alreadyExists
        case "stateMismatch": self = .stateMismatch
        case "mailboxHasEmail": self = .mailboxHasEmail
        case "mailboxHasChild": self = .mailboxHasChild
        case "forbiddenFrom": self = .forbiddenFrom
        case "cannotUnsend": self = .cannotUnsend
        case "invalidEmail": self = .invalidEmail
        case "tooManyKeywords": self = .tooManyKeywords
        case "tooManyMailboxes": self = .tooManyMailboxes
        case "forbiddenMailFrom": self = .forbiddenMailFrom
        case "forbiddenToSend": self = .forbiddenToSend
        case "forbiddenRcptTo": self = .forbiddenRcptTo
        case "maxRecipients": self = .maxRecipients
        case "size": self = .size
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .forbidden: return "forbidden"
        case .overQuota: return "overQuota"
        case .tooLarge: return "tooLarge"
        case .rateLimit: return "rateLimit"
        case .notFound: return "notFound"
        case .invalidPatch: return "invalidPatch"
        case .willDestroy: return "willDestroy"
        case .invalidProperties: return "invalidProperties"
        case .singleton: return "singleton"
        case .alreadyExists: return "alreadyExists"
        case .stateMismatch: return "stateMismatch"
        case .mailboxHasEmail: return "mailboxHasEmail"
        case .mailboxHasChild: return "mailboxHasChild"
        case .forbiddenFrom: return "forbiddenFrom"
        case .cannotUnsend: return "cannotUnsend"
        case .invalidEmail: return "invalidEmail"
        case .tooManyKeywords: return "tooManyKeywords"
        case .tooManyMailboxes: return "tooManyMailboxes"
        case .forbiddenMailFrom: return "forbiddenMailFrom"
        case .forbiddenToSend: return "forbiddenToSend"
        case .forbiddenRcptTo: return "forbiddenRcptTo"
        case .maxRecipients: return "maxRecipients"
        case .size: return "size"
        case .unknown(let value): return value
        }
    }
}

extension JMAPSetErrorType: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Decoded `SetError` object returned in `notCreated`, `notUpdated`, or `notDestroyed`.
public struct JMAPSetError: Error, Sendable, Equatable, Codable {
    public let type: JMAPSetErrorType
    public let description: String?
    public let properties: [String]?
    public let existingId: String?
    /// With `blobNotFound`, the blobs the server doesn't have (RFC 8621 §4.6).
    public let notFound: [String]?

    public init(
        type: JMAPSetErrorType,
        description: String? = nil,
        properties: [String]? = nil,
        existingId: String? = nil,
        notFound: [String]? = nil
    ) {
        self.type = type
        self.description = description
        self.properties = properties
        self.existingId = existingId
        self.notFound = notFound
    }
}

/// Helper for parsing HTTP `Retry-After` headers (delay-seconds or HTTP-date per RFC 9110 §10.2.3).
enum RetryAfterParser {
    static func parse(_ headerValue: String?, now: Date = Date()) -> TimeInterval? {
        guard let trimmed = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(trimmed), seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }
}
