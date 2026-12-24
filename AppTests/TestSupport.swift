import Foundation
import Testing

/// Waits for `condition` to come true, and records an issue if it doesn't in good time.
@MainActor
func waitUntil(
    _ what: Comment = "Timed out", sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    for _ in 0..<250 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record(what, sourceLocation: sourceLocation)
}

/// The answer of a JMAP server at `host` to who the account is.
func jmapSession(host: String, accountId: String, email: String) -> [String: Any] {
    let mail = "urn:ietf:params:jmap:mail"
    return [
        "capabilities": ["urn:ietf:params:jmap:core": [:], mail: [:]],
        "accounts": [accountId: [
            "name": email, "isPersonal": true, "isReadOnly": false, "accountCapabilities": [mail: [:]],
        ]],
        "primaryAccounts": [mail: accountId],
        "username": email,
        "apiUrl": "https://\(host)/jmap/api",
        "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
        "uploadUrl": "https://\(host)/ul/{accountId}/",
        "eventSourceUrl": "https://\(host)/es",
        "state": "s1",
    ]
}
