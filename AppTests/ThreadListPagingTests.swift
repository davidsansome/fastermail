import DesignSystem
import GRDB
import Storage
import Testing
import UIKit
@testable import Fastermail

@Suite("Thread list paging")
@MainActor
struct ThreadListPagingTests {
    @Test("A page asked for is in the reload that overtakes the one fetching it, in order and without gaps")
    func reloadDuringPageFetch() async throws {
        let db = try AppGroupDatabase.openInMemory()
        let ids = (0..<120).map { String(format: "t%03d", $0) }
        try await db.writer.write { db in
            for (index, id) in ids.enumerated() {
                try Self.insert(id, receivedAt: Double(1000 - index), in: db)
            }
        }
        func fetch(_ limit: Int) async throws -> (ids: [String], hasMore: Bool) {
            let page = try await ThreadListDataLoader.fetchPage(accountId: "acc", mailboxId: "mb", limit: limit, from: db.reader)
            return (page.rows.map(\.threadId), page.hasMore)
        }

        var reloads = ReloadOrder()
        let shownCount = try await fetch(reloads.pageLimit).ids.count

        reloads.askForPage(after: shownCount, size: 50)
        let paging = reloads.begin()
        // Mail arrives, and the reload for it overtakes the one fetching the page.
        try await db.writer.write { try Self.insert("new", receivedAt: 2000, in: $0) }
        let change = reloads.begin()
        let shown = try await fetch(reloads.pageLimit)
        reloads.show(change)

        #expect(reloads.isSuperseded(paging))
        #expect(shown == (["new"] + ids.prefix(99), true))
        // Asked for twice before it arrives, it is still one page.
        reloads.askForPage(after: shownCount, size: 50)
        #expect(reloads.pageLimit == 100)
    }

    @Test("The bottom asks again when stored pages change, also offline, and when the user drags")
    func bottomAsksAgain() async throws {
        var asked = 0
        let controller = ThreadListCollectionViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let rows = (0..<3).map { Self.row("t\($0)") }
        func apply(hasMoreLocalPages: Bool, canLoadOlder: Bool = true) async throws {
            controller.applyState(
                pinned: [],
                regular: rows,
                dates: DateDisplay(),
                activeThreadId: nil,
                isMultiSelectMode: false,
                selectedThreadIds: [],
                isLoadingOlderRemote: false,
                hasMoreLocalPages: hasMoreLocalPages,
                canLoadOlder: canLoadOlder,
                destinationKey: "inbox",
                swipeConfig: ThreadListSwipeConfig(
                    leading: .none, trailingPrimary: .none, trailingSecondary: .none, isTrashOrJunk: false, canArchive: false
                ),
                callbacks: ThreadListCollectionCallbacks(
                    onSelectThread: { _ in },
                    onToggleMultiSelect: { _ in },
                    onSwipeAction: { _, _ in false },
                    onPullToRefresh: { $0() },
                    onReachBottom: { asked += 1 },
                    onVisibleThreadsChanged: { _ in }
                )
            )
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
        }

        try await apply(hasMoreLocalPages: true)
        #expect(asked == 1)
        try await apply(hasMoreLocalPages: true)
        #expect(asked == 1)
        // The reload found nothing after these rows.
        try await apply(hasMoreLocalPages: false)
        #expect(asked == 2)

        // Offline, say, more stored mail arrives below rows already on screen.
        try await apply(hasMoreLocalPages: true, canLoadOlder: false)
        #expect(asked == 3)

        // That load failed, so nothing changed. Dragging asks again.
        try await apply(hasMoreLocalPages: true, canLoadOlder: false)
        #expect(asked == 3)
        controller.scrollViewWillBeginDragging(UIScrollView())
        #expect(asked == 4)
    }

    nonisolated private static func insert(_ id: String, receivedAt: Double, in db: Database) throws {
        try EmailRecord(
            accountId: "acc", id: id, threadId: id, receivedAt: receivedAt, mailboxIdsJson: #"{"mb":true}"#
        ).upsert(in: db, syncMailboxIndex: true)
        try ThreadSummaryProjector().recompute(accountId: "acc", threadIds: [id], in: db)
    }

    private static func row(_ id: String) -> ThreadRowModel {
        ThreadRowModel(
            threadId: id, latestEmailId: id, senderText: "Sender", avatarInitials: "S", avatarColorToken: ThemePalette.labelColor(at: 0),
            subject: "Subject", preview: "", latestReceivedAt: 0, messageCount: 1,
            unreadCount: 0, isUnread: false, isPinned: false, hasAttachment: false, labels: [], allMailboxIds: []
        )
    }
}

extension ThreadListDataLoader {
    /// A mailbox's page as its list reads and builds it.
    static func fetchPage(
        accountId: String,
        mailboxId: String,
        limit: Int = 50,
        stoppingAtHistory: Bool = false,
        from reader: any DatabaseReader
    ) async throws -> (rows: [ThreadRowModel], hasMore: Bool, reach: MailboxHistory.Reach?) {
        let content = try await reader.read { db in
            try fetchContent(
                .mailbox(id: mailboxId), accountId: accountId, limit: limit, mayStopAtHistory: stoppingAtHistory, in: db
            )
        }
        return (await buildRows(content, reusing: nil), content.hasMore, content.reach)
    }
}
