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
        isSubscribed: Bool = true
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
            isSubscribed: isSubscribed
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
}
