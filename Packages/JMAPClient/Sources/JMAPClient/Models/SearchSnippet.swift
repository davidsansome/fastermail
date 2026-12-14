import Foundation

/// RFC 8621 §5 `SearchSnippet` object with highlighted `<mark>` excerpts.
public struct SearchSnippet: Sendable, Equatable, Codable {
    public let emailId: String
    public let subject: String?
    public let preview: String?

    public init(emailId: String, subject: String? = nil, preview: String? = nil) {
        self.emailId = emailId
        self.subject = subject
        self.preview = preview
    }
}

public struct SearchSnippetGetRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let filter: EmailFilter?
    public let emailIds: [String]

    public init(accountId: String, filter: EmailFilter? = nil, emailIds: [String]) {
        self.accountId = accountId
        self.filter = filter
        self.emailIds = emailIds
    }
}

public struct SearchSnippetGetResponse: Sendable, Equatable, Codable {
    public let accountId: String
    public let list: [SearchSnippet]
    public let notFound: [String]?

    public init(accountId: String, list: [SearchSnippet], notFound: [String]? = nil) {
        self.accountId = accountId
        self.list = list
        self.notFound = notFound
    }
}

// MARK: - JMAPClient SearchSnippet Methods

public extension JMAPClient {
    func getSearchSnippets(
        accountId: String? = nil,
        filter: EmailFilter? = nil,
        emailIds: [String]
    ) async throws -> SearchSnippetGetResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = SearchSnippetGetRequest(
            accountId: resolved,
            filter: filter,
            emailIds: emailIds
        )
        return try await executeSingle(
            method: "SearchSnippet/get",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }
}
