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

    @Test("mailto URL sanitizes control chars, supports quoted commas, caps lengths, and protects active drafts")
    @MainActor
    func mailtoSanitizationAndDraftProtection() throws {
        let router = AppRouter()

        // 1. Quote-aware splitting + CR/LF header injection rejection + duplicate key protection
        let complexURL = try #require(
            URL(string: "mailto:%22Doe,%20Jane%22%20%3Cjane@example.com%3E,a@b.com%0D%0ABcc:evil@x.com,bob@example.com?subject=First%0D%0ASubject&subject=Second&body=Line1%00%0D%0ALine2&body=Ignored")
        )
        #expect(router.handleURL(complexURL, isAuthenticated: true) == true)

        let compose = try #require(router.composeContext)
        #expect(compose.to == ["\"Doe, Jane\" <jane@example.com>", "bob@example.com"])
        #expect(!compose.to.contains(where: { $0.contains("evil@x.com") }))
        #expect(compose.subject == "FirstSubject")
        #expect(compose.body == "Line1\nLine2")

        // 2. Active compose sheet is NEVER clobbered by a new mailto URL
        let secondURL = try #require(URL(string: "mailto:carol@example.com?subject=Second"))
        #expect(router.handleURL(secondURL, isAuthenticated: true) == true)
        #expect(router.composeContext?.id == compose.id)
        #expect(router.pendingMailtoContext?.to == ["carol@example.com"])

        // 3. Unauthenticated mailto is queued rather than presented immediately
        let unauthRouter = AppRouter()
        #expect(unauthRouter.handleURL(secondURL, isAuthenticated: false) == true)
        #expect(unauthRouter.composeContext == nil)
        #expect(unauthRouter.pendingMailtoContext?.to == ["carol@example.com"])

        unauthRouter.promotePendingMailtoIfPossible(isAuthenticated: true)
        #expect(unauthRouter.composeContext?.to == ["carol@example.com"])
        #expect(unauthRouter.pendingMailtoContext == nil)
    }

    @Test("AppSettings enforces HTTPS workerBaseURL, keeps deviceProxyKey out of UserDefaults, aligns cache cap, and preserves mailboxMode override")
    @MainActor
    func appSettingsSecurityAndConsistency() throws {
        let suiteName = "com.davidsansome.fastermail.tests.sec.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy plaintext secret in UserDefaults -> must be purged on init
        defaults.set("legacy-plaintext-secret", forKey: AppSettings.Keys.deviceProxyKey)

        let settings = AppSettings(defaults: defaults)
        #expect(settings.deviceProxyKey.isEmpty)
        #expect(defaults.object(forKey: AppSettings.Keys.deviceProxyKey) == nil)

        settings.deviceProxyKey = "in-memory-secret-only"
        #expect(settings.deviceProxyKey == "in-memory-secret-only")
        #expect(defaults.object(forKey: AppSettings.Keys.deviceProxyKey) == nil)

        // Worker URL validation
        settings.workerBaseURLString = "  https://push.fastermail.app  "
        #expect(settings.workerBaseURL?.absoluteString == "https://push.fastermail.app")

        settings.workerBaseURLString = "http://push.fastermail.app"
        #expect(settings.workerBaseURL == nil)

        settings.workerBaseURLString = "https://user:pass@push.fastermail.app"
        #expect(settings.workerBaseURL == nil)

        settings.workerBaseURLString = "https://push.fastermail.app?foo=bar"
        #expect(settings.workerBaseURL == nil)

        settings.workerBaseURLString = "https://push.fastermail.app#frag"
        #expect(settings.workerBaseURL == nil)

        #if DEBUG
        settings.workerBaseURLString = "http://127.0.0.1:8787"
        #expect(settings.workerBaseURL?.absoluteString == "http://127.0.0.1:8787")
        #endif

        // Attachment cache cap range aligned to 50...2048 MB
        settings.attachmentCacheLimitMB = 5000
        #expect(settings.attachmentCacheLimitMB == 2048)
        settings.attachmentCacheLimitMB = 10
        #expect(settings.attachmentCacheLimitMB == 50)

        // Detected mailboxMode applies when not manually overridden, but never overwrites user override
        settings.applyDetectedMailboxMode(.folders)
        #expect(settings.mailboxMode == .folders)
        #expect(settings.hasManualMailboxModeOverride == false)

        settings.mailboxMode = .labels
        #expect(settings.hasManualMailboxModeOverride == true)

        settings.applyDetectedMailboxMode(.folders)
        #expect(settings.mailboxMode == .labels)
    }
}
