import Foundation
import GRDB
import Storage
import Testing
@testable import Fastermail

@Suite("Navigation & Header Resolution Tests")
struct NavigationAndHeaderTests {
    @Test("AppRouter manages sidebar drawer state and clears thread selection on destination change")
    @MainActor
    func routerSidebarDrawerState() {
        let router = AppRouter(selectedDestination: .mailbox(id: "mb-inbox"))
        #expect(router.isSidebarDrawerOpen == false)

        router.openSidebarDrawer()
        #expect(router.isSidebarDrawerOpen == true)

        router.selectedThreadID = "thread-1"
        // Re-selecting the same destination closes drawer without dropping active thread
        router.selectDestination(.mailbox(id: "mb-inbox"))
        #expect(router.isSidebarDrawerOpen == false)
        #expect(router.selectedThreadID == "thread-1")

        // Switching to a different destination clears selectedThreadID and closes drawer
        router.openSidebarDrawer()
        router.selectDestination(.mailbox(id: "mb-archive"))
        #expect(router.isSidebarDrawerOpen == false)
        #expect(router.selectedDestination == .mailbox(id: "mb-archive"))
        #expect(router.selectedThreadID == nil)

        router.toggleSidebarDrawer()
        #expect(router.isSidebarDrawerOpen == true)
        router.closeSidebarDrawer()
        #expect(router.isSidebarDrawerOpen == false)
    }

    @Test("ThreadListDataLoader.resolveDestinationSync resolves mailbox, smart view, saved search, and scheduled titles synchronously")
    func synchronousDestinationResolutionPreventsHeaderFlash() async throws {
        let db = try AppGroupDatabase.openInMemory()
        try await db.writer.write { grdb in
            try AccountRecord(accountId: "acc-nav", displayName: "Alex", email: "alex@example.com").insert(grdb)
            try MailboxRecord(accountId: "acc-nav", id: "mb-inbox", name: "Inbox", role: "inbox").insert(grdb)
            try MailboxRecord(accountId: "acc-nav", id: "mb-archive", name: "Archive", role: "archive").insert(grdb)
            try MailboxRecord(accountId: "acc-nav", id: "mb-custom", name: "Projects", role: nil).insert(grdb)
            try MailboxRecord(accountId: "acc-nav", id: "mb-sched", name: "Scheduled", role: "scheduled").insert(grdb)
            try SavedSearchRecord(
                accountId: "acc-nav",
                id: "ss-1",
                name: "Receipts",
                query: "has:attachment receipt"
            ).insert(grdb)
        }

        let inboxInfo = ThreadListDataLoader.resolveDestinationSync(.mailbox(id: "mb-inbox"), accountId: "acc-nav", from: db.reader)
        #expect(inboxInfo.title == "Inbox")
        #expect(inboxInfo.isInbox == true)

        let allMailInfo = ThreadListDataLoader.resolveDestinationSync(.mailbox(id: "mb-archive"), accountId: "acc-nav", from: db.reader)
        #expect(allMailInfo.title == "All Mail")
        #expect(allMailInfo.isArchive == true)

        let customInfo = ThreadListDataLoader.resolveDestinationSync(.mailbox(id: "mb-custom"), accountId: "acc-nav", from: db.reader)
        #expect(customInfo.title == "Projects")
        #expect(customInfo.isRealMailbox == true)

        let unreadInfo = ThreadListDataLoader.resolveDestinationSync(.smartView(.unread), accountId: "acc-nav", from: db.reader)
        #expect(unreadInfo.title == "Unread")

        let pinnedInfo = ThreadListDataLoader.resolveDestinationSync(.smartView(.pinned), accountId: "acc-nav", from: db.reader)
        #expect(pinnedInfo.title == "Pinned")

        let attachmentsInfo = ThreadListDataLoader.resolveDestinationSync(.smartView(.attachments), accountId: "acc-nav", from: db.reader)
        #expect(attachmentsInfo.title == "With Attachments")

        let savedInfo = ThreadListDataLoader.resolveDestinationSync(.savedSearch(id: "ss-1"), accountId: "acc-nav", from: db.reader)
        #expect(savedInfo.title == "Receipts")
        #expect(savedInfo.savedSearch?.query == "has:attachment receipt")

        let scheduledInfo = ThreadListDataLoader.resolveDestinationSync(.scheduled, accountId: "acc-nav", from: db.reader)
        #expect(scheduledInfo.title == "Scheduled")
        #expect(scheduledInfo.isScheduled == true)

        let defaultInfo = ThreadListDataLoader.resolveDestinationSync(nil, accountId: "acc-nav", from: db.reader)
        #expect(defaultInfo.title == "Inbox")
        #expect(defaultInfo.mailboxId == "mb-inbox")

        // Fallback when accountId is nil still avoids flashing "Inbox" for non-inbox destinations
        let nilAccountUnread = ThreadListDataLoader.resolveDestinationSync(.smartView(.unread), accountId: nil, from: db.reader)
        #expect(nilAccountUnread.title == "Unread")
    }
}
