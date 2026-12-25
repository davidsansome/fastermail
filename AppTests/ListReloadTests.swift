import DesignSystem
import Foundation
import GRDB
import Storage
import SwiftUI
@testable import SyncEngine
import Synchronization
import Testing
import UIKit
@testable import Fastermail

private let inboxId = "mb-inbox"

private func insertThread(_ id: String, account: String = "acc", mailboxes: [String] = [inboxId], in db: Database) throws {
    try EmailRecord(
        accountId: account, id: id, threadId: id, receivedAt: Double(id.dropFirst()) ?? 1, subject: "Subject \(id)",
        mailboxIdsJson: "{\(mailboxes.map { "\"\($0)\":true" }.joined(separator: ","))}"
    ).upsert(in: db, syncMailboxIndex: true)
    try ThreadSummaryProjector().recompute(accountId: account, threadIds: [id], in: db)
}

private func seedMailboxes(account: String = "acc", in db: Database) throws {
    for (id, name, role) in [(inboxId, "Inbox", "inbox"), ("mb-archive", "Archive", "archive"), ("mb-label", "Work", nil)] {
        try db.execute(
            sql: "INSERT INTO mailboxes (accountId, id, name, role) VALUES (?, ?, ?, ?)",
            arguments: [account, id, name, role]
        )
    }
}

/// Writes that keep books: none of them shows on a list of the Inbox or in the sidebar.
private let bookkeeping = [
    "UPDATE emails SET needsFtsIndex = 0, ftsIndexedAt = 1",
    "INSERT INTO sync_states (accountId, dataType, stateToken, updatedAt) VALUES ('acc', 'Email', 's1', 1)",
    """
    INSERT INTO pending_mutations (id, accountId, mutationType, targetId, payloadJson, state, createdAt, updatedAt)
    VALUES ('m1', 'acc', 'setKeywords', 't1', '{}', 'queued', 1, 1)
    """,
    "UPDATE pending_mutations SET state = 'inFlight'",
    "UPDATE pending_mutations SET state = 'acked'",
    "INSERT INTO mailbox_history (accountId, mailboxId, fetchedBackTo) VALUES ('acc', 'mb-archive', 5)",
    "UPDATE accounts SET lastSuccessfulNSEWriteAt = 1",
]

@Suite("Lists reload only for what they show")
@MainActor
struct ListReloadTests {
    private func database() throws -> AppGroupDatabase {
        let database = try AppGroupDatabase.openInMemory()
        try database.writer.write { db in
            try seedMailboxes(in: db)
            try insertThread("t1", in: db)
            try insertThread("t2", in: db)
        }
        return database
    }

    private func content(_ database: AppGroupDatabase, account: String = "acc") throws -> ThreadListContent {
        try database.reader.read { db in
            try ThreadListDataLoader.fetchContent(
                .mailbox(id: inboxId), accountId: account, limit: 50, mayStopAtHistory: true, in: db
            )
        }
    }

    @Test("A thread list's content is left alone by bookkeeping and changed by what its rows show")
    func listContent() throws {
        let database = try database()
        var last = try content(database)
        for sql in bookkeeping {
            try database.writer.write { try $0.execute(sql: sql) }
            #expect(try content(database) == last, "\(sql)")
        }

        func expectChange(_ what: Comment, _ write: (Database) throws -> Void) throws {
            try database.writer.write(write)
            let next = try content(database)
            #expect(next != last, what)
            last = next
        }
        try expectChange("new mail") { try insertThread("t3", in: $0) }
        try expectChange("label added") { try insertThread("t3", mailboxes: [inboxId, "mb-label"], in: $0) }
        try expectChange("label renamed") { try $0.execute(sql: "UPDATE mailboxes SET name = 'Play' WHERE id = 'mb-label'") }
        try expectChange("label recoloured") { try $0.execute(sql: "UPDATE mailboxes SET localColor = 'crimson' WHERE id = 'mb-label'") }
        try expectChange("history floor") {
            try $0.execute(sql: "INSERT INTO mailbox_history (accountId, mailboxId, fetchedBackTo) VALUES ('acc', ?, 2)", arguments: [inboxId])
        }
        try expectChange("moved away") { try insertThread("t3", mailboxes: ["mb-archive"], in: $0) }

        // Another account's mail is another content, and leaves this one alone.
        try database.writer.write { db in
            try seedMailboxes(account: "other", in: db)
            try insertThread("t9", account: "other", in: db)
        }
        #expect(try content(database) == last)
        #expect(try content(database, account: "other").summaries.map(\.threadId) == ["t9"])
    }

    @Test("A change to the mailbox alone reads no threads")
    func headerOnly() throws {
        let database = try database()
        let shown = try content(database)
        try database.writer.write { db in
            try db.execute(sql: "UPDATE mailboxes SET totalThreads = 7 WHERE id = ?", arguments: [inboxId])
            // Gone, so that reading the threads again would show.
            try db.execute(sql: "DELETE FROM thread_mailbox_summaries")
        }
        func next(limit: Int) throws -> ThreadListContent {
            try database.reader.read { db in
                try ThreadListDataLoader.fetchContent(
                    .mailbox(id: inboxId), accountId: "acc", limit: limit, mayStopAtHistory: true,
                    keepingThreadsOf: shown, in: db
                )
            }
        }
        let kept = try next(limit: 50)
        #expect(kept.info.totalThreads == 7)
        #expect(!kept.hasSameHeader(as: shown))
        #expect(kept.summaries == shown.summaries)
        // Another page of them is another read.
        #expect(try next(limit: 100).summaries.isEmpty)
    }

    @Test("Only rows whose thread changed are built again")
    func rowsReused() async throws {
        let database = try database()
        let first = try content(database)
        let rows = await ThreadListDataLoader.buildRows(first, reusing: nil)
        // Marked, to tell a row taken over from one built again.
        let marked = rows.map { $0.withPreview("kept") }
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE emails SET subject = 'New' WHERE id = 't1'")
            try ThreadSummaryProjector().recompute(accountId: "acc", threadIds: ["t1"], in: db)
        }
        let next = await ThreadListDataLoader.buildRows(try content(database), reusing: ShownThreadList(content: first, rows: marked))
        #expect(next.map(\.threadId) == ["t2", "t1"])
        #expect(next.map(\.preview) == ["kept", ""])
        #expect(next[1].subject == "New")
    }

    @Test("The sidebar hears of new mail elsewhere, not of bookkeeping")
    func sidebar() async throws {
        let database = try database()
        try await database.writer.write {
            try $0.execute(sql: "INSERT INTO accounts (accountId, displayName, email, username, sessionUrl, apiUrl, downloadUrl, uploadUrl, createdAt, updatedAt) VALUES ('acc', '', '', '', '', '', '', '', 0, 0)")
        }
        let seen = Mutex<[SidebarSnapshot]>([])
        let watch = Task {
            await follow(database.reader) { db in
                try SidebarDataLoader.load(accountId: "acc", in: db)
            } onChange: { snapshot in
                seen.withLock { $0.append(snapshot) }
            }
        }
        defer { watch.cancel() }
        try await waitUntil { seen.withLock { $0.count } == 1 }
        for sql in bookkeeping {
            try await database.writer.write { try $0.execute(sql: sql) }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen.withLock { $0.count } == 1)

        // As a sync stores it: the mail, and the server's figure for the label.
        try await database.writer.write {
            try insertThread("t4", mailboxes: ["mb-label"], in: $0)
            try $0.execute(sql: "UPDATE mailboxes SET totalThreads = 1 WHERE id = 'mb-label'")
        }
        try await waitUntil { seen.withLock { $0.count } == 2 }
        #expect(seen.withLock { $0.last?.userMailboxTree.first?.totalCount } == 1)
    }

    @Test("Another process's write is followed, and so is the database after a failed read")
    func followsOtherProcess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")
        let name = "test.\(UUID().uuidString)"
        let app = try AppGroupDatabase.openMainApp(at: url, darwinNotificationName: name)
        let other = try AppGroupDatabase.openMainApp(at: url, observesDarwinChanges: false, darwinNotificationName: name)

        let seen = Mutex<[Int]>([])
        let hasFailed = Mutex(false)
        let watch = Task {
            await follow(app.reader) { db -> Int in
                if hasFailed.withLock({ failed in defer { failed = true }; return !failed }) {
                    throw CancellationError()
                }
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mailboxes") ?? 0
            } onChange: { count in
                seen.withLock { $0.append(count) }
            }
        }
        defer { watch.cancel() }
        try await waitUntil { seen.withLock { $0 } == [0] }
        try await other.writer.write { try seedMailboxes(in: $0) }
        other.postCrossProcessChangeNotification()
        try await waitUntil { seen.withLock { $0 } == [0, 3] }
    }

    @Test("An update with nothing new for the list applies no snapshot")
    func unchangedInput() {
        let controller = ThreadListCollectionViewController(avatarStore: AvatarStore())
        func apply(_ rows: [ThreadRowModel], isLoadingOlderRemote: Bool = false, selected: Set<String> = []) -> Int {
            controller.applyState(
                pinned: [], regular: rows, dates: DateDisplay(), activeThreadId: nil, isMultiSelectMode: !selected.isEmpty,
                selectedThreadIds: selected, isLoadingOlderRemote: isLoadingOlderRemote, hasMoreLocalPages: false,
                canLoadOlder: false, destinationKey: "inbox",
                canArchive: false,
                callbacks: ThreadListCollectionCallbacks(
                    onSelectThread: { _ in }, onToggleMultiSelect: { _ in }, onArchive: { _, _ in },
                    onPullToRefresh: { $0() }, onReachBottom: {}, onVisibleThreadsChanged: { _ in }
                )
            )
            return controller.snapshotApplyCount
        }
        let row = ThreadRowModel(
            threadId: "t1", latestEmailId: "t1", sender: nil, senderText: "Sender", avatarInitials: "S",
            avatarColorToken: ThemePalette.labelColor(at: 0), subject: "Subject", preview: "",
            latestReceivedAt: 0, messageCount: 1, unreadCount: 0, isUnread: false, isPinned: false,
            hasAttachment: false, labels: [], allMailboxIds: []
        )
        #expect(apply([row]) == 1)
        #expect(apply([row]) == 1)
        #expect(apply([row], isLoadingOlderRemote: true) == 1)
        #expect(apply([row.withPreview("changed")]) == 2)
        #expect(apply([row.withPreview("changed")], selected: ["t1"]) == 3)
        #expect(apply([]) == 4)
    }

    @Test("A row swiped away is hidden at once, and comes back if archiving it fails")
    func archivedRow() async throws {
        let controller = ThreadListCollectionViewController(avatarStore: AvatarStore())
        var finish: ((Bool) -> Void)?
        func row(_ id: String) -> ThreadRowModel {
            ThreadRowModel(
                threadId: id, latestEmailId: id, sender: nil, senderText: "Sender", avatarInitials: "S",
                avatarColorToken: ThemePalette.labelColor(at: 0), subject: "Subject", preview: "",
                latestReceivedAt: 0, messageCount: 1, unreadCount: 0, isUnread: false, isPinned: false,
                hasAttachment: false, labels: [], allMailboxIds: []
            )
        }
        func apply(_ ids: [String], in destination: String = "inbox") {
            controller.applyState(
                pinned: [], regular: ids.map(row), dates: DateDisplay(), activeThreadId: nil, isMultiSelectMode: false,
                selectedThreadIds: [], isLoadingOlderRemote: false, hasMoreLocalPages: false,
                canLoadOlder: false, destinationKey: destination, canArchive: true,
                callbacks: ThreadListCollectionCallbacks(
                    onSelectThread: { _ in }, onToggleMultiSelect: { _ in }, onArchive: { _, done in finish = done },
                    onPullToRefresh: { $0() }, onReachBottom: {}, onVisibleThreadsChanged: { _ in }
                )
            )
        }
        apply(["t1", "t2"])
        controller.archive("t1")
        #expect(controller.shownThreadIds == ["t2"])
        // SwiftUI passes on the same rows until the list has been read again.
        apply(["t1", "t2"])
        #expect(controller.shownThreadIds == ["t2"])
        finish?(false)
        #expect(controller.shownThreadIds == ["t1", "t2"])

        // Once the data has dropped it, Undo brings it back.
        controller.archive("t1")
        finish?(true)
        apply(["t2"])
        #expect(controller.shownThreadIds == ["t2"])
        apply(["t1", "t2"])
        #expect(controller.shownThreadIds == ["t1", "t2"])

        // Another list, such as Archive, shows it at once.
        controller.archive("t1")
        apply(["t1", "t2"], in: "archive")
        #expect(controller.shownThreadIds == ["t1", "t2"])
    }

    @Test("The footer says what the list on screen says, and goes and comes with its section")
    func footer() async throws {
        let controller = ThreadListCollectionViewController(avatarStore: AvatarStore())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let row = ThreadRowModel(
            threadId: "t1", latestEmailId: "t1", sender: nil, senderText: "Sender", avatarInitials: "S",
            avatarColorToken: ThemePalette.labelColor(at: 0), subject: "Subject", preview: "",
            latestReceivedAt: 0, messageCount: 1, unreadCount: 0, isUnread: false, isPinned: false,
            hasAttachment: false, labels: [], allMailboxIds: []
        )
        func apply(pinned: [ThreadRowModel] = [], regular: [ThreadRowModel] = [], footer: String, key: String) {
            controller.applyState(
                pinned: pinned, regular: regular, dates: DateDisplay(), activeThreadId: nil, isMultiSelectMode: false,
                selectedThreadIds: [], isLoadingOlderRemote: false, hasMoreLocalPages: false,
                canLoadOlder: false, destinationKey: key,
                canArchive: false,
                footer: footer,
                callbacks: ThreadListCollectionCallbacks(
                    onSelectThread: { _ in }, onToggleMultiSelect: { _ in }, onArchive: { _, _ in },
                    onPullToRefresh: { $0() }, onReachBottom: {}, onVisibleThreadsChanged: { _ in }
                )
            )
        }
        func footers() -> [String] { texts(window).filter { $0.hasPrefix("Footer") } }
        func shows(_ text: String) async throws {
            try await waitUntil { footers().contains(text) && footers().allSatisfy { $0 == text } }
        }

        apply(regular: [row], footer: "Footer unread", key: "unread")
        try await shows("Footer unread")
        // The same rows, so nothing is applied, and another list.
        apply(regular: [row], footer: "Footer attachments", key: "attachments")
        try await shows("Footer attachments")

        // It moves to the pinned section when that is all there is, and back.
        apply(pinned: [row], regular: [row.withThreadId("t2")], footer: "Footer pinned", key: "pinned")
        try await shows("Footer pinned")
        apply(pinned: [row], footer: "Footer pinned", key: "pinned")
        try await shows("Footer pinned")
        apply(pinned: [row], regular: [row.withThreadId("t2")], footer: "Footer pinned", key: "pinned")
        try await shows("Footer pinned")
    }

    @Test("The list on screen follows the database, and nothing else makes it apply again")
    func listOnScreen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")
        let name = "test.\(UUID().uuidString)"
        let database = try AppGroupDatabase.openMainApp(at: url, darwinNotificationName: name)

        let (environment, host) = try await connectedEnvironment(database, directory: directory)
        defer { PushTestURLProtocol.unregister(host: host) }
        try await database.writer.write { db in
            try seedMailboxes(in: db)
            try insertThread("t1", in: db)
            try insertThread("t2", mailboxes: [inboxId, "mb-label"], in: db)
        }

        let window = try show(.mailbox(id: inboxId), in: environment)
        defer { window.isHidden = true }

        func controller(_ parent: UIViewController?) -> ThreadListCollectionViewController? {
            if let found = parent as? ThreadListCollectionViewController { return found }
            return parent?.children.lazy.compactMap { controller($0) }.first
        }
        func shows(_ text: String) -> Bool { texts(window).contains { $0.contains(text) } }

        try await waitUntil { shows("Subject t2") && shows("Work") }
        try await database.writer.write { try $0.execute(sql: "UPDATE mailboxes SET name = 'Play' WHERE id = 'mb-label'") }
        try await waitUntil { shows("Play") }

        // Mail moved away, as an archive does.
        try await database.writer.write { try insertThread("t1", mailboxes: ["mb-archive"], in: $0) }
        try await waitUntil { !shows("Subject t1") }

        // The notification extension's mail.
        let other = try AppGroupDatabase.openMainApp(at: url, observesDarwinChanges: false, darwinNotificationName: name)
        try await other.writer.write { try insertThread("t3", in: $0) }
        other.postCrossProcessChangeNotification()
        try await waitUntil { shows("Subject t3") }

        try await Task.sleep(for: .milliseconds(500))
        let list = try #require(controller(window.rootViewController))
        let applied = list.snapshotApplyCount
        for sql in bookkeeping {
            try await database.writer.write { try $0.execute(sql: sql) }
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(list.snapshotApplyCount == applied)

        // Syncs, here ones that fail, change the sync status over and over. The list isn't evaluated for it.
        await environment.triggerSync()
        try await Task.sleep(for: .milliseconds(500))
        let updated = list.updateCount
        for _ in 0..<3 {
            await environment.triggerSync()
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(environment.syncFailure != nil)
        #expect(list.updateCount == updated)
        await environment.syncEngine?.shutDown()
    }

    @Test("A saved search keeps what only the server matched when the stored mail is searched again")
    func savedSearchOnScreen() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppGroupDatabase.openMainApp(at: directory.appendingPathComponent("db.sqlite"), observesDarwinChanges: false)
        let answered = Mutex(false)
        let (environment, host) = try await connectedEnvironment(database, directory: directory) { request in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            guard body.contains("SearchSnippet") else { return nil }
            answered.withLock { $0 = true }
            let email: [String: Any] = [
                "id": "s9", "threadId": "s9", "mailboxIds": [inboxId: true], "keywords": [:],
                "receivedAt": "2026-01-01T00:00:00Z", "subject": "Only on the server", "preview": "",
            ]
            return [
                "sessionState": "s1",
                "methodResponses": [
                    ["Email/query", ["accountId": "acc", "ids": ["s9"], "queryState": "q", "canCalculateChanges": false, "position": 0], "c0"],
                    ["Email/get", ["accountId": "acc", "state": "s", "list": [email], "notFound": []], "c1"],
                ],
            ]
        }
        defer { PushTestURLProtocol.unregister(host: host) }
        try await database.writer.write { db in
            try seedMailboxes(in: db)
            try insertThread("t1", in: db)
            try db.execute(sql: "INSERT INTO saved_searches (accountId, id, name, query, sortOrder, createdAt, updatedAt) VALUES ('acc', 'v1', 'Found', 'subject:subject', 0, 0, 0)")
        }
        let window = try show(.savedSearch(id: "v1"), in: environment)
        defer { window.isHidden = true }
        func shows(_ text: String) -> Bool { texts(window).contains { $0.contains(text) } }

        try await waitUntil { shows("Only on the server") && shows("Subject t1") }
        #expect(answered.withLock { $0 })
        try await database.writer.write { try insertThread("t2", in: $0) }
        try await waitUntil { shows("Subject t2") }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(shows("Only on the server"))
        await environment.syncEngine?.shutDown()
    }

    @Test("A saved search hears of an email whose thread's summaries stay the same, not of bookkeeping")
    func searchedEmailChanges() throws {
        let database = try database()
        func setPinned(_ ids: [String], in db: Database) throws {
            for var email in try EmailFlags.fetch(accountId: "acc", ids: ["t1", "reply"], in: db) {
                _ = try email.update(
                    keywords: ids.contains(email.id) ? ["$flagged": true] : [:], mailboxIds: email.mailboxIds,
                    accountId: "acc", in: db
                )
            }
            try ThreadSummaryProjector().recompute(accountId: "acc", threadIds: ["t1"], in: db)
        }
        try database.writer.write { db in
            try EmailRecord(
                accountId: "acc", id: "reply", threadId: "t1", receivedAt: 5, subject: "Re",
                mailboxIdsJson: "{\"\(inboxId)\":true}"
            ).upsert(in: db, syncMailboxIndex: true)
            try setPinned(["t1", "reply"], in: db)
        }
        let wakes = Mutex(0)
        let observer = DatabaseRegionObservation(tracking: ThreadListDataLoader.searchedRegions)
            .start(in: database.writer, onError: { Issue.record($0) }, onChange: { _ in wakes.withLock { $0 += 1 } })
        defer { observer.cancel() }

        for sql in bookkeeping {
            try database.writer.write { try $0.execute(sql: sql) }
        }
        #expect(wakes.withLock { $0 } == 0)
        let before = try content(database).summaries
        // Still a pinned thread, but no longer one with a pinned email from the first sender.
        try database.writer.write { try setPinned(["reply"], in: $0) }
        #expect(try content(database).summaries == before)
        #expect(wakes.withLock { $0 } == 1)
    }

    @Test("A server match since stored is dropped once it leaves the search")
    func serverMatchesFollowStoredMail() throws {
        let database = try database()
        let server = ServerMatches(query: "apple in:inbox", items: ["t1", "t9"].map { id in
            let email = EmailRecord(accountId: "acc", id: id, threadId: id, receivedAt: 1, subject: "Server \(id)")
            return HybridSearchItem(email: SearchResultEmail(email), source: .remote)
        })
        var server2 = server
        func shown() throws -> [String] {
            let found = try database.reader.read { db in
                try ThreadListDataLoader.savedSearchRows(query: server.query, server: server2, accountId: "acc", in: db)
            }
            server2.storedIds.formUnion(found.storedIds)
            return found.rows.map(\.threadId).sorted()
        }
        // Neither has the word here: t1 is stored, t9 is not.
        #expect(try shown() == ["t1", "t9"])
        try database.writer.write { try insertThread("t1", mailboxes: ["mb-archive"], in: $0) }
        #expect(try shown() == ["t9"])
        try database.writer.write { try insertThread("t1", in: $0) }
        #expect(try shown() == ["t1", "t9"])
        try database.writer.write { try $0.execute(sql: "DELETE FROM emails WHERE id = 't1'") }
        #expect(try shown() == ["t9"])
    }

    @Test("A read that failed while the database was suspended is made when it resumes")
    func followsResume() async throws {
        let database = try database()
        // What a suspended database answers. Suspending one for real would be undone by any other test
        // that resumes its own, as suspension is process-wide.
        let isSuspended = Mutex(true)
        let seen = Mutex<[Int]>([])
        let watch = Task {
            await follow(database.reader) { db -> Int in
                if isSuspended.withLock({ $0 }) {
                    throw DatabaseError(resultCode: .SQLITE_ABORT, message: "Database is suspended")
                }
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mailboxes") ?? 0
            } onChange: { count in
                seen.withLock { $0.append(count) }
            }
        }
        defer { watch.cancel() }
        // Long enough that trying again on a timer would have backed off for seconds.
        try await Task.sleep(for: .milliseconds(1900))
        isSuspended.withLock { $0 = false }
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(seen.withLock { $0 } == [3])
    }

    @Test("Coming back to the app reads what was written without a notification")
    func readsAgainOnReturn() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")
        let database = try AppGroupDatabase.openMainApp(at: url, observesDarwinChanges: false)
        let other = try AppGroupDatabase.openMainApp(at: url, observesDarwinChanges: false)
        let (environment, host) = try await connectedEnvironment(database, directory: directory)
        defer { PushTestURLProtocol.unregister(host: host) }
        let seen = Mutex<[Int]>([])
        let watch = Task {
            await follow(database.reader) { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mailboxes") ?? 0
            } onChange: { count in
                seen.withLock { $0.append(count) }
            }
        }
        defer { watch.cancel() }
        try await waitUntil { seen.withLock { $0 } == [0] }
        environment.handleScenePhaseChange(.background)
        try await other.writer.write { try seedMailboxes(in: $0) }
        environment.handleScenePhaseChange(.active)
        try await waitUntil { seen.withLock { $0 } == [0, 3] }
        await environment.syncEngine?.shutDown()
    }

    @Test("Opening a list reads its threads once")
    func openingReadsOnce() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let statements = Statements()
        let database = try AppGroupDatabase.openMainApp(
            at: directory.appendingPathComponent("db.sqlite"), observesDarwinChanges: false, configuration: statements.configuration
        )
        let (environment, host) = try await connectedEnvironment(database, directory: directory)
        defer { PushTestURLProtocol.unregister(host: host) }
        try await database.writer.write { db in
            try seedMailboxes(in: db)
            // More than a screenful, so that nothing asks for older mail.
            for index in 1...40 {
                try insertThread("t\(index)", in: db)
            }
        }
        await environment.triggerSync()
        try await Task.sleep(for: .milliseconds(300))
        let before = statements.count(of: threadPage)
        let window = try show(.mailbox(id: inboxId), in: environment)
        defer { window.isHidden = true }
        try await waitUntil { texts(window).contains { $0.contains("Subject t40") } }
        try await Task.sleep(for: .milliseconds(500))
        #expect(statements.count(of: threadPage) - before == 1)
        await environment.syncEngine?.shutDown()
    }

    @Test("A failure left unreported is not asked about again after every write", arguments: [true, false])
    func failuresAskedOnce(isHeld: Bool) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let statements = Statements()
        let database = try AppGroupDatabase.openMainApp(
            at: directory.appendingPathComponent("db.sqlite"), observesDarwinChanges: false, configuration: statements.configuration
        )
        let (environment, host) = try await connectedEnvironment(database, directory: directory)
        defer { PushTestURLProtocol.unregister(host: host) }
        // Whoever asked for it is still to tell it, or a banner is up, so the failure waits.
        let hold = environment.makeOutcomeHold(on: try #require(environment.syncEngine))
        if isHeld {
            hold.cover("m1")
        } else {
            environment.router.showUndoBanner(message: "Busy", systemImage: "clock", duration: 60)
        }
        try await database.writer.write { db in
            try seedMailboxes(in: db)
            try db.execute(
                sql: """
                    INSERT INTO pending_mutations (id, accountId, mutationType, targetId, payloadJson, state, attemptId, createdAt, updatedAt)
                    VALUES ('m1', 'acc', 'submitEmail', 'd1', '{}', 'failed', ?, 1, 1)
                    """,
                arguments: [MutationOutbox.unreportedFailureMarker]
            )
            try LocalDraftRecord(accountId: "acc", clientId: "d1", serverEmailId: "e1", identityId: "a").insert(db)
        }
        let asking = "SELECT * FROM pending_mutations WHERE accountId = ? AND state = ? AND attemptId IN"
        try await waitUntil { statements.count(of: asking) > 0 }
        try await Task.sleep(for: .milliseconds(300))
        // What there is to tell is read along with the metrics. A report would read it once more.
        let metrics = "SELECT lastSuccessfulNSEWriteAt FROM accounts"
        let asked = statements.count(of: asking), read = statements.count(of: metrics)
        for id in ["t1", "t2", "t3"] {
            try await database.writer.write { try insertThread(id, in: $0) }
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect(statements.count(of: metrics) > read)
        #expect(statements.count(of: asking) - asked == statements.count(of: metrics) - read)
        withExtendedLifetime(hold) {}
        await environment.syncEngine?.shutDown()
    }

    @Test("Letting go of the app stops its counts being read")
    func metricsStopWithTheApp() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let statements = Statements()
        let database = try AppGroupDatabase.openMainApp(
            at: directory.appendingPathComponent("db.sqlite"), observesDarwinChanges: false, configuration: statements.configuration
        )
        var app: AppEnvironment?
        let host: String
        (app, host) = try await connectedEnvironment(database, directory: directory)
        defer { PushTestURLProtocol.unregister(host: host) }
        weak var released = app
        await app?.triggerSync()
        await app?.syncEngine?.shutDown()
        app = nil
        try await waitUntil { released == nil }
        try await Task.sleep(for: .milliseconds(300))
        let metrics = "SELECT lastSuccessfulNSEWriteAt FROM accounts"
        let read = statements.count(of: metrics)
        try await database.writer.write { try seedMailboxes(in: $0) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(statements.count(of: metrics) == read)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// An app signed in to a server that says who the user is, answers what `api` does and fails the rest.
    private func connectedEnvironment(
        _ database: AppGroupDatabase,
        directory: URL,
        api: @escaping @Sendable (URLRequest) -> [String: Any]? = { _ in nil }
    ) async throws -> (AppEnvironment, host: String) {
        let host = "reload-\(UUID().uuidString.lowercased()).local"
        PushTestURLProtocol.register(host: host) { request in
            let session: [String: Any] = [
                "capabilities": [:], "username": "user@example.com", "state": "s1",
                "accounts": ["acc": ["name": "user@example.com", "isPersonal": true, "isReadOnly": false, "accountCapabilities": ["urn:ietf:params:jmap:mail": [:]]]],
                "primaryAccounts": ["urn:ietf:params:jmap:mail": "acc"],
                "apiUrl": "https://\(host)/api", "downloadUrl": "https://\(host)/d", "uploadUrl": "https://\(host)/u",
                "eventSourceUrl": "https://\(host)/events",
            ]
            let body = request.url!.path == "/session" ? session : api(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: body == nil ? 503 : 200, httpVersion: nil, headerFields: nil)!
            return (response, try JSONSerialization.data(withJSONObject: body ?? [:]))
        }
        let defaults = UserDefaults(suiteName: host)!
        defaults.removePersistentDomain(forName: host)
        let settings = AppSettings(defaults: defaults)
        settings.notificationsEnabled = false
        let environment = AppEnvironment(
            database: database,
            keychain: InMemoryKeychain(),
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache")),
            settings: settings,
            jmapURLSession: PushTestURLProtocol.makeSession()
        )
        try await environment.connect(apiToken: "token", customSessionURL: URL(string: "https://\(host)/session")!)
        return (environment, host)
    }

    private func show(_ destination: SidebarDestination, in environment: AppEnvironment) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            NavigationStack { ThreadListView(destination: destination) }
                .environment(environment)
                .environment(environment.router))
        window.isHidden = false
        return window
    }

    private func texts(_ view: UIView) -> [String] {
        // A cell waiting to be used again keeps its old text.
        if view.isHidden { return [] }
        let own = [(view as? UILabel)?.text, view.accessibilityLabel].compactMap { $0 }
        return own + view.subviews.flatMap { texts($0) }
    }
}

/// The start of the query for a page of a mailbox's threads.
private let threadPage = "SELECT * FROM thread_mailbox_summaries WHERE accountId = ? AND mailboxId"

/// The statements a database runs, in one line each.
private final class Statements: Sendable {
    private let seen = Mutex<[String]>([])

    var configuration: Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { [self] db in
            db.trace { event in
                if case let .statement(statement) = event {
                    let line = statement.sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    self.seen.withLock { $0.append(line) }
                }
            }
        }
        return configuration
    }

    func count(of start: String) -> Int {
        seen.withLock { $0.filter { $0.hasPrefix(start) }.count }
    }
}

private extension ThreadRowModel {
    func withPreview(_ preview: String) -> ThreadRowModel {
        ThreadRowModel(
            threadId: threadId, latestEmailId: latestEmailId, sender: nil, senderText: senderText, avatarInitials: avatarInitials,
            avatarColorToken: avatarColorToken, subject: subject, preview: preview,
            latestReceivedAt: latestReceivedAt, messageCount: messageCount, unreadCount: unreadCount,
            isUnread: isUnread, isPinned: isPinned, hasAttachment: hasAttachment, labels: labels,
            allMailboxIds: allMailboxIds
        )
    }

    func withThreadId(_ threadId: String) -> ThreadRowModel {
        ThreadRowModel(
            threadId: threadId, latestEmailId: latestEmailId, sender: nil, senderText: senderText, avatarInitials: avatarInitials,
            avatarColorToken: avatarColorToken, subject: subject, preview: preview,
            latestReceivedAt: latestReceivedAt, messageCount: messageCount, unreadCount: unreadCount,
            isUnread: isUnread, isPinned: isPinned, hasAttachment: hasAttachment, labels: labels,
            allMailboxIds: allMailboxIds
        )
    }
}
