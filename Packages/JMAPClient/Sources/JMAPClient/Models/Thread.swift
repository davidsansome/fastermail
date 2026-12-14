import Foundation

/// RFC 8621 §3 `Thread` object (`JMAPThread` avoids shadowing `Foundation.Thread`).
public struct JMAPThread: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let emailIds: [String]

    public init(id: String, emailIds: [String]) {
        self.id = id
        self.emailIds = emailIds
    }
}

// MARK: - JMAPClient Thread Methods

public extension JMAPClient {
    func getThreads(
        accountId: String? = nil,
        ids: [String]
    ) async throws -> GetResponse<JMAPThread> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        return try await executeChunkedGet(
            method: "Thread/get",
            accountId: resolved,
            ids: ids,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func getThreadChanges(
        accountId: String? = nil,
        sinceState: String,
        maxChanges: Int? = nil
    ) async throws -> ChangesResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = ChangesRequest(accountId: resolved, sinceState: sinceState, maxChanges: maxChanges)
        return try await executeSingle(
            method: "Thread/changes",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }
}
