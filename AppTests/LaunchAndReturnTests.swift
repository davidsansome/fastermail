import Foundation
import GRDB
import Storage
import SyncEngine
import Testing
import UserNotifications
@testable import Fastermail

@MainActor
@Suite("Launching and returning do each thing once")
struct LaunchAndReturnTests {
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
        let suiteName = "launch-\(UUID().uuidString)"
        let database: AppGroupDatabase
        let environment: AppEnvironment

        /// Signed in, with a server that can't be reached.
        @MainActor
        init(pushCoordinator: PushAndBackgroundCoordinator? = nil) throws {
            database = try AppGroupDatabase.openMainApp(at: directory.appendingPathComponent("mail.sqlite"))
            let keychain = InMemoryKeychain()
            try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
            try keychain.setString("acc-1", forKey: AppEnvironment.CredentialKey.accountId)
            try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
            let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
            settings.workerBaseURLString = ""
            environment = AppEnvironment(
                database: database,
                keychain: keychain,
                attachmentCache: try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache")),
                settings: settings,
                pushCoordinator: pushCoordinator,
                writeBadge: { _ in }
            )
        }

        deinit {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<500 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try condition())
    }

    @Test("A launch with a stored account checks the push registration once")
    func pushIsCheckedOnce() async throws {
        var registrations = 0
        var statusReads = 0
        let coordinator = PushAndBackgroundCoordinator(
            registerForRemoteNotifications: { registrations += 1 },
            unregisterForRemoteNotifications: {},
            authorizationStatusProvider: { _ in
                statusReads += 1
                return .authorized
            }
        )
        let fixture = try Fixture(pushCoordinator: coordinator)
        coordinator.configure(environment: fixture.environment)

        fixture.environment.start()
        #expect(fixture.environment.isAuthenticated)
        try await waitUntil { statusReads == 1 }
        // What the app's scene does on seeing the account become active.
        await coordinator.bootstrapPushOnAuthenticatedLaunch()
        try await Task.sleep(for: .milliseconds(50))
        #expect(registrations == 1)
        await fixture.environment.signOut()
    }

    @Test("Mail the extension stored while the app was away is read on return, with no server and no word from the extension")
    func extensionMailShowsOnReturn() async throws {
        let fixture = try Fixture()
        let environment = fixture.environment
        environment.start()
        var shown: [String] = []
        let following = Task {
            await follow(fixture.database.reader) { db in
                try String.fetchAll(db, sql: "SELECT id FROM emails")
            } onChange: { shown = $0 }
        }
        defer { following.cancel() }

        environment.handleScenePhaseChange(.background)
        // The database closes at the end of the wind-down.
        try await waitUntil {
            (try? fixture.database.writer.write { try $0.execute(sql: "DELETE FROM emails") }) == nil
        }
        let other = try AppGroupDatabase.openMainApp(at: fixture.directory.appendingPathComponent("mail.sqlite"))
        try await other.writer.write { db in
            try EmailRecord(accountId: "acc-1", id: "em-pushed", threadId: "th-1", receivedAt: 1, subject: "Pushed").insert(db)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(shown.isEmpty)

        environment.handleScenePhaseChange(.inactive)
        environment.handleScenePhaseChange(.active)
        try await waitUntil { shown == ["em-pushed"] }
        try other.close()
        await environment.signOut()
    }
}
