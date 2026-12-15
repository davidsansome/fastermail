import DesignSystem
import Foundation
import GRDB
import Storage

/// Resolves a deterministic or user-selected `LabelColorToken` for any `MailboxRecord`.
/// Uses exclusively `ThemePalette` tokens with zero hardcoded color values.
enum MailboxColorResolver {
    static func labelColor(for mailbox: MailboxRecord) -> LabelColorToken {
        if let raw = mailbox.localColor?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let exact = ThemePalette.labelColor(id: raw.lowercased())
        {
            return exact
        }
        let seed = mailbox.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ThemePalette.labelColor(for: seed.isEmpty ? mailbox.id : seed)
    }

    static func systemIcon(for role: String?) -> String {
        switch role?.lowercased() {
        case StorageConstants.MailboxRole.inbox:
            return "tray"
        case StorageConstants.MailboxRole.archive:
            return "archivebox"
        case StorageConstants.MailboxRole.drafts:
            return "doc.text"
        case StorageConstants.MailboxRole.sent:
            return "paperplane"
        case StorageConstants.MailboxRole.scheduled:
            return "clock"
        case StorageConstants.MailboxRole.junk, "spam":
            return "exclamationmark.octagon"
        case StorageConstants.MailboxRole.trash:
            return "trash"
        default:
            return "folder"
        }
    }
}

/// Canonical Fastmail web system mailbox ordering.
enum SystemMailboxRoleOrder: Int, CaseIterable, Hashable, Sendable {
    case inbox = 0
    case archive = 1
    case drafts = 2
    case sent = 3
    case scheduled = 4
    case trash = 5
    case junk = 6

    var roleKey: String {
        switch self {
        case .inbox: StorageConstants.MailboxRole.inbox
        case .archive: StorageConstants.MailboxRole.archive
        case .drafts: StorageConstants.MailboxRole.drafts
        case .sent: StorageConstants.MailboxRole.sent
        case .scheduled: StorageConstants.MailboxRole.scheduled
        case .trash: StorageConstants.MailboxRole.trash
        case .junk: StorageConstants.MailboxRole.junk
        }
    }

    var defaultTitle: String {
        switch self {
        case .inbox: "Inbox"
        case .archive: "All Mail"
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .scheduled: "Scheduled"
        case .trash: "Trash"
        case .junk: "Spam"
        }
    }

    func displayTitle(for record: MailboxRecord?) -> String {
        switch self {
        case .archive:
            return "All Mail"
        case .junk:
            return "Spam"
        default:
            let trimmed = record?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? defaultTitle : trimmed
        }
    }

    var systemImage: String {
        MailboxColorResolver.systemIcon(for: roleKey)
    }

    static func from(role: String?) -> SystemMailboxRoleOrder? {
        guard let normalized = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else { return nil }
        if normalized == "spam" {
            return .junk
        }
        return allCases.first { $0.roleKey == normalized }
    }
}

/// Display row for a system mailbox in Fastmail order.
struct SystemMailboxRowItem: Identifiable, Equatable, Sendable {
    let id: String
    let mailbox: MailboxRecord?
    let role: SystemMailboxRoleOrder
    let title: String
    let systemImage: String
    let destination: SidebarDestination
    let badgeCount: Int
    let accessibilityID: String
}

/// Hierarchical node for user-created Labels / Folders.
struct MailboxTreeNode: Identifiable, Equatable, Sendable {
    let id: String
    let mailbox: MailboxRecord
    let unreadCount: Int
    let totalCount: Int
    let colorToken: LabelColorToken
    let children: [MailboxTreeNode]
}

/// Flattened row used to render a collapsible tree inside SwiftUI `List`.
struct FlattenedMailboxTreeItem: Identifiable, Equatable, Sendable {
    var id: String { node.id }
    let node: MailboxTreeNode
    let depth: Int
    var hasChildren: Bool { !node.children.isEmpty }
}

/// Display row for a built-in Smart View with live count.
struct SmartViewRowItem: Identifiable, Hashable, Sendable {
    var id: String { smartView.id }
    let smartView: SmartView
    let title: String
    let systemImage: String
    let count: Int
}

/// Complete snapshot of all data rendered by `SidebarView`.
struct SidebarSnapshot: Equatable, Sendable {
    let systemMailboxes: [SystemMailboxRowItem]
    let userMailboxTree: [MailboxTreeNode]
    let allUserMailboxes: [MailboxRecord]
    let smartViews: [SmartViewRowItem]
    let savedSearches: [SavedSearchRecord]

    static let empty = SidebarSnapshot(
        systemMailboxes: [],
        userMailboxTree: [],
        allUserMailboxes: [],
        smartViews: SmartView.allCases.map {
            SmartViewRowItem(
                smartView: $0,
                title: Self.smartViewDisplayTitle($0),
                systemImage: $0.systemImage,
                count: 0
            )
        },
        savedSearches: []
    )

    static func smartViewDisplayTitle(_ smart: SmartView) -> String {
        switch smart {
        case .unread: "Unread"
        case .pinned: "Pinned"
        case .attachments: "With Attachments"
        }
    }
}

/// Fast local SQLite reader producing a `SidebarSnapshot` in a single read transaction.
enum SidebarDataLoader {
    private struct SummaryCounts: FetchableRecord, Decodable {
        let mailboxId: String
        let totalCount: Int
        let unreadCount: Int
    }

    static func load(accountId: String, from reader: any DatabaseReader) async throws -> SidebarSnapshot {
        try await reader.read { db in
            let allMailboxes = try MailboxRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM mailboxes
                    WHERE accountId = ?
                    ORDER BY sortOrder ASC, name COLLATE NOCASE ASC
                """,
                arguments: [accountId]
            )

            let summaryRows = try SummaryCounts.fetchAll(
                db,
                sql: """
                    SELECT mailboxId,
                           COUNT(*) AS totalCount,
                           COALESCE(SUM(CASE WHEN isUnread = 1 THEN 1 ELSE 0 END), 0) AS unreadCount
                    FROM thread_mailbox_summaries
                    WHERE accountId = ?
                    GROUP BY mailboxId
                """,
                arguments: [accountId]
            )
            let countsByMailbox = Dictionary(uniqueKeysWithValues: summaryRows.map { ($0.mailboxId, $0) })

            let pendingScheduledCount = try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM email_submissions
                    WHERE accountId = ? AND undoStatus = ?
                """,
                arguments: [accountId, SubmissionUndoStatus.pending.rawValue]
            ) ?? 0

            let localOnlyDraftCount = try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM local_drafts
                    WHERE accountId = ? AND (serverEmailId IS NULL OR serverEmailId = '')
                """,
                arguments: [accountId]
            ) ?? 0

            let savedSearches = try SavedSearchRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM saved_searches
                    WHERE accountId = ?
                    ORDER BY sortOrder ASC, createdAt DESC
                """,
                arguments: [accountId]
            )

            // Partition system mailboxes vs non-system user labels/folders.
            // Keep every subscribed user mailbox plus every cycle-safe ancestor of a
            // subscribed user mailbox so parent labels with subscribed sub-labels remain
            // visible in the hierarchy instead of vanishing and orphaning their children.
            var systemByRole: [SystemMailboxRoleOrder: MailboxRecord] = [:]
            var allNonSystemMailboxes: [MailboxRecord] = []

            for mailbox in allMailboxes {
                if let sysRole = SystemMailboxRoleOrder.from(role: mailbox.role),
                   systemByRole[sysRole] == nil
                {
                    systemByRole[sysRole] = mailbox
                } else {
                    allNonSystemMailboxes.append(mailbox)
                }
            }

            let nonSystemById = Dictionary(
                allNonSystemMailboxes.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var visibleUserIds = Set<String>()
            for mailbox in allNonSystemMailboxes where mailbox.isSubscribed {
                var currentId: String? = mailbox.id
                while let id = currentId,
                      let record = nonSystemById[id],
                      visibleUserIds.insert(id).inserted
                {
                    currentId = record.parentId
                }
            }
            let userMailboxes = allNonSystemMailboxes.filter { visibleUserIds.contains($0.id) }

            // Build system mailboxes in strict Fastmail web order.
            var systemItems: [SystemMailboxRowItem] = []
            for role in SystemMailboxRoleOrder.allCases {
                let record = systemByRole[role]
                switch role {
                case .scheduled:
                    if record != nil || pendingScheduledCount > 0 {
                        let summaryTotal = record.flatMap { countsByMailbox[$0.id]?.totalCount } ?? 0
                        let badge = max(pendingScheduledCount, summaryTotal)
                        systemItems.append(
                            SystemMailboxRowItem(
                                id: record?.id ?? "system.scheduled",
                                mailbox: record,
                                role: .scheduled,
                                title: role.displayTitle(for: record),
                                systemImage: role.systemImage,
                                destination: .scheduled,
                                badgeCount: badge,
                                accessibilityID: "sidebar.scheduled"
                            )
                        )
                    }
                case .drafts:
                    if let record {
                        let summaryTotal = countsByMailbox[record.id]?.totalCount ?? record.totalThreads
                        systemItems.append(
                            SystemMailboxRowItem(
                                id: record.id,
                                mailbox: record,
                                role: .drafts,
                                title: role.displayTitle(for: record),
                                systemImage: role.systemImage,
                                destination: .mailbox(id: record.id),
                                badgeCount: summaryTotal + localOnlyDraftCount,
                                accessibilityID: "sidebar.mailbox.\(record.id)"
                            )
                        )
                    }
                case .junk:
                    if let record, record.isSubscribed {
                        let liveUnread: Int
                        if let stats = countsByMailbox[record.id] {
                            liveUnread = stats.unreadCount
                        } else if summaryRows.isEmpty {
                            liveUnread = record.unreadThreads
                        } else {
                            liveUnread = 0
                        }
                        systemItems.append(
                            SystemMailboxRowItem(
                                id: record.id,
                                mailbox: record,
                                role: .junk,
                                title: role.displayTitle(for: record),
                                systemImage: role.systemImage,
                                destination: .mailbox(id: record.id),
                                badgeCount: liveUnread,
                                accessibilityID: "sidebar.mailbox.\(record.id)"
                            )
                        )
                    }
                default:
                    if let record {
                        let liveUnread: Int
                        if let stats = countsByMailbox[record.id] {
                            liveUnread = stats.unreadCount
                        } else if summaryRows.isEmpty {
                            liveUnread = record.unreadThreads
                        } else {
                            liveUnread = 0
                        }
                        systemItems.append(
                            SystemMailboxRowItem(
                                id: record.id,
                                mailbox: record,
                                role: role,
                                title: role.displayTitle(for: record),
                                systemImage: role.systemImage,
                                destination: .mailbox(id: record.id),
                                badgeCount: liveUnread,
                                accessibilityID: "sidebar.mailbox.\(record.id)"
                            )
                        )
                    }
                }
            }

            // Build nested user Labels / Folders tree.
            let userTree = buildUserTree(
                mailboxes: userMailboxes,
                countsByMailbox: countsByMailbox,
                hasSummaryData: !summaryRows.isEmpty
            )

            // Build Smart Views with live counts.
            let smartViews = SmartView.allCases.map { smart in
                let count = countsByMailbox[smart.mailboxId]?.totalCount ?? 0
                return SmartViewRowItem(
                    smartView: smart,
                    title: SidebarSnapshot.smartViewDisplayTitle(smart),
                    systemImage: smart.systemImage,
                    count: count
                )
            }

            return SidebarSnapshot(
                systemMailboxes: systemItems,
                userMailboxTree: userTree,
                allUserMailboxes: userMailboxes,
                smartViews: smartViews,
                savedSearches: savedSearches
            )
        }
    }

    /// Flattens a tree honoring `expandedIds` into an ordered list with nesting depth.
    static func flatten(
        nodes: [MailboxTreeNode],
        expandedIds: Set<String>,
        depth: Int = 0
    ) -> [FlattenedMailboxTreeItem] {
        var result: [FlattenedMailboxTreeItem] = []
        for node in nodes {
            result.append(FlattenedMailboxTreeItem(node: node, depth: depth))
            if !node.children.isEmpty && expandedIds.contains(node.id) {
                result.append(contentsOf: flatten(nodes: node.children, expandedIds: expandedIds, depth: depth + 1))
            }
        }
        return result
    }

    /// Collects all descendant IDs of `mailboxId` to prevent parenting cycles when moving a label/folder.
    static func descendantIds(of mailboxId: String, in mailboxes: [MailboxRecord]) -> Set<String> {
        var childrenByParent: [String: [String]] = [:]
        for mb in mailboxes {
            if let parentId = mb.parentId {
                childrenByParent[parentId, default: []].append(mb.id)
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

    private static func buildUserTree(
        mailboxes: [MailboxRecord],
        countsByMailbox: [String: SummaryCounts],
        hasSummaryData: Bool
    ) -> [MailboxTreeNode] {
        let userIds = Set(mailboxes.map(\.id))
        var childrenByParent: [String?: [MailboxRecord]] = [:]

        for mb in mailboxes {
            let effectiveParent: String?
            if let parentId = mb.parentId, parentId != mb.id, userIds.contains(parentId) {
                effectiveParent = parentId
            } else {
                effectiveParent = nil
            }
            childrenByParent[effectiveParent, default: []].append(mb)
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
        func makeNode(_ mb: MailboxRecord) -> MailboxTreeNode? {
            guard visited.insert(mb.id).inserted else { return nil }
            let sortedKids = sortMailboxes(childrenByParent[mb.id] ?? [])
            let childNodes = sortedKids.compactMap(makeNode)
            let stats = countsByMailbox[mb.id]
            let unread = stats?.unreadCount ?? (hasSummaryData ? 0 : mb.unreadThreads)
            let total = stats?.totalCount ?? (hasSummaryData ? 0 : mb.totalThreads)
            return MailboxTreeNode(
                id: mb.id,
                mailbox: mb,
                unreadCount: unread,
                totalCount: total,
                colorToken: MailboxColorResolver.labelColor(for: mb),
                children: childNodes
            )
        }

        var roots = sortMailboxes(childrenByParent[nil] ?? []).compactMap(makeNode)

        // Promote any cycle-isolated nodes so nothing is ever silently hidden.
        for mb in sortMailboxes(mailboxes) where !visited.contains(mb.id) {
            if let node = makeNode(mb) {
                roots.append(node)
            }
        }
        return roots
    }
}
