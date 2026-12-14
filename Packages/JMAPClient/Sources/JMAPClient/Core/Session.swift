import Foundation

/// RFC 8620 §2 JMAP Session object returned by `GET /.well-known/jmap` (or custom session URL).
public struct JMAPSession: Sendable, Equatable, Codable {
    public let capabilities: [String: JSONValue]
    public let accounts: [String: JMAPAccount]
    public let primaryAccounts: [String: String]
    public let username: String
    public let apiUrl: String
    public let downloadUrl: String
    public let uploadUrl: String
    public let eventSourceUrl: String
    public let state: String

    public init(
        capabilities: [String: JSONValue],
        accounts: [String: JMAPAccount],
        primaryAccounts: [String: String],
        username: String,
        apiUrl: String,
        downloadUrl: String,
        uploadUrl: String,
        eventSourceUrl: String,
        state: String
    ) {
        self.capabilities = capabilities
        self.accounts = accounts
        self.primaryAccounts = primaryAccounts
        self.username = username
        self.apiUrl = apiUrl
        self.downloadUrl = downloadUrl
        self.uploadUrl = uploadUrl
        self.eventSourceUrl = eventSourceUrl
        self.state = state
    }

    public var apiURL: URL? { URL(string: apiUrl) }

    /// Decoded `urn:ietf:params:jmap:core` capability limits.
    public var coreCapability: CoreCapability {
        if let raw = capabilities[JMAPCapability.core],
           let decoded = try? raw.decode(CoreCapability.self) {
            return decoded
        }
        return CoreCapability()
    }

    /// Returns the primary account ID for a given capability URN, falling back to the first account advertising it.
    public func primaryAccountId(for capability: String) -> String? {
        if let id = primaryAccounts[capability], accounts[id] != nil {
            return id
        }
        return accounts.first(where: { $0.value.accountCapabilities[capability] != nil })?.key
    }

    public var primaryMailAccountId: String? {
        primaryAccountId(for: JMAPCapability.mail)
    }

    public var primarySubmissionAccountId: String? {
        primaryAccountId(for: JMAPCapability.submission)
    }

    public var primaryContactsAccountId: String? {
        primaryAccountId(for: JMAPCapability.contacts)
    }

    /// Checks whether a capability URN is advertised globally or on the specified account.
    public func supportsCapability(_ capability: String, accountId: String? = nil) -> Bool {
        if let accountId {
            if accounts[accountId]?.accountCapabilities[capability] != nil {
                return true
            }
            return capabilities[capability] != nil
        }
        if capabilities[capability] != nil {
            return true
        }
        return accounts.values.contains { $0.accountCapabilities[capability] != nil }
    }

    /// Whether the server/account supports RFC 9610 Contacts (`urn:ietf:params:jmap:contacts`).
    public func supportsContacts(accountId: String? = nil) -> Bool {
        if let accountId {
            return accounts[accountId]?.accountCapabilities[JMAPCapability.contacts] != nil
                || (capabilities[JMAPCapability.contacts] != nil && primaryAccounts[JMAPCapability.contacts] == accountId)
        }
        return capabilities[JMAPCapability.contacts] != nil
            || primaryAccounts[JMAPCapability.contacts] != nil
            || accounts.values.contains { $0.accountCapabilities[JMAPCapability.contacts] != nil }
    }

    /// Decoded `urn:ietf:params:jmap:mail` capability for an account (defaults to primary mail account).
    public func mailCapability(for accountId: String? = nil) -> MailCapability? {
        let resolvedId = accountId ?? primaryMailAccountId
        if let id = resolvedId,
           let raw = accounts[id]?.accountCapabilities[JMAPCapability.mail],
           let decoded = try? raw.decode(MailCapability.self) {
            return decoded
        }
        if let raw = capabilities[JMAPCapability.mail],
           let decoded = try? raw.decode(MailCapability.self) {
            return decoded
        }
        return nil
    }

    /// Decoded `urn:ietf:params:jmap:submission` capability for an account (defaults to primary submission account).
    public func submissionCapability(for accountId: String? = nil) -> SubmissionCapability? {
        let resolvedId = accountId ?? primarySubmissionAccountId
        if let id = resolvedId,
           let raw = accounts[id]?.accountCapabilities[JMAPCapability.submission],
           let decoded = try? raw.decode(SubmissionCapability.self) {
            return decoded
        }
        if let raw = capabilities[JMAPCapability.submission],
           let decoded = try? raw.decode(SubmissionCapability.self) {
            return decoded
        }
        return nil
    }

    /// Decoded `urn:ietf:params:jmap:contacts` capability for an account (defaults to primary contacts account).
    public func contactsCapability(for accountId: String? = nil) -> ContactsCapability? {
        let resolvedId = accountId ?? primaryContactsAccountId
        if let id = resolvedId,
           let raw = accounts[id]?.accountCapabilities[JMAPCapability.contacts] {
            return ContactsCapability(rawValue: raw)
        }
        if let raw = capabilities[JMAPCapability.contacts] {
            return ContactsCapability(rawValue: raw)
        }
        return nil
    }

    // MARK: - Convenience Limits

    public var maxObjectsInGet: Int { coreCapability.maxObjectsInGet }
    public var maxObjectsInSet: Int { coreCapability.maxObjectsInSet }
    public var maxCallsInRequest: Int { coreCapability.maxCallsInRequest }
    public var maxSizeRequest: Int64 { coreCapability.maxSizeRequest }
    public var maxSizeUpload: Int64 { coreCapability.maxSizeUpload }

    public func maxDelayedSend(for accountId: String? = nil) -> Int {
        submissionCapability(for: accountId)?.maxDelayedSend ?? 0
    }

    public func futureReleaseParameters(for accountId: String? = nil) -> [String] {
        submissionCapability(for: accountId)?.futureReleaseParameters ?? []
    }

    public func supportsFutureRelease(for accountId: String? = nil) -> Bool {
        submissionCapability(for: accountId)?.supportsFutureRelease ?? false
    }
}

/// An account entry in `JMAPSession.accounts`.
public struct JMAPAccount: Sendable, Equatable, Codable {
    public let name: String
    public let isPersonal: Bool
    public let isReadOnly: Bool
    public let accountCapabilities: [String: JSONValue]

    public init(
        name: String,
        isPersonal: Bool = true,
        isReadOnly: Bool = false,
        accountCapabilities: [String: JSONValue] = [:]
    ) {
        self.name = name
        self.isPersonal = isPersonal
        self.isReadOnly = isReadOnly
        self.accountCapabilities = accountCapabilities
    }
}

/// RFC 8620 §2 `urn:ietf:params:jmap:core` capability parameters.
public struct CoreCapability: Sendable, Equatable, Codable {
    public let maxSizeUpload: Int64
    public let maxConcurrentUpload: Int
    public let maxSizeRequest: Int64
    public let maxConcurrentRequests: Int
    public let maxCallsInRequest: Int
    public let maxObjectsInGet: Int
    public let maxObjectsInSet: Int
    public let collationAlgorithms: [String]

    public init(
        maxSizeUpload: Int64 = 50_000_000,
        maxConcurrentUpload: Int = 4,
        maxSizeRequest: Int64 = 10_000_000,
        maxConcurrentRequests: Int = 4,
        maxCallsInRequest: Int = 16,
        maxObjectsInGet: Int = 500,
        maxObjectsInSet: Int = 500,
        collationAlgorithms: [String] = []
    ) {
        self.maxSizeUpload = maxSizeUpload
        self.maxConcurrentUpload = maxConcurrentUpload
        self.maxSizeRequest = maxSizeRequest
        self.maxConcurrentRequests = maxConcurrentRequests
        self.maxCallsInRequest = maxCallsInRequest
        self.maxObjectsInGet = maxObjectsInGet
        self.maxObjectsInSet = maxObjectsInSet
        self.collationAlgorithms = collationAlgorithms
    }

    private enum CodingKeys: String, CodingKey {
        case maxSizeUpload, maxConcurrentUpload, maxSizeRequest, maxConcurrentRequests
        case maxCallsInRequest, maxObjectsInGet, maxObjectsInSet, collationAlgorithms
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.maxSizeUpload = try container.decodeIfPresent(Int64.self, forKey: .maxSizeUpload) ?? 50_000_000
        self.maxConcurrentUpload = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentUpload) ?? 4
        self.maxSizeRequest = try container.decodeIfPresent(Int64.self, forKey: .maxSizeRequest) ?? 10_000_000
        self.maxConcurrentRequests = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentRequests) ?? 4
        self.maxCallsInRequest = try container.decodeIfPresent(Int.self, forKey: .maxCallsInRequest) ?? 16
        self.maxObjectsInGet = try container.decodeIfPresent(Int.self, forKey: .maxObjectsInGet) ?? 500
        self.maxObjectsInSet = try container.decodeIfPresent(Int.self, forKey: .maxObjectsInSet) ?? 500
        self.collationAlgorithms = try container.decodeIfPresent([String].self, forKey: .collationAlgorithms) ?? []
    }
}

/// RFC 8621 §1.3.1 `urn:ietf:params:jmap:mail` capability parameters.
public struct MailCapability: Sendable, Equatable, Codable {
    public let maxMailboxesPerEmail: Int?
    public let maxMailboxDepth: Int?
    public let maxSizeMailboxName: Int
    public let maxSizeAttachmentsPerEmail: Int64
    public let emailQuerySortOptions: [String]
    public let mayCreateTopLevelMailbox: Bool

    public init(
        maxMailboxesPerEmail: Int? = nil,
        maxMailboxDepth: Int? = nil,
        maxSizeMailboxName: Int = 255,
        maxSizeAttachmentsPerEmail: Int64 = 50_000_000,
        emailQuerySortOptions: [String] = [],
        mayCreateTopLevelMailbox: Bool = true
    ) {
        self.maxMailboxesPerEmail = maxMailboxesPerEmail
        self.maxMailboxDepth = maxMailboxDepth
        self.maxSizeMailboxName = maxSizeMailboxName
        self.maxSizeAttachmentsPerEmail = maxSizeAttachmentsPerEmail
        self.emailQuerySortOptions = emailQuerySortOptions
        self.mayCreateTopLevelMailbox = mayCreateTopLevelMailbox
    }

    private enum CodingKeys: String, CodingKey {
        case maxMailboxesPerEmail, maxMailboxDepth, maxSizeMailboxName
        case maxSizeAttachmentsPerEmail, emailQuerySortOptions, mayCreateTopLevelMailbox
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.maxMailboxesPerEmail = try container.decodeIfPresent(Int.self, forKey: .maxMailboxesPerEmail)
        self.maxMailboxDepth = try container.decodeIfPresent(Int.self, forKey: .maxMailboxDepth)
        self.maxSizeMailboxName = try container.decodeIfPresent(Int.self, forKey: .maxSizeMailboxName) ?? 255
        self.maxSizeAttachmentsPerEmail = try container.decodeIfPresent(Int64.self, forKey: .maxSizeAttachmentsPerEmail) ?? 50_000_000
        self.emailQuerySortOptions = try container.decodeIfPresent([String].self, forKey: .emailQuerySortOptions) ?? []
        self.mayCreateTopLevelMailbox = try container.decodeIfPresent(Bool.self, forKey: .mayCreateTopLevelMailbox) ?? true
    }
}

/// RFC 8621 §1.3.2 `urn:ietf:params:jmap:submission` capability parameters.
public struct SubmissionCapability: Sendable, Equatable, Codable {
    public let maxDelayedSend: Int
    public let submissionExtensions: [String: [String]]

    public init(
        maxDelayedSend: Int = 0,
        submissionExtensions: [String: [String]] = [:]
    ) {
        self.maxDelayedSend = maxDelayedSend
        self.submissionExtensions = submissionExtensions
    }

    private enum CodingKeys: String, CodingKey {
        case maxDelayedSend, submissionExtensions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.maxDelayedSend = try container.decodeIfPresent(Int.self, forKey: .maxDelayedSend) ?? 0
        self.submissionExtensions = try container.decodeIfPresent([String: [String]].self, forKey: .submissionExtensions) ?? [:]
    }

    /// Parameters supported for RFC 4865 `FUTURERELEASE` (e.g., `["for", "until"]`).
    public var futureReleaseParameters: [String] {
        submissionExtensions["FUTURERELEASE"] ?? []
    }

    public var supportsFutureRelease: Bool {
        maxDelayedSend > 0 || !futureReleaseParameters.isEmpty
    }

    public var supportsHoldFor: Bool {
        futureReleaseParameters.contains { $0.caseInsensitiveCompare("for") == .orderedSame }
            || (maxDelayedSend > 0 && futureReleaseParameters.isEmpty)
    }

    public var supportsHoldUntil: Bool {
        futureReleaseParameters.contains { $0.caseInsensitiveCompare("until") == .orderedSame }
            || (maxDelayedSend > 0 && futureReleaseParameters.isEmpty)
    }
}

/// RFC 9610 `urn:ietf:params:jmap:contacts` capability descriptor.
public struct ContactsCapability: Sendable, Equatable {
    public let raw: [String: JSONValue]

    public init(raw: [String: JSONValue] = [:]) {
        self.raw = raw
    }

    public init(rawValue: JSONValue) {
        self.raw = rawValue.objectValue ?? [:]
    }
}
