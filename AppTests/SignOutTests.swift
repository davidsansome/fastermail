import Foundation
import JMAPClient
import Storage
import Synchronization
import SyncEngine
import Testing
@testable import Fastermail

/// An `InMemoryKeychain` that can be locked, or refuse to delete.
private final class SwitchableKeychain: KeychainStoring, Sendable {
    struct Faults {
        var isLocked = false
        var refusesDeletes = false
        var refusesWrites = false
        var beforeDeleteAll: (@Sendable () -> Void)?
    }

    let faults = Mutex(Faults())
    let inner = InMemoryKeychain()

    private func check(_ isFaulty: (Faults) -> Bool) throws {
        if faults.withLock({ $0.isLocked || isFaulty($0) }) { throw StorageError.keychainError(status: -25308) }
    }

    func setData(_ data: Data, forKey key: String) throws {
        try check { $0.refusesWrites }
        try inner.setData(data, forKey: key)
    }

    func data(forKey key: String) throws -> Data? {
        try check { _ in false }
        return try inner.data(forKey: key)
    }

    func delete(forKey key: String) throws {
        try check { $0.refusesDeletes }
        try inner.delete(forKey: key)
    }

    func deleteAll() throws {
        faults.withLock { $0.beforeDeleteAll }?()
        try check { $0.refusesDeletes }
        try inner.deleteAll()
    }
}

/// The Worker's push routes and the JMAP session and `PushSubscription` calls, on one host.
private final class FakeWorker: Sendable {
    struct State {
        var registrations = 0
        var channels: Set<String> = []
        /// The path at which the next request waits for `release`.
        var holdAt: String?
        var isHolding = false
    }

    let state = Mutex(State())
    let release = DispatchSemaphore(value: 0)
    let host = "signout-\(UUID().uuidString.lowercased()).local"

    var sessionURL: URL { URL(string: "https://\(host)/.well-known/jmap")! }

    init() {
        PushTestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try self.respond(to: request)
        }
    }

    deinit {
        PushTestURLProtocol.unregister(host: host)
    }

    private func respond(to request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = request.url!
        let path = url.path
        func json(_ object: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, try JSONSerialization.data(withJSONObject: object))
        }
        // The channel exists from the moment the request arrives, answered or not.
        var channelId = ""
        if path == "/push/register" {
            channelId = state.withLock {
                $0.registrations += 1
                let id = "ch_0123456789abcdef012345_\($0.registrations)"
                $0.channels.insert(id)
                return id
            }
        }
        let isHeld = state.withLock { state in
            guard let holdAt = state.holdAt, path.hasPrefix(holdAt) else { return false }
            state.holdAt = nil
            state.isHolding = true
            return true
        }
        if isHeld {
            _ = release.wait(timeout: .now() + 10)
        }

        switch path {
        case "/.well-known/jmap":
            return try json([
                "capabilities": [JMAPCapability.core: [
                    "maxSizeUpload": 1000, "maxConcurrentUpload": 1, "maxSizeRequest": 100_000,
                    "maxConcurrentRequests": 4, "maxCallsInRequest": 16, "maxObjectsInGet": 500,
                    "maxObjectsInSet": 500, "collationAlgorithms": [],
                ], JMAPCapability.mail: [:]],
                "accounts": ["acc-1": [
                    "name": "user@example.com", "isPersonal": true, "isReadOnly": false,
                    "accountCapabilities": [JMAPCapability.mail: [:]],
                ]],
                "primaryAccounts": [JMAPCapability.mail: "acc-1"],
                "username": "user@example.com",
                "apiUrl": "https://\(host)/api",
                "downloadUrl": "https://\(host)/download/{accountId}/{blobId}/{name}",
                "uploadUrl": "https://\(host)/upload/{accountId}/",
                "eventSourceUrl": "https://\(host)/events",
                "state": "s1",
            ])
        case "/api":
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let responses = (body?["methodCalls"] as? [[Any]] ?? []).compactMap { call -> [Any]? in
                guard call[0] as? String == "PushSubscription/set", let arguments = call[1] as? [String: Any] else {
                    return nil
                }
                let created = (arguments["create"] as? [String: Any] ?? [:]).keys.reduce(into: [String: Any]()) {
                    $0[$1] = ["id": "ps-\($1)"]
                }
                return ["PushSubscription/set", ["created": created], call[2]]
            }
            return try json(["methodResponses": responses, "sessionState": "s1"])
        case "/push/register":
            return try json([
                "channelId": channelId, "deviceId": "device-1", "deviceKey": "key",
                "state": "pendingVerification", "channelType": "dual", "apnsEnvironment": "sandbox",
                "alertUrl": "https://\(host)/push/alert/\(channelId)",
                "syncUrl": "https://\(host)/push/sync/\(channelId)",
            ], status: 201)
        case _ where path.hasPrefix("/push/verification/"):
            // Never arrives: only cancellation ends the registration before its attempts run out.
            return try json(["channelId": url.lastPathComponent, "state": "pendingVerification", "verifications": []])
        case _ where path.hasPrefix("/push/channel/"):
            state.withLock { _ = $0.channels.remove(url.lastPathComponent) }
            return try json(["ok": true, "deleted": true])
        default:
            return try json(["error": "Not found"], status: 404)
        }
    }
}

@MainActor
@Suite("Signing out removes the account from the device")
struct SignOutCleanupTests {
    /// A Keychain before the first unlock.
    private struct LockedKeychain: KeychainStoring {
        func setData(_ data: Data, forKey key: String) throws { throw StorageError.keychainError(status: -25308) }
        func data(forKey key: String) throws -> Data? { throw StorageError.keychainError(status: -25308) }
        func delete(forKey key: String) throws { throw StorageError.keychainError(status: -25308) }
        func deleteAll() throws { throw StorageError.keychainError(status: -25308) }
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("signout-\(UUID().uuidString)")
        let temporary: URL
        let defaults = UserDefaults(suiteName: "signout-\(UUID().uuidString)")!
        let database: AppGroupDatabase
        let cache: AttachmentDiskCache
        let environment: AppEnvironment

        @MainActor
        init(
            keychain: any KeychainStoring,
            jmapURLSession: URLSession = .shared,
            pushCoordinator: PushAndBackgroundCoordinator? = nil,
            isProtectedDataAvailable: (@MainActor () -> Bool)? = nil
        ) throws {
            temporary = directory.appendingPathComponent("tmp")
            try FileManager.default.createDirectory(
                at: temporary.appendingPathComponent("fastermail-compose-uploads"), withIntermediateDirectories: true
            )
            try Data("secret".utf8).write(to: temporary.appendingPathComponent("fastermail-compose-uploads/secret.txt"))
            database = try AppGroupDatabase.openInMemory()
            cache = try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache"))
            try cache.store(blobId: "blob-1", filename: "secret.pdf", data: Data("secret".utf8))
            let settings = AppSettings(defaults: defaults)
            settings.notificationsEnabled = false
            settings.mailboxMode = .folders
            environment = AppEnvironment(
                database: database,
                keychain: keychain,
                attachmentCache: cache,
                settings: settings,
                pushCoordinator: pushCoordinator,
                jmapURLSession: jmapURLSession,
                temporaryDirectory: temporary,
                isProtectedDataAvailable: isProtectedDataAvailable
            )
            environment.searchHistory = SearchHistoryStore(defaults: defaults)
            environment.searchHistory.record(query: "secret")
            environment.searchHistory.setIcon("star", for: "saved-1")
            try seed("acc-1")
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        func seed(_ accountId: String) throws {
            let file = UUID().uuidString
            try database.writer.write { db in
                try EmailRecord(
                    accountId: accountId, id: "em-\(accountId)", threadId: "th-1", receivedAt: 1, subject: "secret"
                ).insert(db)
                try LocalDraftRecord(
                    accountId: accountId, clientId: "draft-1", subject: "secret",
                    attachmentsJson: StorageJSON.encode([
                        EmailAttachmentValue(blobId: "", name: "a", type: "text/plain", size: 6, localFile: file),
                    ])
                ).insert(db)
            }
            try database.draftAttachments.add(
                temporary.appendingPathComponent("fastermail-compose-uploads/secret.txt"), as: file
            )
        }

        func rows(_ accountId: String? = nil) throws -> Int {
            try database.reader.read { db in
                try ["emails", "local_drafts"].reduce(0) {
                    try $0 + (Int.fetchOne(
                        db,
                        sql: "SELECT COUNT(*) FROM \($1) WHERE ? IS NULL OR accountId = ?",
                        arguments: [accountId, accountId]
                    ) ?? 0)
                }
            }
        }

        @MainActor
        func expectErased() throws {
            #expect(try rows() == 0)
            #expect(!FileManager.default.fileExists(atPath: database.draftAttachments.directory.path))
            #expect(cache.allEntries.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: cache.blobsDirectory.appendingPathComponent("blob-1").path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
            #expect(environment.searchHistory.recentQueries.isEmpty)
            #expect(defaults.object(forKey: "savedSearch.icons") == nil)
            #expect(environment.settings.mailboxMode == .labels)
            #expect(!environment.settings.hasManualMailboxModeOverride)
            // General preferences stay.
            #expect(!environment.settings.notificationsEnabled)
        }
    }

    private func signedInKeychain() throws -> InMemoryKeychain {
        let keychain = InMemoryKeychain()
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-1", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        return keychain
    }

    @Test("Sign-out leaves no mail, attachments, temporary files or searches, and the old engine stays dead")
    func signOut() async throws {
        let fixture = try Fixture(keychain: try signedInKeychain())
        fixture.environment.start()
        await fixture.environment.launchCleanupTask?.value
        let engine = try #require(fixture.environment.syncEngine)
        #expect(try fixture.rows() == 2)

        await fixture.environment.signOut()

        try fixture.expectErased()
        // A maintenance task that was running on still holds the engine.
        await #expect(throws: CancellationError.self) { try await engine.syncNow() }
        _ = try? await engine.draftSync.saveLocalDraft(LocalDraftRecord(accountId: "acc-1", clientId: "late"))
        #expect(try fixture.rows() == 0)
    }

    @Test("A launch without credentials removes what a cut-short or earlier sign-out left")
    func launchAfterInterruptedSignOut() async throws {
        let fixture = try Fixture(keychain: InMemoryKeychain())

        fixture.environment.start()
        await fixture.environment.launchCleanupTask?.value

        try fixture.expectErased()
    }

    @Test("A Keychain that can't be read deletes nothing")
    func lockedKeychain() async throws {
        let fixture = try Fixture(keychain: LockedKeychain())

        fixture.environment.start()
        await fixture.environment.launchCleanupTask?.value

        #expect(!fixture.environment.isAuthenticated)
        #expect(try fixture.rows() == 2)
        #expect(fixture.cache.allEntries.count == 1)
    }

    @Test("A signed-in launch removes only the mail another account left")
    func otherAccountLeftBehind() async throws {
        let fixture = try Fixture(keychain: try signedInKeychain())
        try fixture.seed("acc-old")

        fixture.environment.start()
        await fixture.environment.launchCleanupTask?.value

        #expect(try fixture.rows("acc-old") == 0)
        #expect(try fixture.rows("acc-1") == 2)
        await fixture.environment.signOut()
    }

    @Test("A Keychain locked at launch, readable later, restores the session with its drafts")
    func keychainReadableLater() async throws {
        let keychain = SwitchableKeychain()
        for (key, value) in [
            (AppEnvironment.CredentialKey.apiToken, "tok"), (AppEnvironment.CredentialKey.accountId, "acc-1"),
            (AppEnvironment.CredentialKey.sessionURL, "http://127.0.0.1:1/.well-known/jmap"),
        ] {
            try keychain.setString(value, forKey: key)
        }
        keychain.faults.withLock { $0.isLocked = true }
        let fixture = try Fixture(keychain: keychain)

        fixture.environment.start()
        #expect(fixture.environment.isAwaitingKeychain)
        #expect(!fixture.environment.isAuthenticated)

        keychain.faults.withLock { $0.isLocked = false }
        fixture.environment.handleScenePhaseChange(.active)
        await fixture.environment.launchCleanupTask?.value

        #expect(!fixture.environment.isAwaitingKeychain)
        #expect(fixture.environment.isAuthenticated)
        #expect(try fixture.rows("acc-1") == 2)
        #expect(fixture.cache.allEntries.count == 1)
        await fixture.environment.signOut()
    }

    @Test("Nothing is erased at launch until protected data is available")
    func erasingWaitsForProtectedData() async throws {
        let isAvailable = Mutex(false)
        let fixture = try Fixture(keychain: InMemoryKeychain()) { isAvailable.withLock { $0 } }

        fixture.environment.start()
        await fixture.environment.launchCleanupTask?.value
        #expect(fixture.environment.isAwaitingKeychain)
        #expect(try fixture.rows() == 2)

        isAvailable.withLock { $0 = true }
        fixture.environment.resumeLaunchWork()
        await fixture.environment.launchCleanupTask?.value

        #expect(!fixture.environment.isAwaitingKeychain)
        try fixture.expectErased()
    }

    @Test("A signed-in launch waits for protected data before removing another account's mail")
    func cleanupWaitsForProtectedData() async throws {
        let isAvailable = Mutex(false)
        let fixture = try Fixture(keychain: try signedInKeychain()) { isAvailable.withLock { $0 } }
        try fixture.seed("acc-old")

        fixture.environment.start()
        await fixture.environment.launchCleanupTask?.value
        #expect(fixture.environment.isAuthenticated)
        #expect(try fixture.rows("acc-old") == 2)

        isAvailable.withLock { $0 = true }
        fixture.environment.resumeLaunchWork()
        await fixture.environment.launchCleanupTask?.value

        #expect(try fixture.rows("acc-old") == 0)
        await fixture.environment.signOut()
    }

    @Test("An ordinary launch cleans nothing; a cut-short cleanup is finished")
    func cleanupPending() async throws {
        let fixture = try Fixture(keychain: try signedInKeychain())
        fixture.environment.start()
        #expect(fixture.environment.launchCleanupTask == nil)
        #expect(fixture.cache.allEntries.count == 1)

        // The rows went, then the app was killed: none are left to find, but the files are.
        let later = try Fixture(keychain: try signedInKeychain())
        later.environment.settings.isAccountCleanupPending = true
        later.environment.start()
        await later.environment.launchCleanupTask?.value

        #expect(later.cache.allEntries.isEmpty)
        #expect(!later.environment.settings.isAccountCleanupPending)
        #expect(try later.rows("acc-1") == 2)
        await fixture.environment.signOut()
        await later.environment.signOut()
    }

    @Test("Signing in keeps what that account never signed out of, and asks before losing another's")
    func signInKeepsUnsentWork() async throws {
        let worker = FakeWorker()
        let fixture = try Fixture(keychain: InMemoryKeychain(), jmapURLSession: PushTestURLProtocol.makeSession())
        try await fixture.database.writer.write { db in
            try PendingMutationRecord(
                accountId: "acc-old", id: "send-1", mutationType: MutationType.submitEmail.rawValue, targetId: "draft-1", payloadJson: "{}"
            ).insert(db)
        }

        await #expect(throws: AppAuthError.self) {
            try await fixture.environment.connect(apiToken: "tok", customSessionURL: worker.sessionURL)
        }
        #expect(!fixture.environment.isAuthenticated)
        #expect(fixture.environment.authErrorMessage == nil)
        #expect(try fixture.rows() == 2)

        try await fixture.database.writer.write { db in try db.execute(sql: "DELETE FROM pending_mutations") }
        try await fixture.environment.connect(apiToken: "tok", customSessionURL: worker.sessionURL)

        #expect(try fixture.rows("acc-1") == 2)
        #expect(fixture.cache.allEntries.count == 1)
        await fixture.environment.signOut()
    }

    @Test("A Keychain that refuses to delete still ends signed out", arguments: [false, true])
    func keychainRefusesDeletes(alsoRefusesWrites: Bool) async throws {
        let keychain = SwitchableKeychain()
        for (key, value) in [
            (AppEnvironment.CredentialKey.apiToken, "tok"), (AppEnvironment.CredentialKey.accountId, "acc-1"),
            (AppEnvironment.CredentialKey.sessionURL, "http://127.0.0.1:1/.well-known/jmap"),
        ] {
            try keychain.setString(value, forKey: key)
        }
        let fixture = try Fixture(keychain: keychain)
        fixture.environment.start()
        keychain.faults.withLock {
            $0.refusesDeletes = true
            $0.refusesWrites = alsoRefusesWrites
        }

        await fixture.environment.signOut()

        try fixture.expectErased()
        // With the token still there, a launch must not sign back in with it.
        #expect((fixture.environment.authErrorMessage != nil) == alsoRefusesWrites)
        #expect(fixture.environment.settings.isSignOutPending == alsoRefusesWrites)
        let relaunched = AppEnvironment(
            database: fixture.database, keychain: keychain, attachmentCache: fixture.cache,
            settings: AppSettings(defaults: fixture.defaults)
        )
        relaunched.searchHistory = SearchHistoryStore(defaults: fixture.defaults)
        relaunched.start()
        await relaunched.launchCleanupTask?.value
        #expect(!relaunched.isAuthenticated)
    }

    /// Signed in, with notifications on and pushes going to `worker`.
    private func pushFixture(
        _ worker: FakeWorker, keychain: any KeychainStoring
    ) throws -> (Fixture, PushAndBackgroundCoordinator) {
        let session = PushTestURLProtocol.makeSession()
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-1", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString(worker.sessionURL.absoluteString, forKey: AppEnvironment.CredentialKey.sessionURL)
        let coordinator = PushAndBackgroundCoordinator(
            registerForRemoteNotifications: {},
            unregisterForRemoteNotifications: {},
            authorizationStatusProvider: { _ in .authorized }
        )
        let fixture = try Fixture(keychain: keychain, jmapURLSession: session, pushCoordinator: coordinator)
        fixture.environment.settings.notificationsEnabled = true
        fixture.environment.settings.imageProxyEnabled = false
        fixture.environment.settings.workerBaseURLString = "https://\(worker.host)"
        coordinator.configure(environment: fixture.environment)
        coordinator.setSubscriptionManager(PushSubscriptionManager(
            keychain: keychain,
            urlSession: session,
            authProvider: DevBypassWorkerAuthProvider(bypassSecret: "secret"),
            configuration: PushSubscriptionManagerConfiguration(
                verificationPollMaxAttempts: 100, verificationPollInterval: .milliseconds(100)
            )
        ))
        fixture.environment.start()
        return (fixture, coordinator)
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test(
        "A registration under way at sign-out is cut short and leaves no channel on the Worker",
        arguments: ["/push/register", "/push/verification/"]
    )
    func signOutDuringRegistration(path: String) async throws {
        let worker = FakeWorker()
        let (fixture, coordinator) = try pushFixture(worker, keychain: InMemoryKeychain())
        worker.state.withLock { $0.holdAt = path }
        coordinator.didRegisterForRemoteNotifications(deviceTokenHex: String(repeating: "a1", count: 32))
        try await wait { worker.state.withLock { $0.isHolding } }

        let started = ContinuousClock.now
        let signOut = Task { await fixture.environment.signOut() }
        try await Task.sleep(for: .milliseconds(200))
        worker.release.signal()
        await signOut.value

        // Well short of the 10 s the polling would take to give up.
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(worker.state.withLock { $0.registrations } == 1)
        #expect(worker.state.withLock { $0.channels }.isEmpty)
    }

    @Test("A device token arriving late in a sign-out, after unregistering, registers nothing")
    func tokenDuringSignOut() async throws {
        let worker = FakeWorker()
        let keychain = SwitchableKeychain()
        let (fixture, coordinator) = try pushFixture(worker, keychain: keychain)
        keychain.faults.withLock {
            $0.beforeDeleteAll = {
                // Sign-out wipes the Keychain on the main actor.
                MainActor.assumeIsolated {
                    coordinator.didRegisterForRemoteNotifications(deviceTokenHex: String(repeating: "b2", count: 32))
                }
            }
        }

        await fixture.environment.signOut()
        try await Task.sleep(for: .milliseconds(300))

        #expect(worker.state.withLock { $0.registrations } == 0)
        #expect(try keychain.string(forKey: PushKeychainKey.apnsDeviceToken) == nil)
    }
}
