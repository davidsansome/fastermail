import Foundation

/// RFC 8621 §6 `Identity` object representing a sender address (including Fastmail wildcard `*@domain` identities).
public struct Identity: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let name: String?
    public let email: String
    public let replyTo: [EmailAddress]?
    public let bcc: [EmailAddress]?
    public let textSignature: String?
    public let htmlSignature: String?
    public let mayDelete: Bool?

    public init(
        id: String,
        name: String? = nil,
        email: String,
        replyTo: [EmailAddress]? = nil,
        bcc: [EmailAddress]? = nil,
        textSignature: String? = nil,
        htmlSignature: String? = nil,
        mayDelete: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.email = email
        self.replyTo = replyTo
        self.bcc = bcc
        self.textSignature = textSignature
        self.htmlSignature = htmlSignature
        self.mayDelete = mayDelete
    }

    /// True if this identity represents a wildcard domain identity (`*@domain.tld`).
    public var isWildcard: Bool {
        email.hasPrefix("*@") && email.count > 2
    }

    /// Lowercased domain portion if this is a `*@domain` wildcard identity.
    public var wildcardDomain: String? {
        guard isWildcard else { return nil }
        let domain = String(email.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return domain.isEmpty ? nil : domain
    }

    /// Returns whether this identity can send from `emailAddress` (case-insensitive exact match or `*@domain` match).
    public func matches(emailAddress: String) -> Bool {
        let candidate = emailAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let atIndex = candidate.lastIndex(of: "@") else {
            return false
        }
        let candidateLocal = candidate[..<atIndex]
        let candidateDomain = candidate[candidate.index(after: atIndex)...]
        guard !candidateLocal.isEmpty, !candidateDomain.isEmpty else {
            return false
        }

        if let wildcardDomain {
            return candidateDomain == wildcardDomain
        }

        return email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == candidate
    }
}

public extension Collection where Element == Identity {
    /// Returns all identities matching `emailAddress`, ordered with exact matches before wildcard `*@domain` matches.
    func matching(emailAddress: String) -> [Identity] {
        let matched = filter { $0.matches(emailAddress: emailAddress) }
        return matched.sorted { lhs, rhs in
            if lhs.isWildcard != rhs.isWildcard {
                return !lhs.isWildcard
            }
            return lhs.id < rhs.id
        }
    }

    /// Returns the best matching identity for `emailAddress`, preferring an exact address match over a `*@domain` wildcard match.
    func bestMatch(for emailAddress: String) -> Identity? {
        matching(emailAddress: emailAddress).first
    }
}

// MARK: - JMAPClient Identity Methods

public extension JMAPClient {
    func getIdentities(
        accountId: String? = nil,
        ids: [String]? = nil,
        properties: [String]? = nil
    ) async throws -> GetResponse<Identity> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.submission)
        return try await executeChunkedGet(
            method: "Identity/get",
            accountId: resolved,
            ids: ids,
            properties: properties,
            using: [JMAPCapability.core, JMAPCapability.submission]
        )
    }

    func getIdentityChanges(
        accountId: String? = nil,
        sinceState: String,
        maxChanges: Int? = nil
    ) async throws -> ChangesResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.submission)
        let request = ChangesRequest(accountId: resolved, sinceState: sinceState, maxChanges: maxChanges)
        return try await executeSingle(
            method: "Identity/changes",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.submission]
        )
    }
}
