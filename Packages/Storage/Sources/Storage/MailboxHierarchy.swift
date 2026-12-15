import Foundation

/// Pure, deterministic helpers for partitioning system vs. user mailboxes and
/// building a cycle-safe, sorted label/folder tree for sidebar display.
public enum MailboxHierarchy: Sendable {
    /// Result of partitioning an account's mailboxes into canonical system roles
    /// and user-created labels/folders.
    public struct PartitionResult: Equatable, Sendable {
        /// First mailbox matching each canonical system role key (`inbox`, `archive`,
        /// `drafts`, `sent`, `scheduled`, `trash`, `junk`).
        public let systemMailboxesByRole: [String: MailboxRecord]

        /// All non-system user labels/folders, including those with `isSubscribed == false`.
        public let userMailboxes: [MailboxRecord]

        public init(
            systemMailboxesByRole: [String: MailboxRecord],
            userMailboxes: [MailboxRecord]
        ) {
            self.systemMailboxesByRole = systemMailboxesByRole
            self.userMailboxes = userMailboxes
        }
    }

    /// Hierarchical node representing a user mailbox and its sorted children.
    public struct TreeNode: Identifiable, Equatable, Sendable {
        public var id: String { mailbox.id }
        public let mailbox: MailboxRecord
        public let children: [TreeNode]

        public init(mailbox: MailboxRecord, children: [TreeNode]) {
            self.mailbox = mailbox
            self.children = children
        }
    }

    /// Live thread counts used to evaluate conditional `SidebarVisibility` rules.
    public struct MailboxCounts: Equatable, Sendable {
        public let unreadCount: Int
        public let totalCount: Int

        public init(unreadCount: Int, totalCount: Int) {
            self.unreadCount = unreadCount
            self.totalCount = totalCount
        }
    }

    /// Result of splitting user mailboxes into visible vs. hidden sidebar trees.
    public struct VisibilitySplit: Equatable, Sendable {
        /// Primary visible user label tree (including hidden ancestors kept visible
        /// because at least one descendant is currently visible).
        public let visibleTree: [TreeNode]

        /// Hidden user labels organized as a cycle-safe sorted tree.
        public let hiddenTree: [TreeNode]

        /// Total number of hidden user labels across all depths of `hiddenTree`.
        public let hiddenCount: Int

        public init(visibleTree: [TreeNode], hiddenTree: [TreeNode], hiddenCount: Int) {
            self.visibleTree = visibleTree
            self.hiddenTree = hiddenTree
            self.hiddenCount = hiddenCount
        }
    }

    /// Maps a raw JMAP mailbox `role` string to one of the canonical system role keys,
    /// or returns `nil` for non-system / user mailboxes.
    public static func canonicalSystemRole(for rawRole: String?) -> String? {
        guard let normalized = rawRole?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else { return nil }

        switch normalized {
        case StorageConstants.MailboxRole.inbox:
            return StorageConstants.MailboxRole.inbox
        case StorageConstants.MailboxRole.archive:
            return StorageConstants.MailboxRole.archive
        case StorageConstants.MailboxRole.drafts:
            return StorageConstants.MailboxRole.drafts
        case StorageConstants.MailboxRole.sent:
            return StorageConstants.MailboxRole.sent
        case StorageConstants.MailboxRole.scheduled:
            return StorageConstants.MailboxRole.scheduled
        case StorageConstants.MailboxRole.trash:
            return StorageConstants.MailboxRole.trash
        case StorageConstants.MailboxRole.junk, "spam":
            return StorageConstants.MailboxRole.junk
        default:
            return nil
        }
    }

    /// Partitions `mailboxes` into canonical system mailboxes and user labels/folders.
    ///
    /// User labels/folders are included regardless of `isSubscribed`: on Fastmail,
    /// `isSubscribed` reflects IMAP subscription / sidebar visibility preferences and
    /// is frequently `false` for active user labels and entire nested sub-label trees.
    public static func partition(_ mailboxes: [MailboxRecord]) -> PartitionResult {
        var systemByRole: [String: MailboxRecord] = [:]
        var userMailboxes: [MailboxRecord] = []

        for mailbox in mailboxes {
            if let canonicalRole = canonicalSystemRole(for: mailbox.role),
               systemByRole[canonicalRole] == nil
            {
                systemByRole[canonicalRole] = mailbox
            } else {
                userMailboxes.append(mailbox)
            }
        }

        return PartitionResult(
            systemMailboxesByRole: systemByRole,
            userMailboxes: userMailboxes
        )
    }

    /// Builds a sorted, cycle-safe hierarchy from `mailboxes`.
    ///
    /// Mailboxes whose `parentId` is `nil`, self-referential, or not present in `mailboxes`
    /// become roots. Any cycle-isolated nodes are promoted to roots so no label is silently hidden.
    public static func buildTree(from mailboxes: [MailboxRecord]) -> [TreeNode] {
        let validIds = Set(mailboxes.map(\.id))
        var childrenByParent: [String?: [MailboxRecord]] = [:]

        for mailbox in mailboxes {
            let effectiveParent: String?
            if let parentId = mailbox.parentId, parentId != mailbox.id, validIds.contains(parentId) {
                effectiveParent = parentId
            } else {
                effectiveParent = nil
            }
            childrenByParent[effectiveParent, default: []].append(mailbox)
        }

        func sortMailboxes(_ list: [MailboxRecord]) -> [MailboxRecord] {
            list.sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder {
                    return lhs.sortOrder < rhs.sortOrder
                }
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.id < rhs.id
            }
        }

        var visited = Set<String>()
        func makeNode(_ mailbox: MailboxRecord) -> TreeNode? {
            guard visited.insert(mailbox.id).inserted else { return nil }
            let sortedKids = sortMailboxes(childrenByParent[mailbox.id] ?? [])
            let childNodes = sortedKids.compactMap(makeNode)
            return TreeNode(mailbox: mailbox, children: childNodes)
        }

        var roots = sortMailboxes(childrenByParent[nil] ?? []).compactMap(makeNode)

        // Promote any cycle-isolated nodes so nothing is ever silently hidden.
        for mailbox in sortMailboxes(mailboxes) where !visited.contains(mailbox.id) {
            if let node = makeNode(mailbox) {
                roots.append(node)
            }
        }

        return roots
    }

    /// Evaluates whether `mailbox` is directly visible based on its `sidebarVisibility`
    /// preference and live counts (ignoring descendant visibility).
    public static func isDirectlyVisible(
        _ mailbox: MailboxRecord,
        counts: MailboxCounts
    ) -> Bool {
        switch mailbox.sidebarVisibility {
        case .alwaysShow:
            return true
        case .hideIfNoUnread:
            return counts.unreadCount > 0
        case .hideIfEmpty:
            return counts.totalCount > 0
        case .alwaysHide:
            return false
        }
    }

    /// Splits `userMailboxes` into visible and hidden trees using each mailbox's
    /// `sidebarVisibility` and live `(unreadCount, totalCount)`.
    ///
    /// Ancestor preservation: if a hidden parent has any currently visible descendant,
    /// that ancestor is kept in `visibleTree` so visible sub-labels remain properly
    /// nested and are never orphaned.
    public static func splitByVisibility(
        userMailboxes: [MailboxRecord],
        countsByMailboxId: [String: MailboxCounts]
    ) -> VisibilitySplit {
        let byId = Dictionary(
            userMailboxes.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var visibleIds = Set<String>()
        for mailbox in userMailboxes {
            let counts = countsByMailboxId[mailbox.id] ?? MailboxCounts(
                unreadCount: mailbox.unreadThreads,
                totalCount: mailbox.totalThreads
            )
            guard isDirectlyVisible(mailbox, counts: counts) else { continue }

            var currentId: String? = mailbox.id
            while let id = currentId,
                  let record = byId[id],
                  visibleIds.insert(id).inserted
            {
                currentId = record.parentId
            }
        }

        let visibleMailboxes = userMailboxes.filter { visibleIds.contains($0.id) }
        let hiddenMailboxes = userMailboxes.filter { !visibleIds.contains($0.id) }

        return VisibilitySplit(
            visibleTree: buildTree(from: visibleMailboxes),
            hiddenTree: buildTree(from: hiddenMailboxes),
            hiddenCount: hiddenMailboxes.count
        )
    }

    /// Collects all descendant IDs of `mailboxId` in `mailboxes`, safely guarding against cycles.
    public static func descendantIds(of mailboxId: String, in mailboxes: [MailboxRecord]) -> Set<String> {
        var childrenByParent: [String: [String]] = [:]
        for mailbox in mailboxes {
            if let parentId = mailbox.parentId {
                childrenByParent[parentId, default: []].append(mailbox.id)
            }
        }

        var visited = Set<String>()
        var stack = childrenByParent[mailboxId] ?? []
        while let current = stack.popLast() {
            if visited.insert(current).inserted {
                stack.append(contentsOf: childrenByParent[current] ?? [])
            }
        }
        return visited
    }
}
