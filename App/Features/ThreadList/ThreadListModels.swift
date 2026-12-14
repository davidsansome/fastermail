import DesignSystem
import Foundation
import GRDB
import Storage
import SyncEngine

/// Diffable data source sections for the 120Hz thread list.
enum ThreadListSection: Int, Hashable, Sendable {
    case pinned = 0
    case messages = 1

    var title: String {
        switch self {
        case .pinned: "Pinned"
        case .messages: "Messages"
        }
    }
}

/// Compact colored label badge displayed on a thread row.
struct ThreadLabelBadge: Hashable, Sendable, Identifiable {
    let id: String
    let name: String
    let colorToken: LabelColorToken
}

/// Immutable value model backing each UIKit `ThreadListCell`.
struct ThreadRowModel: Hashable, Sendable, Identifiable {
    var id: String { threadId }
    let threadId: String
    let latestEmailId: String
    let senderText: String
    let subject: String
    let preview: String
    let timestampText: String
    let latestReceivedAt: Double
    let messageCount: Int
    let unreadCount: Int
    let isUnread: Bool
    let isPinned: Bool
    let hasAttachment: Bool
    let labels: [ThreadLabelBadge]
    let allMailboxIds: [String]
}

/// Swipe configuration snapshot passed from `AppSettings` into the UIKit collection controller.
struct ThreadListSwipeConfig: Equatable, Sendable {
    let leading: SwipeAction
    let trailingPrimary: SwipeAction
    let trailingSecondary: SwipeAction
    let isTrashOrJunk: Bool
}

/// Resolved metadata for the currently selected `SidebarDestination`.
struct ResolvedDestinationInfo: Equatable, Sendable {
    let title: String
    let mailboxId: String?
    let mailboxRole: String?
    let savedSearch: SavedSearchRecord?
    let isScheduled: Bool
    let isRealMailbox: Bool

    var isTrash: Bool {
        mailboxRole?.lowercased() == StorageConstants.MailboxRole.trash
    }

    var isJunk: Bool {
        mailboxRole?.lowercased() == StorageConstants.MailboxRole.junk
    }

    var isTrashOrJunk: Bool {
        isTrash || isJunk
    }
}

/// Snapshot of an email's mailbox memberships before Archive/Delete so Undo can restore cleanly.
struct EmailMailboxUndoSnapshot: Sendable {
    let emailId: String
    let previousMailboxIds: Set<String>
}

/// Fast, cached compact timestamp formatter matching Fastmail's thread list density.
enum ThreadDateFormatter {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static let monthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d")
        return f
    }()

    private static let monthDayYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d, yyyy")
        return f
    }()

    @MainActor
    static func format(timestamp: Double, referenceDate: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: referenceDate) {
            return timeFormatter.string(from: date)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: referenceDate),
           calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: referenceDate) {
            return monthDayFormatter.string(from: date)
        }
        return monthDayYearFormatter.string(from: date)
    }
}

/// Local SQLite data queries for `ThreadListView` using `ThreadSummaryProjector` keyset pagination.
enum ThreadListDataLoader {
    private static let projector = ThreadSummaryProjector()

    /// Resolves destination title, backing mailbox ID, role, and SavedSearch record in one fast read.
    static func resolveDestination(
        _ destination: SidebarDestination?,
        accountId: String,
        from reader: any DatabaseReader
    ) throws -> ResolvedDestinationInfo {
        try reader.read { db in
            switch destination {
            case .mailbox(let id):
                let record = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, id]
                )
                let role = record?.role?.lowercased()
                let isSched = role == StorageConstants.MailboxRole.scheduled
                return ResolvedDestinationInfo(
                    title: record?.name ?? "Mailbox",
                    mailboxId: id,
                    mailboxRole: role,
                    savedSearch: nil,
                    isScheduled: isSched,
                    isRealMailbox: !isSched
                )

            case .smartView(let smart):
                let title: String
                switch smart {
                case .unread: title = "Unread"
                case .pinned: title = "Pinned"
                case .attachments: title = "With Attachments"
                }
                return ResolvedDestinationInfo(
                    title: title,
                    mailboxId: smart.mailboxId,
                    mailboxRole: nil,
                    savedSearch: nil,
                    isScheduled: false,
                    isRealMailbox: false
                )

            case .savedSearch(let id):
                let saved = try SavedSearchRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM saved_searches WHERE accountId = ? AND id = ?",
                    arguments: [accountId, id]
                )
                return ResolvedDestinationInfo(
                    title: saved?.name ?? "Saved Search",
                    mailboxId: nil,
                    mailboxRole: nil,
                    savedSearch: saved,
                    isScheduled: false,
                    isRealMailbox: false
                )

            case .scheduled:
                let schedMailbox = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                    arguments: [accountId, StorageConstants.MailboxRole.scheduled]
                )
                return ResolvedDestinationInfo(
                    title: schedMailbox?.name ?? "Scheduled",
                    mailboxId: schedMailbox?.id,
                    mailboxRole: StorageConstants.MailboxRole.scheduled,
                    savedSearch: nil,
                    isScheduled: true,
                    isRealMailbox: false
                )

            case .none:
                let inbox = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                    arguments: [accountId, StorageConstants.MailboxRole.inbox]
                )
                return ResolvedDestinationInfo(
                    title: inbox?.name ?? "Inbox",
                    mailboxId: inbox?.id,
                    mailboxRole: StorageConstants.MailboxRole.inbox,
                    savedSearch: nil,
                    isScheduled: false,
                    isRealMailbox: inbox != nil
                )
            }
        }
    }

    /// Fetches a keyset-paginated page of thread summaries directly from local SQLite (< 15ms).
    @MainActor
    static func fetchPage(
        accountId: String,
        mailboxId: String,
        after cursor: ThreadPageCursor?,
        limit: Int = 50,
        from reader: any DatabaseReader
    ) throws -> (rows: [ThreadRowModel], nextCursor: ThreadPageCursor?, hasMore: Bool) {
        let (page, userMailboxMap) = try reader.read { db -> (ThreadPage, [String: MailboxRecord]) in
            let page = try projector.fetchThreadPage(
                accountId: accountId,
                mailboxId: mailboxId,
                after: cursor,
                limit: limit,
                in: db
            )
            let userMailboxes = try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND (role IS NULL OR role = '')",
                arguments: [accountId]
            )
            let lookup = Dictionary(uniqueKeysWithValues: userMailboxes.map { ($0.id, $0) })
            return (page, lookup)
        }

        let now = Date()
        let rows = page.items.map { summary in
            makeRowModel(
                from: summary,
                currentMailboxId: mailboxId,
                userMailboxes: userMailboxMap,
                referenceDate: now
            )
        }
        return (rows, page.nextCursor, page.hasMore)
    }

    /// Converts `HybridSearchItem` results (from Saved Search) into `ThreadRowModel` rows.
    @MainActor
    static func rowsFromSearchItems(
        _ items: [HybridSearchItem],
        accountId: String,
        from reader: any DatabaseReader
    ) -> [ThreadRowModel] {
        guard !items.isEmpty else { return [] }
        let threadIds = Array(Set(items.map(\.email.threadId)))

        let (summaryByThread, userMailboxes) = (try? reader.read { db -> ([String: ThreadMailboxSummaryRecord], [String: MailboxRecord]) in
            let userMbs = try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND (role IS NULL OR role = '')",
                arguments: [accountId]
            )
            let mbMap = Dictionary(uniqueKeysWithValues: userMbs.map { ($0.id, $0) })

            var summaryMap: [String: ThreadMailboxSummaryRecord] = [:]
            if !threadIds.isEmpty {
                let placeholders = Array(repeating: "?", count: threadIds.count).joined(separator: ", ")
                var args: [any DatabaseValueConvertible] = [accountId]
                args.append(contentsOf: threadIds)
                let summaries = try ThreadMailboxSummaryRecord.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM thread_mailbox_summaries
                        WHERE accountId = ? AND threadId IN (\(placeholders))
                        ORDER BY latestReceivedAt DESC
                    """,
                    arguments: StatementArguments(args)
                )
                for summary in summaries where summaryMap[summary.threadId] == nil {
                    summaryMap[summary.threadId] = summary
                }
            }
            return (summaryMap, mbMap)
        }) ?? ([:], [:])

        let now = Date()
        var seenThreads = Set<String>()
        var result: [ThreadRowModel] = []

        for item in items {
            let email = item.email
            guard seenThreads.insert(email.threadId).inserted else { continue }

            if let summary = summaryByThread[email.threadId] {
                result.append(
                    makeRowModel(
                        from: summary,
                        currentMailboxId: nil,
                        userMailboxes: userMailboxes,
                        referenceDate: now
                    )
                )
            } else {
                let senders = email.parsedFrom.map(\.displayName)
                let senderText = senders.isEmpty ? "Unknown Sender" : senders.prefix(3).joined(separator: ", ")
                let mailboxIds = Array(email.parsedMailboxIds).sorted()
                let badges = labelBadges(
                    for: mailboxIds,
                    excluding: nil,
                    userMailboxes: userMailboxes
                )
                result.append(
                    ThreadRowModel(
                        threadId: email.threadId,
                        latestEmailId: email.id,
                        senderText: senderText,
                        subject: email.subject.isEmpty ? "(No Subject)" : email.subject,
                        preview: email.preview,
                        timestampText: ThreadDateFormatter.format(timestamp: email.receivedAt, referenceDate: now),
                        latestReceivedAt: email.receivedAt,
                        messageCount: 1,
                        unreadCount: email.isUnread ? 1 : 0,
                        isUnread: email.isUnread,
                        isPinned: email.isPinned,
                        hasAttachment: email.hasAttachment,
                        labels: badges,
                        allMailboxIds: mailboxIds
                    )
                )
            }
        }
        return result
    }

    /// Fetches all email IDs belonging to the specified threads along with their current mailbox memberships.
    static func snapshotEmails(
        accountId: String,
        threadIds: [String],
        from reader: any DatabaseReader
    ) throws -> [EmailMailboxUndoSnapshot] {
        guard !threadIds.isEmpty else { return [] }
        return try reader.read { db in
            let placeholders = Array(repeating: "?", count: threadIds.count).joined(separator: ", ")
            var args: [any DatabaseValueConvertible] = [accountId]
            args.append(contentsOf: threadIds)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, mailboxIdsJson
                    FROM emails
                    WHERE accountId = ? AND threadId IN (\(placeholders))
                """,
                arguments: StatementArguments(args)
            )
            return rows.map { row in
                let emailId: String = row["id"]
                let mbJson: String = row["mailboxIdsJson"]
                return EmailMailboxUndoSnapshot(
                    emailId: emailId,
                    previousMailboxIds: StorageJSON.parseMailboxIDs(from: mbJson)
                )
            }
        }
    }

    @MainActor
    private static func makeRowModel(
        from summary: ThreadMailboxSummaryRecord,
        currentMailboxId: String?,
        userMailboxes: [String: MailboxRecord],
        referenceDate: Date
    ) -> ThreadRowModel {
        let names = summary.parsedParticipants.map(\.displayName)
        let senderText = names.isEmpty ? "Unknown Sender" : names.prefix(3).joined(separator: ", ")
        let mailboxIds = summary.parsedMailboxIds
        let badges = labelBadges(
            for: mailboxIds,
            excluding: currentMailboxId,
            userMailboxes: userMailboxes
        )

        return ThreadRowModel(
            threadId: summary.threadId,
            latestEmailId: summary.latestEmailId,
            senderText: senderText,
            subject: summary.subject.isEmpty ? "(No Subject)" : summary.subject,
            preview: summary.preview,
            timestampText: ThreadDateFormatter.format(timestamp: summary.latestReceivedAt, referenceDate: referenceDate),
            latestReceivedAt: summary.latestReceivedAt,
            messageCount: summary.messageCount,
            unreadCount: summary.unreadCount,
            isUnread: summary.isUnread,
            isPinned: summary.isPinned,
            hasAttachment: summary.hasAttachment,
            labels: badges,
            allMailboxIds: mailboxIds
        )
    }

    private static func labelBadges(
        for mailboxIds: [String],
        excluding currentMailboxId: String?,
        userMailboxes: [String: MailboxRecord]
    ) -> [ThreadLabelBadge] {
        mailboxIds
            .compactMap { mbId -> MailboxRecord? in
                guard mbId != currentMailboxId else { return nil }
                return userMailboxes[mbId]
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { mb in
                ThreadLabelBadge(
                    id: mb.id,
                    name: mb.name,
                    colorToken: MailboxColorResolver.labelColor(for: mb)
                )
            }
    }
}
