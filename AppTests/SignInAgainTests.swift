import Foundation
import Storage
import Synchronization
import SyncEngine
import Testing
@testable import Fastermail

@MainActor
@Suite("A token that is no longer accepted")
struct SignInAgainTests {
    /// Knows accounts by token, and answers nothing but who they are.
    private final class Server: Sendable {
        let host = "sign-in-\(UUID().uuidString.lowercased()).local"
        let accounts = Mutex(["old": "acc"])
        let apiTokens = Mutex<[String]>([])

        init() {
            PushTestURLProtocol.register(host: host) { [weak self, host] request in
                guard let self else { throw URLError(.cancelled) }
                func reply(_ status: Int, _ body: [String: Any]) throws -> (HTTPURLResponse, Data) {
                    (
                        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                        try JSONSerialization.data(withJSONObject: body)
                    )
                }
                let token = (request.value(forHTTPHeaderField: "Authorization") ?? "").replacing("Bearer ", with: "")
                guard let account = accounts.withLock({ $0[token] }) else { return try reply(401, [:]) }
                if request.url!.path == "/session" {
                    return try reply(200, jmapSession(host: host, accountId: account, email: "\(account)@example.test"))
                }
                apiTokens.withLock { $0.append(token) }
                return try reply(503, [:])
            }
        }

        deinit { PushTestURLProtocol.unregister(host: host) }
    }

    private let server = Server()
    private let keychain = InMemoryKeychain()
    private let environment: AppEnvironment

    init() throws {
        let name = server.host
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        settings.notificationsEnabled = false
        environment = AppEnvironment(
            database: try .openInMemory(), keychain: keychain,
            attachmentCache: try AttachmentDiskCache(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(name)
            ),
            settings: settings, router: AppRouter(), jmapURLSession: PushTestURLProtocol.makeSession()
        )
    }

    /// Signed in, with a draft, and then the token is revoked.
    private func expire() async throws {
        try await environment.connect(apiToken: "old", customSessionURL: URL(string: "https://\(server.host)/session")!)
        try await environment.database.writer.write { db in
            try LocalDraftRecord(accountId: "acc", clientId: "d", subject: "Unsent").insert(db)
        }
        await environment.triggerSync()
        try await waitUntil("failed otherwise") { environment.syncFailure != nil }
        #expect(!environment.isSignInExpired)

        server.accounts.withLock { $0 = ["new": "acc", "other": "acc-2"] }
        await environment.triggerSync()
        try await waitUntil("expired") { environment.isSignInExpired }
        #expect(environment.isAuthenticated)
    }

    private func drafts() throws -> Int {
        try environment.database.reader.read { try LocalDraftRecord.fetchCount($0) }
    }

    @Test("A new one goes on with the same account, engine and mail")
    func newToken() async throws {
        try await expire()
        let engine = environment.syncEngine
        server.apiTokens.withLock { $0 = [] }

        try await environment.signInAgain(apiToken: " new\n")
        try await waitUntil("used") { server.apiTokens.withLock { $0.contains("new") } }
        try await waitUntil("no longer expired") { !environment.isSignInExpired }
        #expect(try keychain.string(forKey: CredentialKey.apiToken) == "new")
        #expect(environment.syncEngine === engine)
        #expect(try drafts() == 1)
        #expect(!server.apiTokens.withLock { $0.contains("old") })
        await environment.signOut()
    }

    @Test("A wrong one, or another account's, changes nothing", arguments: ["wrong", "other", " "])
    func refusedToken(_ token: String) async throws {
        try await expire()
        await #expect(throws: (any Error).self) { try await environment.signInAgain(apiToken: token) }
        #expect(environment.isSignInExpired && environment.isAuthenticated && environment.accountId == "acc")
        #expect(try keychain.string(forKey: CredentialKey.apiToken) == "old")
        #expect(try drafts() == 1)
        await environment.signOut()
    }
}
