import DesignSystem
import Foundation
import GRDB
import Storage
import SyncEngine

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
        guard let canonical = MailboxHierarchy.canonicalSystemRole(for: role) else { return nil }
        return allCases.first { $0.roleKey == canonical }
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
    let hiddenUserMailboxTree: [MailboxTreeNode]
    let hiddenUserMailboxCount: Int
    let allUserMailboxes: [MailboxRecord]
    let smartViews: [SmartViewRowItem]
    let savedSearches: [SavedSearchRecord]

    static let empty = SidebarSnapshot(
        systemMailboxes: [],
        userMailboxTree: [],
        hiddenUserMailboxTree: [],
        hiddenUserMailboxCount: 0,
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
    static func load(accountId: String, in db: Database) throws -> SidebarSnapshot {
        let allMailboxes = try MailboxRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM mailboxes
                WHERE accountId = ?
                ORDER BY sortOrder ASC, name COLLATE NOCASE ASC
            """,
            arguments: [accountId]
        )

        let counts = try MailboxCounts.load(accountId: accountId, of: allMailboxes, in: db)

        let pendingScheduledCount = try EmailSubmissionRecord.fetchScheduled(accountId: accountId, in: db).count

        let localOnlyDraftCount = try Int.fetchOne(
            db,
            sql: """
                SELECT COUNT(*) FROM local_drafts
                WHERE accountId = ? AND (serverEmailId IS NULL OR serverEmailId = '')
                  AND NOT EXISTS (
                      SELECT 1 FROM pending_mutations AS send
                      WHERE send.accountId = local_drafts.accountId AND send.targetId = local_drafts.clientId
                        AND send.mutationType = 'submitEmail'
                        AND send.state IN ('queued', 'inFlight', 'needsReconcile')
                  )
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
        // Keep all user labels/folders regardless of `isSubscribed`: on Fastmail,
        // `isSubscribed` reflects IMAP subscription / sidebar visibility preferences
        // and is frequently `false` for active user labels and nested sub-label trees.
        let partitioned = MailboxHierarchy.partition(allMailboxes)
        var systemByRole: [SystemMailboxRoleOrder: MailboxRecord] = [:]
        for role in SystemMailboxRoleOrder.allCases {
            if let record = partitioned.systemMailboxesByRole[role.roleKey] {
                systemByRole[role] = record
            }
        }
        let userMailboxes = partitioned.userMailboxes

        // Build system mailboxes in strict Fastmail web order.
        var systemItems: [SystemMailboxRowItem] = []
        for role in SystemMailboxRoleOrder.allCases {
            let record = systemByRole[role]
            switch role {
            case .scheduled:
                if record != nil || pendingScheduledCount > 0 {
                    let total = record.flatMap { counts[$0.id]?.totalCount } ?? 0
                    let badge = max(pendingScheduledCount, total)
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
                    let total = counts[record.id]?.totalCount ?? 0
                    systemItems.append(
                        SystemMailboxRowItem(
                            id: record.id,
                            mailbox: record,
                            role: .drafts,
                            title: role.displayTitle(for: record),
                            systemImage: role.systemImage,
                            destination: .mailbox(id: record.id),
                            badgeCount: total + localOnlyDraftCount,
                            accessibilityID: "sidebar.mailbox.\(record.id)"
                        )
                    )
                }
            case .junk:
                if let record, record.isSubscribed {
                    systemItems.append(
                        SystemMailboxRowItem(
                            id: record.id,
                            mailbox: record,
                            role: .junk,
                            title: role.displayTitle(for: record),
                            systemImage: role.systemImage,
                            destination: .mailbox(id: record.id),
                            badgeCount: counts[record.id]?.unreadCount ?? 0,
                            accessibilityID: "sidebar.mailbox.\(record.id)"
                        )
                    )
                }
            default:
                if let record {
                    systemItems.append(
                        SystemMailboxRowItem(
                            id: record.id,
                            mailbox: record,
                            role: role,
                            title: role.displayTitle(for: record),
                            systemImage: role.systemImage,
                            destination: .mailbox(id: record.id),
                            badgeCount: counts[record.id]?.unreadCount ?? 0,
                            accessibilityID: "sidebar.mailbox.\(record.id)"
                        )
                    )
                }
            }
        }

        // Build nested visible & hidden user Labels / Folders trees.
        let visibilitySplit = MailboxHierarchy.splitByVisibility(
            userMailboxes: userMailboxes,
            countsByMailboxId: counts
        )
        let userTree = mapTreeNodes(visibilitySplit.visibleTree, counts: counts)
        let hiddenUserTree = mapTreeNodes(visibilitySplit.hiddenTree, counts: counts)

        // Smart Views list only stored mail, so only Pinned, which is stored whole, has a figure.
        let pinnedCount = try SmartViewCoverage.of(.pinned, accountId: accountId, in: db) == .everything
            ? try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM thread_mailbox_summaries WHERE accountId = ? AND mailboxId = ?",
                arguments: [accountId, SmartView.pinned.mailboxId]
            ) ?? 0
            : 0
        let smartViews = SmartView.allCases.map { smart in
            return SmartViewRowItem(
                smartView: smart,
                title: SidebarSnapshot.smartViewDisplayTitle(smart),
                systemImage: smart.systemImage,
                count: smart == .pinned ? pinnedCount : 0
            )
        }

        return SidebarSnapshot(
            systemMailboxes: systemItems,
            userMailboxTree: userTree,
            hiddenUserMailboxTree: hiddenUserTree,
            hiddenUserMailboxCount: visibilitySplit.hiddenCount,
            allUserMailboxes: userMailboxes,
            smartViews: smartViews,
            savedSearches: savedSearches
        )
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

    /// Persists a local `SidebarVisibility` preference for `mailboxId`.
    static func updateSidebarVisibility(
        _ visibility: SidebarVisibility,
        for mailboxId: String,
        accountId: String,
        in writer: any DatabaseWriter
    ) async throws {
        try await writer.write { db in
            try MailboxRecord.updateSidebarVisibility(
                visibility,
                accountId: accountId,
                mailboxId: mailboxId,
                in: db
            )
        }
    }

    /// Collects all descendant IDs of `mailboxId` to prevent parenting cycles when moving a label/folder.
    static func descendantIds(of mailboxId: String, in mailboxes: [MailboxRecord]) -> Set<String> {
        MailboxHierarchy.descendantIds(of: mailboxId, in: mailboxes)
    }

    private static func mapTreeNodes(
        _ nodes: [MailboxHierarchy.TreeNode],
        counts: [String: MailboxCounts.Counts]
    ) -> [MailboxTreeNode] {
        nodes.map { node in
            let mb = node.mailbox
            return MailboxTreeNode(
                id: mb.id,
                mailbox: mb,
                unreadCount: counts[mb.id]?.unreadCount ?? 0,
                totalCount: counts[mb.id]?.totalCount ?? 0,
                colorToken: MailboxColorResolver.labelColor(for: mb),
                children: mapTreeNodes(node.children, counts: counts)
            )
        }
    }
}

/// How much of what a Smart View matches is stored, and so listed. The lists can't load more.
enum SmartViewCoverage: Equatable {
    case everything
    case storedOnly

    /// Pinned mail is fetched whatever its age (`EagerSyncPolicy`), but only so much of the older part.
    static func of(_ smartView: SmartView, accountId: String, in db: Database) throws -> SmartViewCoverage {
        guard smartView == .pinned,
              try MailboxHistory.reach(accountId: accountId, mailboxId: smartView.mailboxId, in: db) == .everything
        else { return .storedOnly }
        return .everything
    }

    /// What to say at the end of a list that may not have all it matches.
    static func footer(for smartView: SmartView) -> String {
        let (kind, query) = switch smartView {
        case .unread: ("unread mail", "is:unread")
        case .pinned: ("pinned mail", "is:pinned")
        case .attachments: ("mail with attachments", "has:attachment")
        }
        return "Only \(kind) stored on this device. Search \(query) to find older mail."
    }
}
