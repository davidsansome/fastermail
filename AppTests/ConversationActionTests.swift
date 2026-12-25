import Foundation
import GRDB
import JMAPClient
import Storage
import SwiftUI
import SyncEngine
import Testing
import UIKit
@testable import Fastermail

@Suite("Conversation actions")
@MainActor
struct ConversationActionTests {
    private let router = AppRouter()
    private let database: AppGroupDatabase
    private let engine: SyncEngine

    init() throws {
        database = try AppGroupDatabase.openInMemory()
        // Nothing listens here, so the background send fails and leaves the change queued.
        engine = SyncEngine(
            accountId: "acc",
            client: JMAPClient(sessionURL: URL(string: "http://127.0.0.1:1/session")!, bearerToken: "test-token"),
            database: database
        )
        try database.writer.write { db in
            for role in ["inbox", "archive", "sent", "drafts", "scheduled", "trash", "junk"] {
                try MailboxRecord(accountId: "acc", id: role, name: role, role: role).insert(db)
            }
            try MailboxRecord(accountId: "acc", id: "work", name: "Work").insert(db)
            try MailboxRecord(accountId: "acc", id: "travel", name: "Travel").insert(db)
        }
    }

    private func store(
        _ id: String, thread: String = "t", receivedAt: Double = 1, keywords: [String] = [], in mailboxIds: String...
    ) throws {
        try store(id, thread: thread, receivedAt: receivedAt, keywords: keywords, in: mailboxIds)
    }

    private func store(
        _ id: String, thread: String, receivedAt: Double = 1, keywords: [String] = [], in mailboxIds: [String]
    ) throws {
        func json(_ keys: [String]) -> String {
            "{" + keys.map { "\"\($0)\":true" }.joined(separator: ",") + "}"
        }
        try database.writer.write {
            try EmailRecord(
                accountId: "acc", id: id, threadId: thread, receivedAt: receivedAt,
                keywordsJson: json(keywords), mailboxIdsJson: json(mailboxIds)
            ).upsert(in: $0, syncMailboxIndex: true)
        }
    }

    private func email(_ id: String) throws -> EmailRecord {
        try #require(try database.reader.read { try EmailRecord.fetchOne(accountId: "acc", id: id, in: $0) })
    }

    private func mailboxIds(_ id: String) throws -> Set<String> {
        try email(id).parsedMailboxIds
    }

    private func mutationCount() throws -> Int {
        try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_mutations") ?? 0 }
    }

    private func open(_ threadId: String = "t", from destination: SidebarDestination?) {
        router.selectedDestination = destination
        router.openThreadFromList(threadId)
    }

    /// What the "e" key and the toolbar's button do.
    @discardableResult
    private func archiveOpenThread(closes: Bool = true) async -> Bool {
        await router.archiveOpenThread(engine: engine, closesOpenThread: closes)?.value ?? false
    }

    private func undo() async throws {
        let mutations = try mutationCount()
        let undo = try #require(router.activeUndoBanner?.onUndo)
        undo()
        try await waitUntil { try mutationCount() > mutations }
        // It makes a change for each group of messages, one after another.
        var recorded = 0
        while try mutationCount() != recorded {
            recorded = try mutationCount()
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test("Archiving the open conversation closes it, and Undo restores every label")
    func archiveAndUndo() async throws {
        try store("only-inbox", in: "inbox")
        try store("labelled", in: "inbox", "work")
        try store("reply", in: "sent")
        open(from: .mailbox(id: "inbox"))

        #expect(await archiveOpenThread())

        #expect(router.selectedThreadID == nil)
        #expect(router.activeUndoBanner?.message == "Archived conversation")
        #expect(try mailboxIds("only-inbox") == ["archive"])
        #expect(try mailboxIds("labelled") == ["work"])
        #expect(try mailboxIds("reply") == ["sent"])

        try await undo()

        #expect(try mailboxIds("only-inbox") == ["inbox"])
        #expect(try mailboxIds("labelled") == ["inbox", "work"])
        #expect(try mailboxIds("reply") == ["sent"])
        #expect(router.selectedThreadID == nil)
    }

    @discardableResult
    private func moveToTrash(_ emailIds: String...) async -> Bool {
        await router.performMove(
            "move to Trash", banner: "Moved to Trash", systemImage: "trash", engine: engine,
            emailIds: { emailIds }, write: { try await $0.moveToTrash(emailIds: $1) }
        )
    }

    @Test("Undo keeps labels added and removed since")
    func undoAfterLabelChange() async throws {
        try store("e", in: "inbox", "work")
        try store("moved", in: "inbox")
        open(from: .mailbox(id: "inbox"))
        #expect(await archiveOpenThread(closes: false))

        _ = try await engine.outbox.addLabel(emailIds: ["e", "moved"], mailboxId: "travel")
        _ = try await engine.outbox.removeLabel(emailIds: ["e"], mailboxId: "work")
        try await undo()

        #expect(try mailboxIds("e") == ["inbox", "travel"])
        #expect(try mailboxIds("moved") == ["inbox", "travel"])
    }

    @Test("Undo of a second action on the same mail goes back to after the first")
    func undoSecondAction() async throws {
        try store("only-inbox", in: "inbox")
        try store("labelled", in: "inbox", "work")
        open(from: .mailbox(id: "inbox"))
        #expect(await archiveOpenThread(closes: false))
        #expect(await moveToTrash("only-inbox", "labelled"))
        #expect(try mailboxIds("labelled") == ["trash"])

        _ = try await engine.outbox.addLabel(emailIds: ["labelled"], mailboxId: "travel")
        try await undo()

        #expect(try mailboxIds("only-inbox") == ["archive"])
        #expect(try mailboxIds("labelled") == ["work", "travel"])
    }

    @Test("Undo leaves out mail deleted since, and finds a draft that got its server id")
    func undoAfterDeletion() async throws {
        try store("deleted", in: "inbox")
        try store("kept", in: "inbox")
        try store("c-draft", keywords: ["$draft"], in: "drafts")
        #expect(await moveToTrash("deleted", "kept", "c-draft"))

        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM emails WHERE id IN ('deleted', 'c-draft')")
            try IDMappingRecord(accountId: "acc", entityType: "Email", clientId: "c-draft", serverId: "draft").insert(db)
        }
        try store("draft", keywords: ["$draft"], in: "trash")
        let before = try await database.reader.read { try PendingMutationRecord.fetchAll($0).map(\.id) }
        try await undo()
        for _ in 0..<200 where try mailboxIds("kept") != ["inbox"] || mailboxIds("draft") != ["drafts"] {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(try mailboxIds("kept") == ["inbox"])
        #expect(try mailboxIds("draft") == ["drafts"])
        let undone = try await database.reader.read { try PendingMutationRecord.fetchAll($0) }
            .filter { !before.contains($0.id) }
            .compactMap { StorageJSON.decode(EmailPatchPayload.self, from: $0.payloadJson) }
            .flatMap(\.emailIds)
        #expect(!undone.contains("deleted"))
    }

    @Test("Undo of a spam report puts back the keywords it changed, and only those")
    func undoSpamReport() async throws {
        try store("trusted", keywords: ["$notjunk"], in: "inbox")
        await router.performMove(
            "report as spam", banner: "Reported as spam", systemImage: "octagon", engine: engine,
            emailIds: { ["trusted"] }, write: { try await $0.reportSpam(emailIds: $1) }
        )
        #expect(try email("trusted").parsedKeywords["$junk"] == true)

        _ = try await engine.outbox.setPinned(emailIds: ["trusted"], isPinned: true)
        try await undo()

        let email = try email("trusted")
        #expect(email.parsedMailboxIds == ["inbox"])
        #expect(email.parsedKeywords["$junk"] != true)
        #expect(email.parsedKeywords["$notjunk"] == true)
        #expect(email.isPinned)
    }

    @Test("Only what covers the view's own window stops the keys", arguments: [
        UIModalPresentationStyle.pageSheet, .popover,
    ])
    func coveredWindow(style: UIModalPresentationStyle) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func window(showing anchor: WindowAnchor) -> UIWindow {
            let window = UIWindow(windowScene: scene)
            let content = UIHostingController(rootView: Color.clear.background(anchor.view))
            window.rootViewController = UINavigationController(rootViewController: content)
            window.isHidden = false
            window.layoutIfNeeded()
            return window
        }
        let mine = WindowAnchor(), other = WindowAnchor()
        let windows = [window(showing: mine), window(showing: other)]
        defer { windows.forEach { $0.isHidden = true } }

        // From a view further down, as the app's sheets are.
        let presenter = try #require(windows[1].rootViewController?.children.first)
        let sheet = UIViewController()
        sheet.modalPresentationStyle = style
        sheet.popoverPresentationController?.sourceView = presenter.view
        presenter.present(sheet, animated: false)
        for _ in 0..<200 where !other.isWindowCovered {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(other.isWindowCovered)
        #expect(mine.isWindowCovered == false)
    }

    @Test("Beside the list the conversation stays open, and a second key press leaves the Undo")
    func archiveBesideList() async throws {
        try store("e", in: "inbox")
        open(from: .mailbox(id: "inbox"))

        #expect(await archiveOpenThread(closes: false))
        #expect(router.selectedThreadID == "t")
        let banner = router.activeUndoBanner?.id
        let mutations = try mutationCount()

        #expect(await archiveOpenThread(closes: false) == false)
        #expect(router.selectedThreadID == "t")
        #expect(router.activeUndoBanner?.id == banner)
        #expect(try mutationCount() == mutations)
    }

    @Test("Pressing the key again before the first is done archives once")
    func repeatedPress() async throws {
        try store("e", in: "inbox")
        open(from: .mailbox(id: "inbox"))

        let first = router.archiveOpenThread(engine: engine, closesOpenThread: false)
        #expect(router.archiveOpenThread(engine: engine, closesOpenThread: false) == nil)

        #expect(await first?.value == true)
        #expect(try mutationCount() == 1)
        #expect(router.archivingThreadId == nil)
    }

    nonisolated static let origins: [SidebarDestination?] = [
        nil, .mailbox(id: "inbox"), .mailbox(id: "work"), .mailbox(id: "archive"), .mailbox(id: "sent"),
        .mailbox(id: "drafts"), .mailbox(id: "trash"), .mailbox(id: "junk"), .mailbox(id: "scheduled"),
        .scheduled, .smartView(.unread), .savedSearch(id: "s"),
    ]

    /// The same messages in two conversations, one of them archived by `archiveThread`.
    @Test("Wherever it was opened from, the open conversation leaves the Inbox and keeps its labels", arguments: origins)
    func archiveOpenedFrom(_ origin: SidebarDestination?) async throws {
        let placements: [[String]] = [
            ["inbox"], ["inbox", "work"], ["work"], ["archive"], ["sent"], ["drafts"], ["inbox", "drafts"],
            ["trash"], ["inbox", "trash"], ["junk"], ["inbox", "junk"], ["scheduled"],
        ]
        for (index, mailboxIds) in placements.enumerated() {
            try store("t\(index)", thread: "t", in: mailboxIds)
            try store("u\(index)", thread: "u", in: mailboxIds)
        }
        _ = try await engine.outbox.archiveThread(threadId: "u")
        open(from: origin)

        #expect(await archiveOpenThread())

        for index in placements.indices {
            #expect(try mailboxIds("t\(index)") == mailboxIds("u\(index)"))
        }
        #expect(try mailboxIds("t0") == ["archive"])
        #expect(try mailboxIds("t1") == ["work"])

        try await undo()
        for (index, before) in placements.enumerated() {
            #expect(try mailboxIds("t\(index)") == Set(before))
        }
    }

    @Test("With nothing in the Inbox there is nothing to archive, wherever it was opened from", arguments: origins)
    func nothingInInbox(openedFrom origin: SidebarDestination?) async throws {
        for (index, mailboxId) in ["work", "archive", "sent", "drafts", "trash", "junk"].enumerated() {
            try store("e\(index)", in: mailboxId)
        }
        open(from: origin)

        #expect(await archiveOpenThread() == false)

        #expect(router.selectedThreadID == "t")
        #expect(router.activeUndoBanner == nil)
        #expect(try mutationCount() == 0)
    }

    @Test("Archiving from a label's list takes the mail out of that label")
    func archiveFromLabelList() async throws {
        try store("e", in: "work")
        try store("both", in: "work", "inbox")
        try store("elsewhere", in: "inbox")
        open(from: .mailbox(id: "work"))

        await router.archive(threadIds: ["t"], from: .mailbox(id: "work"), engine: engine, closesOpenThread: true)

        #expect(router.selectedThreadID == nil)
        #expect(try mailboxIds("e") == ["archive"])
        #expect(try mailboxIds("both") == ["archive", "inbox"])
        #expect(try mailboxIds("elsewhere") == ["inbox"])

        try await undo()
        #expect(try mailboxIds("e") == ["work"])
        #expect(try mailboxIds("both") == ["work", "inbox"])
    }

    @Test("The toolbar's Archive follows the database while the conversation is open")
    func availabilityFollowsDatabase() async throws {
        try store("old", in: "work")
        let loader = ThreadLoader(cache: PreparedThreadCache(byteLimit: 1 << 20))
        defer { loader.close() }
        var isOffered: Bool?
        func expectOffered(_ expected: Bool) async throws {
            for _ in 0..<200 where isOffered != expected {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(isOffered == expected)
        }
        _ = loader.open(accountId: "acc", threadId: "t", showing: nil, reader: database.reader) {
            isOffered = ThreadFacts(emails: $0.content.emails, mailboxes: $0.content.mailboxes).isInInbox
        }
        try await expectOffered(false)

        try store("new", receivedAt: 2, in: "inbox")
        try await expectOffered(true)

        open(from: .mailbox(id: "work"))
        #expect(await archiveOpenThread(closes: false))
        try await expectOffered(false)
        #expect(try mailboxIds("old") == ["work"])
    }

    @Test("Archiving several from the list only closes a conversation that is one of them")
    func severalFromList() async throws {
        for thread in ["t", "u", "v"] {
            try store(thread, thread: thread, in: "inbox")
        }
        open("v", from: .mailbox(id: "inbox"))

        await router.archive(threadIds: ["t", "u"], from: .mailbox(id: "inbox"), engine: engine, closesOpenThread: true)

        #expect(router.activeUndoBanner?.message == "Archived 2 conversations")
        #expect(router.selectedThreadID == "v")
        #expect(try mailboxIds("v") == ["inbox"])
    }

    @Test("With no conversation open there is nothing to archive")
    func noneOpen() {
        #expect(router.archiveOpenThread(engine: engine, closesOpenThread: true) == nil)
    }

    @Test("A failed write says so and leaves the conversation open")
    func failedWrite() async throws {
        try store("e", in: "inbox")
        try await database.writer.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse BEFORE INSERT ON pending_mutations BEGIN SELECT RAISE(ABORT, 'busy'); END
                """)
        }
        open(from: .mailbox(id: "inbox"))

        #expect(await archiveOpenThread() == false)

        #expect(router.selectedThreadID == "t")
        #expect(router.activeUndoBanner?.message == "Couldn't archive the conversation. Please try again.")
        #expect(try mailboxIds("e") == ["inbox"])
    }

    @Test("Unpinning can be undone for just the message that was pinned")
    func pinAndUndo() async throws {
        try store("pinned", keywords: ["$flagged"], in: "inbox")
        try store("other", in: "inbox")

        await router.setPinned(nil, threadId: "t", engine: engine)
        #expect(router.activeUndoBanner?.message == "Conversation unpinned")
        #expect(try email("pinned").isPinned == false)

        try await undo()
        #expect(try email("pinned").isPinned)
        #expect(try email("other").isPinned == false)
    }

    @Test("The reply keys skip the user's own draft")
    func replyTarget() throws {
        try store("old", receivedAt: 1, in: "inbox")
        try store("new", receivedAt: 2, in: "inbox")
        try store("draft", receivedAt: 3, keywords: ["$draft"], in: "drafts")
        try store("only-draft", thread: "u", keywords: ["$draft"], in: "drafts")

        let targets = try database.reader.read { db in
            try ["t", "u"].map {
                try RootNavigationView.latestReplyableEmailId(threadId: $0, accountId: "acc", in: db)
            }
        }
        #expect(targets == ["new", nil])
    }
}
