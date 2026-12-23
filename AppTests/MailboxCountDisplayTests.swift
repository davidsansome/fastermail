import Foundation
import GRDB
import Storage
import SyncEngine
import Testing
@testable import Fastermail

@Suite("Mailbox figures are the server's, the same wherever they show")
@MainActor
struct MailboxCountDisplayTests {
    /// One thread of each stored, of the many the server has.
    private func database() throws -> AppGroupDatabase {
        let database = try AppGroupDatabase.openInMemory()
        try database.writer.write { db in
            try AccountRecord(accountId: "acc-counts").insert(db)
            for (id, role, unread, total, visibility) in [
                ("inbox", "inbox", 12, 40, SidebarVisibility.alwaysShow),
                ("drafts", "drafts", 0, 7, .alwaysShow),
                ("work", nil, 300, 900, .alwaysShow),
                ("unread-only", nil, 1, 5, .hideIfNoUnread),
                ("read", nil, 0, 5, .hideIfNoUnread),
                ("filled", nil, 0, 1, .hideIfEmpty),
            ] as [(String, String?, Int, Int, SidebarVisibility)] {
                try MailboxRecord(
                    accountId: "acc-counts", id: id, name: id, role: role, totalThreads: total, unreadThreads: unread,
                    sidebarVisibility: visibility
                ).insert(db)
            }
            try EmailRecord(
                accountId: "acc-counts", id: "e1", threadId: "t1", receivedAt: 1, subject: "One of many",
                keywordsJson: #"{"$flagged":true}"#,
                mailboxIdsJson: #"{"inbox":true,"work":true,"unread-only":true,"filled":true}"#
            ).upsert(in: db, syncMailboxIndex: true)
            try ThreadSummaryProjector().recompute(accountId: "acc-counts", threadIds: ["t1"], in: db)
        }
        return database
    }

    private func sidebar(_ database: AppGroupDatabase) throws -> SidebarSnapshot {
        try database.reader.read { try SidebarDataLoader.load(accountId: "acc-counts", in: $0) }
    }

    /// A change not yet sent: the stored email now has `keywords` and is in `mailboxes`.
    private func change(keywords: String, mailboxes: [String], in database: AppGroupDatabase) throws {
        try database.writer.write { db in
            let record = PendingMutationRecord(accountId: "acc-counts", mutationType: "emailPatch", payloadJson: "{}")
            try record.insert(db)
            try MailboxCounts.remember(accountId: "acc-counts", mutationId: record.id, emailIds: ["e1"], in: db)
            let ids = mailboxes.map { "\"\($0)\":true" }.joined(separator: ",")
            try db.execute(
                sql: "UPDATE emails SET keywordsJson = ?, mailboxIdsJson = ? WHERE id = 'e1'",
                arguments: [keywords, "{\(ids)}"]
            )
        }
    }

    @Test("A partly stored label shows the server's figures, adjusted by pending changes")
    func sidebarFigures() throws {
        let database = try database()
        var snapshot = try sidebar(database)
        #expect(snapshot.userMailboxTree.first { $0.id == "work" }?.unreadCount == 300)
        #expect(snapshot.systemMailboxes.first { $0.id == "inbox" }?.badgeCount == 12)
        // Drafts not yet known to be all stored.
        #expect(snapshot.systemMailboxes.first { $0.id == "drafts" }?.badgeCount == 7)

        // Marked read and taken out of the label.
        try change(keywords: #"{"$seen":true,"$flagged":true}"#, mailboxes: ["inbox"], in: database)
        snapshot = try sidebar(database)
        #expect(snapshot.userMailboxTree.first { $0.id == "work" }?.unreadCount == 299)
        #expect(snapshot.userMailboxTree.first { $0.id == "work" }?.totalCount == 899)
        #expect(snapshot.systemMailboxes.first { $0.id == "inbox" }?.badgeCount == 11)
    }

    @Test("Labels are hidden by the server's figures, not by what happens to be stored")
    func visibility() throws {
        let database = try database()
        #expect(Set(try sidebar(database).userMailboxTree.map(\.id)) == ["work", "unread-only", "filled"])

        try change(keywords: #"{"$flagged":true}"#, mailboxes: ["inbox", "work"], in: database)
        #expect(Set(try sidebar(database).userMailboxTree.map(\.id)) == ["work"])
    }

    @Test("The sidebar, the list and the app's unread count agree")
    func agreement() async throws {
        let database = try database()
        try change(keywords: #"{"$seen":true,"$flagged":true}"#, mailboxes: ["work"], in: database)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try #require(UserDefaults(suiteName: "counts-\(UUID().uuidString)"))
        let keychain = InMemoryKeychain()
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-counts", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        let environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory),
            settings: AppSettings(defaults: defaults),
            router: AppRouter()
        )
        environment.start()
        environment.refreshLocalMetrics()

        let badge = try sidebar(database).systemMailboxes.first { $0.id == "inbox" }?.badgeCount
        let header = try await database.reader.read { db in
            try ThreadListDataLoader.fetchContent(
                .mailbox(id: "inbox"), accountId: "acc-counts", limit: 50, mayStopAtHistory: true, in: db
            )
        }
        #expect(badge == 11)
        #expect(environment.unreadCount == 11)
        #expect(header.info.totalThreads == 39)
        await environment.signOut()
    }

    @Test("The icon is given the count again on every return, one update at a time")
    func iconBadge() async throws {
        let database = try database()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try #require(UserDefaults(suiteName: "counts-\(UUID().uuidString)"))
        let keychain = InMemoryKeychain()
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-counts", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        let icon = Icon()
        let environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory),
            settings: AppSettings(defaults: defaults),
            router: AppRouter(),
            writeBadge: { await icon.write($0) }
        )
        environment.start()
        environment.refreshLocalMetrics()
        try await icon.wait { $0 == [12] }

        // The same count again, as a notification may have set another meanwhile.
        environment.handleScenePhaseChange(.active)
        try await icon.wait { $0 == [12, 12] }

        // Counts changing while the icon is being written: only the last follows.
        icon.isSlow = true
        try change(keywords: #"{"$seen":true}"#, mailboxes: ["inbox"], in: database)
        environment.refreshLocalMetrics()
        try await icon.wait { $0.count == 3 }
        for unread in [8, 9] {
            try await database.writer.write { db in
                try db.execute(sql: "UPDATE mailboxes SET unreadThreads = ? WHERE id = 'inbox'", arguments: [unread])
            }
            environment.refreshLocalMetrics()
        }
        icon.isSlow = false
        try await icon.wait { $0 == [12, 12, 11, 8] }
        await environment.signOut()
    }

    @MainActor
    private final class Icon {
        private(set) var written: [Int] = []
        var isSlow = false

        func write(_ count: Int) async {
            written.append(count)
            while isSlow {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        func wait(until isDone: ([Int]) -> Bool) async throws {
            for _ in 0..<400 where !isDone(written) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(isDone(written), "\(written)")
        }
    }

    @Test("Smart Views show no figure for mail that is only partly stored, and say what they list")
    func smartViews() async throws {
        let database = try database()
        func figure(_ view: SmartView) throws -> Int? {
            try sidebar(database).smartViews.first { $0.smartView == view }?.count
        }
        func note(_ view: SmartView) async throws -> String? {
            try await database.reader.read { db in
                try ThreadListDataLoader.fetchContent(
                    .smartView(view), accountId: "acc-counts", limit: 50, mayStopAtHistory: true, in: db
                ).info.coverageNote
            }
        }
        for view in SmartView.allCases {
            #expect(try figure(view) == 0)
            #expect(try await note(view) != nil)
        }

        // Pinned mail has all been fetched.
        try await database.writer.write { db in
            try MailboxHistory.extend(
                accountId: "acc-counts", mailboxId: StorageConstants.SmartView.pinned, to: .everything,
                lastEmailId: nil, in: db
            )
        }
        #expect(try figure(.pinned) == 1)
        #expect(try await note(.pinned) == nil)
        #expect(try figure(.unread) == 0)
        #expect(try await note(.unread) != nil)
    }
}
