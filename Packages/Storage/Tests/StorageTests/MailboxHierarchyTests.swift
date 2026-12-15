import Foundation
import Storage
import Testing

@Suite("Mailbox Hierarchy Tests")
struct MailboxHierarchyTests {
    private let accountId = "acc-synthetic-1"

    private func makeMailbox(
        id: String,
        name: String,
        parentId: String? = nil,
        role: String? = nil,
        sortOrder: Int = 10,
        totalEmails: Int = 0,
        unreadEmails: Int = 0,
        isSubscribed: Bool = true,
        sidebarVisibility: SidebarVisibility = .alwaysShow
    ) -> MailboxRecord {
        MailboxRecord(
            accountId: accountId,
            id: id,
            name: name,
            parentId: parentId,
            role: role,
            sortOrder: sortOrder,
            totalEmails: totalEmails,
            unreadEmails: unreadEmails,
            totalThreads: totalEmails,
            unreadThreads: unreadEmails,
            localColor: nil,
            isSubscribed: isSubscribed,
            sidebarVisibility: sidebarVisibility
        )
    }

    @Test("Includes unsubscribed top-level and multi-level nested user labels")
    func includesUnsubscribedUserLabelSubtrees() {
        let mailboxes: [MailboxRecord] = [
            makeMailbox(id: "mb-inbox", name: "Inbox", role: "inbox", sortOrder: 1, isSubscribed: true),
            makeMailbox(id: "mb-archive", name: "Archive", role: "archive", sortOrder: 2, isSubscribed: true),
            makeMailbox(id: "mb-trash", name: "Trash", role: "trash", sortOrder: 9, isSubscribed: true),
            makeMailbox(id: "mb-spam", name: "Spam", role: "spam", sortOrder: 6, isSubscribed: true),
            // Subscribed user label
            makeMailbox(id: "mb-subscribed", name: "Travel", sortOrder: 10, totalEmails: 42, isSubscribed: true),
            // Unsubscribed top-level user label with unsubscribed children and grandchildren
            makeMailbox(id: "mb-ab", name: "AB", sortOrder: 10, totalEmails: 500, isSubscribed: false),
            makeMailbox(id: "mb-ab-alpha", name: "Alpha", parentId: "mb-ab", sortOrder: 10, totalEmails: 12, isSubscribed: false),
            makeMailbox(id: "mb-ab-beta", name: "Beta", parentId: "mb-ab", sortOrder: 10, totalEmails: 30, isSubscribed: false),
            makeMailbox(id: "mb-ab-beta-q1", name: "Q1", parentId: "mb-ab-beta", sortOrder: 10, totalEmails: 8, isSubscribed: false),
            makeMailbox(id: "mb-ab-beta-q2", name: "Q2", parentId: "mb-ab-beta", sortOrder: 10, totalEmails: 5, isSubscribed: false),
            // Standalone unsubscribed top-level user label
            makeMailbox(id: "mb-projects", name: "Projects", sortOrder: 10, totalEmails: 120, isSubscribed: false),
        ]

        let partitioned = MailboxHierarchy.partition(mailboxes)

        #expect(partitioned.systemMailboxesByRole["inbox"]?.id == "mb-inbox")
        #expect(partitioned.systemMailboxesByRole["archive"]?.id == "mb-archive")
        #expect(partitioned.systemMailboxesByRole["trash"]?.id == "mb-trash")
        #expect(partitioned.systemMailboxesByRole["junk"]?.id == "mb-spam")
        #expect(partitioned.userMailboxes.count == 7)

        let tree = MailboxHierarchy.buildTree(from: partitioned.userMailboxes)
        #expect(tree.map(\.mailbox.name) == ["AB", "Projects", "Travel"])

        let abNode = tree[0]
        #expect(abNode.id == "mb-ab")
        #expect(abNode.mailbox.isSubscribed == false)
        #expect(abNode.children.map(\.mailbox.name) == ["Alpha", "Beta"])

        let betaNode = abNode.children[1]
        #expect(betaNode.children.map(\.mailbox.name) == ["Q1", "Q2"])
    }

    @Test("Preserves sortOrder then case-insensitive name then id ordering")
    func deterministicSorting() {
        let mailboxes = [
            makeMailbox(id: "id-b", name: "zebra", sortOrder: 10, isSubscribed: false),
            makeMailbox(id: "id-a", name: "apple", sortOrder: 10, isSubscribed: false),
            makeMailbox(id: "id-c", name: "Apple", sortOrder: 10, isSubscribed: true),
            makeMailbox(id: "id-first", name: "Priority", sortOrder: 5, isSubscribed: false),
        ]

        let tree = MailboxHierarchy.buildTree(from: mailboxes)
        #expect(tree.map(\.id) == ["id-first", "id-a", "id-c", "id-b"])
    }

    @Test("Handles cycles and missing parent IDs without hiding labels")
    func cycleAndOrphanSafety() {
        let mailboxes = [
            makeMailbox(id: "mb-orphan", name: "Orphan", parentId: "mb-missing", isSubscribed: false),
            makeMailbox(id: "mb-self", name: "SelfParent", parentId: "mb-self", isSubscribed: false),
            makeMailbox(id: "mb-cycle-a", name: "CycleA", parentId: "mb-cycle-b", isSubscribed: false),
            makeMailbox(id: "mb-cycle-b", name: "CycleB", parentId: "mb-cycle-a", isSubscribed: false),
        ]

        let tree = MailboxHierarchy.buildTree(from: mailboxes)

        func collectAllIds(_ nodes: [MailboxHierarchy.TreeNode]) -> Set<String> {
            var ids = Set<String>()
            for node in nodes {
                ids.insert(node.id)
                ids.formUnion(collectAllIds(node.children))
            }
            return ids
        }

        #expect(collectAllIds(tree) == Set(["mb-orphan", "mb-self", "mb-cycle-a", "mb-cycle-b"]))
        #expect(MailboxHierarchy.descendantIds(of: "mb-cycle-a", in: mailboxes) == Set(["mb-cycle-a", "mb-cycle-b"]))
    }

    @Test("Evaluates all 4 SidebarVisibility modes and live unread/total transitions")
    func sidebarVisibilityModesAndLiveTransitions() {
        #expect(SidebarVisibility.alwaysShow.displayName == "Always show")
        #expect(SidebarVisibility.hideIfNoUnread.displayName == "Hide if no unread")
        #expect(SidebarVisibility.hideIfEmpty.displayName == "Hide if empty")
        #expect(SidebarVisibility.alwaysHide.displayName == "Always hide")

        let mailboxes = [
            makeMailbox(id: "mb-always", name: "Alpha", sidebarVisibility: .alwaysShow),
            makeMailbox(id: "mb-unread", name: "Beta", sidebarVisibility: .hideIfNoUnread),
            makeMailbox(id: "mb-empty", name: "Gamma", sidebarVisibility: .hideIfEmpty),
            makeMailbox(id: "mb-hidden", name: "Delta", sidebarVisibility: .alwaysHide),
        ]

        // All counts zero: only alwaysShow is visible; hideIfNoUnread, hideIfEmpty, alwaysHide are hidden.
        let zeroCounts: [String: MailboxHierarchy.MailboxCounts] = [
            "mb-always": .init(unreadCount: 0, totalCount: 0),
            "mb-unread": .init(unreadCount: 0, totalCount: 5),
            "mb-empty": .init(unreadCount: 0, totalCount: 0),
            "mb-hidden": .init(unreadCount: 10, totalCount: 20),
        ]
        let splitZero = MailboxHierarchy.splitByVisibility(
            userMailboxes: mailboxes,
            countsByMailboxId: zeroCounts
        )
        #expect(splitZero.visibleTree.map(\.id) == ["mb-always"])
        #expect(splitZero.hiddenTree.map(\.id) == ["mb-unread", "mb-hidden", "mb-empty"])
        #expect(splitZero.hiddenCount == 3)

        // Transition: Beta gains 1 unread and Gamma gains 1 thread; Delta stays alwaysHide despite unread > 0.
        let activeCounts: [String: MailboxHierarchy.MailboxCounts] = [
            "mb-always": .init(unreadCount: 0, totalCount: 0),
            "mb-unread": .init(unreadCount: 1, totalCount: 5),
            "mb-empty": .init(unreadCount: 0, totalCount: 1),
            "mb-hidden": .init(unreadCount: 10, totalCount: 20),
        ]
        let splitActive = MailboxHierarchy.splitByVisibility(
            userMailboxes: mailboxes,
            countsByMailboxId: activeCounts
        )
        #expect(splitActive.visibleTree.map(\.id) == ["mb-always", "mb-unread", "mb-empty"])
        #expect(splitActive.hiddenTree.map(\.id) == ["mb-hidden"])
        #expect(splitActive.hiddenCount == 1)
    }

    @Test("Preserves hidden ancestors of visible descendants without duplicating them in hiddenTree")
    func ancestorPreservationForHiddenParents() {
        let mailboxes = [
            // Hidden parent with one visible child (has unread) and one hidden child
            makeMailbox(id: "mb-root", name: "Work", sidebarVisibility: .alwaysHide),
            makeMailbox(id: "mb-child-vis", name: "Urgent", parentId: "mb-root", sidebarVisibility: .hideIfNoUnread),
            makeMailbox(id: "mb-child-hid", name: "Archive", parentId: "mb-root", sidebarVisibility: .alwaysHide),
            // Completely hidden 2-level subtree
            makeMailbox(id: "mb-hidden-root", name: "Old", sidebarVisibility: .alwaysHide),
            makeMailbox(id: "mb-hidden-leaf", name: "2020", parentId: "mb-hidden-root", sidebarVisibility: .hideIfEmpty),
        ]

        let counts: [String: MailboxHierarchy.MailboxCounts] = [
            "mb-root": .init(unreadCount: 0, totalCount: 10),
            "mb-child-vis": .init(unreadCount: 2, totalCount: 4),
            "mb-child-hid": .init(unreadCount: 0, totalCount: 6),
            "mb-hidden-root": .init(unreadCount: 0, totalCount: 0),
            "mb-hidden-leaf": .init(unreadCount: 0, totalCount: 0),
        ]

        let split = MailboxHierarchy.splitByVisibility(
            userMailboxes: mailboxes,
            countsByMailboxId: counts
        )

        // Work is preserved in visibleTree because Urgent is visible; Archive is not duplicated under Work.
        #expect(split.visibleTree.map(\.id) == ["mb-root"])
        #expect(split.visibleTree[0].children.map(\.id) == ["mb-child-vis"])

        // Hidden tree contains Archive (promoted root) and Old -> 2020 (total 3 hidden labels).
        #expect(split.hiddenTree.map(\.id) == ["mb-child-hid", "mb-hidden-root"])
        #expect(split.hiddenTree[1].children.map(\.id) == ["mb-hidden-leaf"])
        #expect(split.hiddenCount == 3)
    }
}
