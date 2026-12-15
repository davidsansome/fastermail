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
