import Foundation
import Testing
@testable import Fastermail
import Storage

@Suite("AppShell Core Tests")
struct AppShellCoreTests {
    @Test("mailto URL parsing extracts to, cc, bcc, subject, and body")
    @MainActor
    func mailtoURLParsing() throws {
        let router = AppRouter()
        let url = try #require(
            URL(string: "mailto:alice@example.com,bob@example.com?cc=carol@example.com&bcc=dave@example.com&subject=Hello%20World&body=Line%201%0ALine%202")
        )

        let handled = router.handleURL(url)
        #expect(handled == true)

        let compose = try #require(router.composeContext)
        #expect(compose.mode == .mailto)
        #expect(compose.to == ["alice@example.com", "bob@example.com"])
        #expect(compose.cc == ["carol@example.com"])
        #expect(compose.bcc == ["dave@example.com"])
        #expect(compose.subject == "Hello World")
        #expect(compose.body == "Line 1\nLine 2")
    }

    @Test("mailto URL deduplicates recipients across path and query")
    @MainActor
    func mailtoDeduplicatesRecipients() throws {
        let router = AppRouter()
        let url = try #require(
            URL(string: "mailto:Alice@example.com?to=alice@example.com,eve@example.com")
        )

        #expect(router.handleURL(url) == true)
        let compose = try #require(router.composeContext)
        #expect(compose.to == ["Alice@example.com", "eve@example.com"])
    }

    @Test("Non-mailto URLs are ignored by handleURL")
    @MainActor
    func ignoresNonMailtoURL() throws {
        let router = AppRouter()
        let url = try #require(URL(string: "https://example.com/inbox"))

        #expect(router.handleURL(url) == false)
        #expect(router.composeContext == nil)
    }

    @Test("LaunchConfiguration parses debug launch arguments accurately")
    func launchConfigurationParsing() {
        let args = [
            "Fastermail",
            "-jmapSessionURL", "http://127.0.0.1:43210/.well-known/jmap",
            "-apiToken", "fake-dev-token",
            "-imageProxyBaseURL", "http://127.0.0.1:43210/proxy",
            "-deviceProxyKey", "secret-key",
            "-rollingWindowDays", "180",
            "-resetLocalCache",
            "-disableAnimations", "true",
        ]

        let config = LaunchConfiguration.parse(arguments: args)
        #expect(config.jmapSessionURL?.absoluteString == "http://127.0.0.1:43210/.well-known/jmap")
        #expect(config.apiToken == "fake-dev-token")
        #expect(config.imageProxyBaseURL?.absoluteString == "http://127.0.0.1:43210/proxy")
        #expect(config.deviceProxyKey == "secret-key")
        #expect(config.rollingWindowDays == 180)
        #expect(config.resetLocalCache == true)
        #expect(config.disableAnimations == true)
    }

    @Test("AppSettings clamps undoSendDelaySeconds and persists preferences")
    @MainActor
    func appSettingsClampingAndPersistence() throws {
        let suiteName = "com.davidsansome.fastermail.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.undoSendDelaySeconds == 10)
        #expect(settings.attachmentCacheLimitMB == 500)
        #expect(settings.mailboxMode == .labels)

        settings.undoSendDelaySeconds = 2
        #expect(settings.undoSendDelaySeconds == 5)

        settings.undoSendDelaySeconds = 99
        #expect(settings.undoSendDelaySeconds == 20)

        settings.mailboxMode = .folders
        settings.leadingSwipeAction = .togglePin
        settings.trailingSwipeAction = .delete
        settings.trackerBlockingEnabled = false

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.undoSendDelaySeconds == 20)
        #expect(reloaded.mailboxMode == .folders)
        #expect(reloaded.leadingSwipeAction == .togglePin)
        #expect(reloaded.trailingSwipeAction == .delete)
        #expect(reloaded.trackerBlockingEnabled == false)
    }
}
