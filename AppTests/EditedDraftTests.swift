import Storage
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import Fastermail

/// Each upload of a draft replaces its email, usually by one in a thread of its own.
@MainActor
@Suite("The page a draft was opened from, after editing it")
struct EditedDraftTests {
    private struct Page: View {
        @Environment(AppRouter.self) private var router
        var body: some View { ThreadDetailView(threadId: router.selectedThreadID) }
    }

    private let environment: AppEnvironment
    private var router: AppRouter { environment.router }

    init() throws {
        let name = "edited-draft-\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        settings.notificationsEnabled = false
        let keychain = InMemoryKeychain()
        try keychain.setString("tok", forKey: CredentialKey.apiToken)
        try keychain.setString("acc", forKey: CredentialKey.accountId)
        // Nothing listens here.
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: CredentialKey.sessionURL)
        environment = AppEnvironment(
            database: try .openInMemory(), keychain: keychain,
            attachmentCache: try AttachmentDiskCache(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(name)
            ),
            settings: settings, router: AppRouter()
        )
        environment.start()
    }

    private func store(_ id: String, thread: String) throws {
        try environment.database.writer.write { db in
            try MailboxRecord(accountId: "acc", id: "drafts", name: "Drafts", role: "drafts").upsert(db)
            try EmailRecord(
                accountId: "acc", id: id, threadId: thread, receivedAt: 1_750_000_000, subject: "Plans",
                keywordsJson: #"{"$draft":true,"$seen":true}"#, bodyFetched: true, textBody: "Text"
            ).upsert(in: db)
        }
    }

    private func execute(_ sql: String) throws {
        try environment.database.writer.write { try $0.execute(sql: sql) }
    }

    private func find<View: UIView>(_ type: View.Type, in view: UIView) -> View? {
        (view as? View) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// Opens the draft's thread, and the draft from there; returns the window and the local draft's ID.
    private func edit() async throws -> (UIWindow, String) {
        try store("old", thread: "t-old")
        router.selectedDestination = .mailbox(id: "drafts")
        router.openThreadFromList("t-old")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { Page() }
            .environment(\.scenePhase, .active).environment(environment).environment(router))
        window.isHidden = false
        try await waitUntil("opened") {
            if router.composeContext != nil { return true }
            _ = try? await find(WKWebView.self, in: window)?.evaluateJavaScript(
                "document.querySelector('a[href*=\"edit-draft\"]').click()", in: nil, contentWorld: .defaultClient
            )
            return false
        }
        guard case .editDraft(let localId?, "old") = router.composeContext?.mode else {
            Issue.record("Not opened as a draft")
            throw CancellationError()
        }
        try await environment.database.writer.write { db in
            try LocalDraftRecord(accountId: "acc", clientId: localId, serverEmailId: "old", subject: "Plans").insert(db)
        }
        return (window, localId)
    }

    @Test("Saved, it shows the new copy once that is stored, as opened from the same list", arguments: [false, true])
    func saved(closesBeforeUpload: Bool) async throws {
        let (window, _) = try await edit()
        defer { window.isHidden = true }
        if closesBeforeUpload { router.composeContext = nil }
        try execute("UPDATE local_drafts SET serverEmailId = 'new'")
        try execute("DELETE FROM emails WHERE id = 'old'")
        if !closesBeforeUpload { router.composeContext = nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(router.selectedThreadID == "t-old")

        try store("new", thread: "t-new")
        try await waitUntil("followed") { router.selectedThreadID == "t-new" }
        #expect(router.threadSourceDestination == .mailbox(id: "drafts"))
    }

    @Test("Sent or discarded, it closes")
    func finished() async throws {
        let (window, _) = try await edit()
        defer { window.isHidden = true }
        router.composeContext = nil
        try execute("DELETE FROM local_drafts")
        try execute("DELETE FROM emails WHERE id = 'old'")
        try await waitUntil("closed") { router.selectedThreadID == nil }
    }

    @Test("In a conversation with other mail, the page stays what it was")
    func partOfConversation() async throws {
        try await environment.database.writer.write { db in
            try EmailRecord(
                accountId: "acc", id: "received", threadId: "t-old", receivedAt: 1, subject: "Plans", keywordsJson: #"{"$seen":true}"#,
                bodyFetched: true, textBody: "Text"
            ).upsert(in: db)
        }
        let (window, _) = try await edit()
        defer { window.isHidden = true }
        router.composeContext = nil
        try execute("UPDATE local_drafts SET serverEmailId = 'new'")
        try execute("DELETE FROM emails")
        try store("new", thread: "t-new")
        try await Task.sleep(for: .milliseconds(500))
        #expect(router.selectedThreadID == "t-old")
    }

    @Test("Another thread opened meanwhile stays open")
    func elsewhere() async throws {
        let (window, _) = try await edit()
        defer { window.isHidden = true }
        router.composeContext = nil
        try execute("UPDATE local_drafts SET serverEmailId = 'new'")
        try execute("DELETE FROM emails WHERE id = 'old'")
        try store("other", thread: "t-other")
        router.selectedThreadID = "t-other"
        try store("new", thread: "t-new")
        try await Task.sleep(for: .milliseconds(500))
        #expect(router.selectedThreadID == "t-other")
    }

    @Test("What has become of it")
    func fates() async throws {
        let draft = EditedDraft(clientId: "d", emailId: "old")
        func fate() throws -> EditedDraft.Fate {
            try environment.database.reader.read { try draft.fate(accountId: "acc", in: $0) }
        }
        #expect(try fate() == .finished)
        try await environment.database.writer.write { db in
            try LocalDraftRecord(accountId: "acc", clientId: "d", serverEmailId: "old").insert(db)
        }
        #expect(try fate() == .deletedElsewhere)
        try execute("UPDATE local_drafts SET serverEmailId = 'new'")
        #expect(try fate() == .awaited)
        try store("new", thread: "t-new")
        #expect(try fate() == .stored(threadId: "t-new"))
    }
}
