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

/// Distinguishes the bottom thread-list loading pill between loading/syncing mail
/// and paginating older remote history beyond the local SQLite window.
enum ThreadListLoadingBannerState: Equatable, Sendable {
    case loading(SyncProgress?)
    case loadingOlderMail(SyncProgress?)

    var baseTitle: String {
        switch self {
        case .loading:
            return "Loading"
        case .loadingOlderMail:
            return "Loading older mail"
        }
    }

    var progress: SyncProgress? {
        switch self {
        case .loading(let value), .loadingOlderMail(let value):
            guard let value, value.total > 0 else { return nil }
            return value
        }
    }

    /// Formatted determinate count string (e.g. `"42/146"`, `"42/146+"`, `"150/1,240"`).
    var formattedCount: String? {
        guard let progress else { return nil }
        let completed = Self.formatInteger(min(progress.completed, progress.total))
        let total = Self.formatInteger(progress.total)
        let suffix = progress.hasMore ? "+" : ""
        return "\(completed)/\(total)\(suffix)"
    }

    var title: String {
        if let formattedCount {
            return "\(baseTitle) · \(formattedCount)"
        }
        return "\(baseTitle)…"
    }

    var accessibilityIdentifier: String {
        switch self {
        case .loading:
            return "threadList.loadingNew"
        case .loadingOlderMail:
            return "threadList.loadingOlder"
        }
    }

    private static func formatInteger(_ value: Int) -> String {
        value.formatted(.number.grouping(.automatic))
    }

    static func resolve(
        syncStatus: SyncStatus,
        isLoadingOlderRemote: Bool,
        isPullToRefreshing: Bool,
        hasCachedRows: Bool,
        cachedRowCount: Int = 0,
        mailboxTotalThreads: Int? = nil,
        syncingBannerVisible: Bool = true
    ) -> ThreadListLoadingBannerState? {
        if !isPullToRefreshing {
            switch syncStatus {
            case .bootstrapping(let completed, let total):
                let progress = total > 0 ? SyncProgress(completed: completed, total: total) : nil
                return .loading(progress)
            case .syncing(let progress):
                if !hasCachedRows || syncingBannerVisible {
                    let validProgress = (progress?.total ?? 0) > 0 ? progress : nil
                    return .loading(validProgress)
                }
            case .idle, .listening, .offline, .failed:
                break
            }
        }
        if isLoadingOlderRemote {
            if hasCachedRows {
                let olderProgress: SyncProgress?
                if let total = mailboxTotalThreads, total > 0, cachedRowCount < total {
                    olderProgress = SyncProgress(
                        completed: cachedRowCount,
                        total: total
                    )
                } else {
                    olderProgress = nil
                }
                return .loadingOlderMail(olderProgress)
            }
            return .loading(nil)
        }
        return nil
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
    let avatarInitials: String
    let avatarColorToken: LabelColorToken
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

/// Deterministic monogram & color helpers for message list sender avatars,
/// aligned with `MessageCardView`'s `ThemePalette.labelColor(for:)` palette.
enum ThreadSenderAvatar {
    /// Returns the stable color key for a sender (matching `MessageCardView`'s `senderDisplayName`).
    static func colorKey(for address: EmailAddressValue?) -> String {
        guard let address else { return "Unknown Sender" }
        let trimmed = address.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown Sender" : trimmed
    }

    /// Returns the deterministic `LabelColorToken` for the primary sender.
    static func colorToken(for address: EmailAddressValue?) -> LabelColorToken {
        ThemePalette.labelColor(for: colorKey(for: address))
    }

    /// Derives 1–2 crisp uppercase initials from the primary sender's display name,
    /// falling back to the email local part (before `@` and `+` tag) when display name is empty.
    static func initials(for address: EmailAddressValue?) -> String {
        guard let address else { return "?" }

        let trimmedName = (address.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let source: String
        if !trimmedName.isEmpty {
            source = trimmedName
        } else {
            let trimmedEmail = address.email.trimmingCharacters(in: .whitespacesAndNewlines)
            let localPart = trimmedEmail.split(separator: "@", maxSplits: 1).first.map(String.init) ?? trimmedEmail
            let baseLocal = localPart.split(separator: "+", maxSplits: 1).first.map(String.init) ?? localPart
            source = baseLocal.isEmpty ? localPart : baseLocal
        }

        guard !source.isEmpty else { return "?" }

        let tokens = source
            .split(whereSeparator: { ch in
                ch.isWhitespace || "._-+/,;:\"'()[]<>".contains(ch)
            })
            .compactMap { substring -> Character? in
                substring.first(where: { $0.isLetter || $0.isNumber })
            }

        if tokens.count >= 2, let first = tokens.first, let last = tokens.last {
            return "\(first)\(last)".uppercased()
        }
        if let first = tokens.first {
            return String(first).uppercased()
        }
        if let fallback = source.first(where: { !$0.isWhitespace }) {
            return String(fallback).uppercased()
        }
        return "?"
    }
}

/// Swipe configuration snapshot passed from `AppSettings` into the UIKit collection controller.
struct ThreadListSwipeConfig: Equatable, Sendable {
    let leading: SwipeAction
    let trailingPrimary: SwipeAction
    let trailingSecondary: SwipeAction
    let isTrashOrJunk: Bool
    let canArchive: Bool
}

/// Resolved metadata for the currently selected `SidebarDestination`.
struct ResolvedDestinationInfo: Equatable, Sendable {
    let title: String
    let mailboxId: String?
    let mailboxRole: String?
    let savedSearch: SavedSearchRecord?
    let isScheduled: Bool
    let isRealMailbox: Bool
    let totalThreads: Int?
    /// What a list that may not have all it matches says at its end.
    let coverageNote: String?

    init(
        title: String,
        mailboxId: String?,
        mailboxRole: String?,
        savedSearch: SavedSearchRecord?,
        isScheduled: Bool,
        isRealMailbox: Bool,
        totalThreads: Int? = nil,
        coverageNote: String? = nil
    ) {
        self.title = title
        self.mailboxId = mailboxId
        self.mailboxRole = mailboxRole
        self.savedSearch = savedSearch
        self.isScheduled = isScheduled
        self.isRealMailbox = isRealMailbox
        self.totalThreads = totalThreads
        self.coverageNote = coverageNote
    }

    var isInbox: Bool {
        mailboxRole?.lowercased() == StorageConstants.MailboxRole.inbox
    }

    var isArchive: Bool {
        mailboxRole?.lowercased() == StorageConstants.MailboxRole.archive
    }

    var isTrash: Bool {
        mailboxRole?.lowercased() == StorageConstants.MailboxRole.trash
    }

    var isJunk: Bool {
        mailboxRole?.lowercased() == StorageConstants.MailboxRole.junk
    }

    var isTrashOrJunk: Bool {
        isTrash || isJunk
    }

    /// Whether the list may stop where the mailbox's mail has been fetched without gaps. Drafts and
    /// Scheduled are stored whole, and smart views and searches show whatever is stored.
    var stopsAtFetchedHistory: Bool {
        guard isRealMailbox else { return false }
        switch mailboxRole?.lowercased() {
        case StorageConstants.MailboxRole.drafts, StorageConstants.MailboxRole.scheduled:
            return false
        default:
            return true
        }
    }

    /// Archive only applies when viewing a concrete mailbox that is neither Trash/Spam nor Archive/Drafts/Sent.
    var canArchive: Bool {
        guard isRealMailbox, mailboxId != nil, !isTrashOrJunk else { return false }
        switch mailboxRole?.lowercased() {
        case StorageConstants.MailboxRole.archive,
             StorageConstants.MailboxRole.drafts,
             StorageConstants.MailboxRole.sent,
             StorageConstants.MailboxRole.scheduled:
            return false
        default:
            return true
        }
    }
}

/// All a list reads from the database that can change what it shows. Compared with what is shown, so that a
/// write that left this alone builds and assigns nothing.
struct ThreadListContent: Equatable, Sendable {
    let info: ResolvedDestinationInfo
    /// The threads of a mailbox or smart view, as far as the list has been paged. None for other destinations.
    var summaries: [ThreadMailboxSummaryRecord] = []
    /// Which stored threads `summaries` were read as.
    var page: ThreadListPageQuery?
    var hasMore = false
    var reach: MailboxHistory.Reach?
    /// What the rows' labels are drawn from, by mailbox.
    var labels: [String: ThreadLabelBadge] = [:]
    /// Rows say a time or "Yesterday" as of this day.
    let day: Date

    /// Whether this differs from `other` in nothing but, perhaps, the threads.
    func hasSameHeader(as other: ThreadListContent) -> Bool {
        info == other.info && page == other.page && reach == other.reach && labels == other.labels && day == other.day
    }
}

struct ThreadListPageQuery: Equatable, Sendable {
    let accountId: String
    let mailboxId: String
    let limit: Int
    /// Where the page stops short of what is stored.
    let notOlderThan: Double?
}

/// The server's answer to a saved search.
struct ServerMatches: Sendable {
    let query: String
    let items: [HybridSearchItem]
    /// Those seen stored here, so that one since deleted is not shown.
    var storedIds: Set<String> = []
}

/// A list's content and the rows built from it, one for each summary.
struct ShownThreadList: Sendable {
    let content: ThreadListContent
    let rows: [ThreadRowModel]
    /// How many changes to the stored threads had been seen when `content` was read.
    var threadChanges = 0
}

/// Snapshot of an email's mailbox memberships before Archive/Delete so Undo can restore cleanly.
struct EmailMailboxUndoSnapshot: Sendable {
    let emailId: String
    let previousMailboxIds: Set<String>
    let isDraft: Bool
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

    /// Synchronously resolves destination metadata from local SQLite so `ThreadListView`'s
    /// navigation header immediately reflects the target mailbox/label on the very first frame
    /// with zero flash of the previous destination's title.
    static func resolveDestinationSync(
        _ destination: SidebarDestination?,
        accountId: String?,
        from reader: any DatabaseReader
    ) -> ResolvedDestinationInfo {
        guard let accountId else {
            return fallbackDestinationInfo(for: destination)
        }
        if let resolved = try? reader.read({ db in
            try resolveDestination(destination, accountId: accountId, in: db)
        }) {
            return resolved
        }
        return fallbackDestinationInfo(for: destination)
    }

    /// Fallback metadata when no account is loaded or a synchronous SQLite read fails.
    static func fallbackDestinationInfo(for destination: SidebarDestination?) -> ResolvedDestinationInfo {
        switch destination {
        case .mailbox(let id):
            return ResolvedDestinationInfo(
                title: "Mailbox",
                mailboxId: id,
                mailboxRole: nil,
                savedSearch: nil,
                isScheduled: false,
                isRealMailbox: true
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
        case .savedSearch:
            return ResolvedDestinationInfo(
                title: "Saved Search",
                mailboxId: nil,
                mailboxRole: nil,
                savedSearch: nil,
                isScheduled: false,
                isRealMailbox: false
            )
        case .scheduled:
            return ResolvedDestinationInfo(
                title: "Scheduled",
                mailboxId: nil,
                mailboxRole: StorageConstants.MailboxRole.scheduled,
                savedSearch: nil,
                isScheduled: true,
                isRealMailbox: false
            )
        case .none:
            return ResolvedDestinationInfo(
                title: "Inbox",
                mailboxId: nil,
                mailboxRole: StorageConstants.MailboxRole.inbox,
                savedSearch: nil,
                isScheduled: false,
                isRealMailbox: false
            )
        }
    }

    private static func resolveDestination(
        _ destination: SidebarDestination?,
        accountId: String,
        in db: Database
    ) throws -> ResolvedDestinationInfo {
        switch destination {
        case .mailbox(let id):
            let record = try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                arguments: [accountId, id]
            )
            let role = record?.role?.lowercased()
            let isSched = role == StorageConstants.MailboxRole.scheduled
            let resolvedTitle = role == StorageConstants.MailboxRole.archive
                ? "All Mail"
                : (record?.name ?? "Mailbox")
            return ResolvedDestinationInfo(
                title: resolvedTitle,
                mailboxId: id,
                mailboxRole: role,
                savedSearch: nil,
                isScheduled: isSched,
                isRealMailbox: !isSched,
                totalThreads: try totalThreads(of: record, accountId: accountId, in: db)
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
                isRealMailbox: false,
                coverageNote: try SmartViewCoverage.of(smart, accountId: accountId, in: db) == .storedOnly
                    ? SmartViewCoverage.footer(for: smart) : nil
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
                isRealMailbox: inbox != nil,
                totalThreads: try totalThreads(of: inbox, accountId: accountId, in: db)
            )
        }
    }

    /// The sidebar's figure, `nil` if there is none to speak of.
    private static func totalThreads(of mailbox: MailboxRecord?, accountId: String, in db: Database) throws -> Int? {
        guard let mailbox,
              let total = try MailboxCounts.load(accountId: accountId, of: [mailbox], in: db)[mailbox.id]?.totalCount,
              total > 0
        else { return nil }
        return total
    }

    /// Reads what `destination`'s list shows, with up to `limit` threads.
    ///
    /// With `mayStopAtHistory`, a mailbox's page ends where its mail stops being complete, so that an older
    /// stored email doesn't follow on as if nothing were missing between. `reach` is that point, whether
    /// or not the page stops there.
    static func fetchContent(
        _ destination: SidebarDestination?,
        accountId: String,
        limit: Int,
        mayStopAtHistory: Bool,
        keepingThreadsOf previous: ThreadListContent? = nil,
        in db: Database
    ) throws -> ThreadListContent {
        var content = try fetchHeader(
            destination, accountId: accountId, limit: limit, mayStopAtHistory: mayStopAtHistory, in: db
        )
        guard let query = content.page else { return content }
        // The caller knows that no stored thread has changed since `previous` was read.
        if let previous, previous.page == query {
            content.summaries = previous.summaries
            content.hasMore = previous.hasMore
            return content
        }
        let page = try projector.fetchThreadPage(
            accountId: accountId,
            mailboxId: query.mailboxId,
            notOlderThan: query.notOlderThan,
            limit: query.limit,
            in: db
        )
        content.summaries = page.items
        content.hasMore = page.hasMore
        return content
    }

    /// The content without its threads: a few small rows, however long the list.
    static func fetchHeader(
        _ destination: SidebarDestination?,
        accountId: String,
        limit: Int,
        mayStopAtHistory: Bool,
        in db: Database
    ) throws -> ThreadListContent {
        let info = try resolveDestination(destination, accountId: accountId, in: db)
        var content = ThreadListContent(info: info, day: Calendar.current.startOfDay(for: Date()))
        guard info.savedSearch == nil, !info.isScheduled, let mailboxId = info.mailboxId else { return content }
        content.reach = try MailboxHistory.reach(accountId: accountId, mailboxId: mailboxId, in: db)
        content.page = ThreadListPageQuery(
            accountId: accountId,
            mailboxId: mailboxId,
            limit: limit,
            notOlderThan: mayStopAtHistory && info.stopsAtFetchedHistory ? floor(of: content.reach) : nil
        )
        content.labels = try fetchLabelBadges(accountId: accountId, in: db)
        return content
    }

    private static func fetchLabelBadges(accountId: String, in db: Database) throws -> [String: ThreadLabelBadge] {
        let userMailboxes = try MailboxRecord.fetchAll(
            db,
            sql: "SELECT * FROM mailboxes WHERE accountId = ? AND (role IS NULL OR role = '')",
            arguments: [accountId]
        )
        return Dictionary(uniqueKeysWithValues: userMailboxes.map { mb in
            (mb.id, ThreadLabelBadge(id: mb.id, name: mb.name, colorToken: MailboxColorResolver.labelColor(for: mb)))
        })
    }

    /// The rows of `content`, taking from `previous` those whose thread is as it was.
    @concurrent
    static func buildRows(_ content: ThreadListContent, reusing previous: ShownThreadList?) async -> [ThreadRowModel] {
        var built: [String: (ThreadMailboxSummaryRecord, ThreadRowModel)] = [:]
        if let previous, previous.content.labels == content.labels, previous.content.day == content.day,
           previous.content.info.mailboxId == content.info.mailboxId
        {
            for (summary, row) in zip(previous.content.summaries, previous.rows) {
                built[summary.threadId] = (summary, row)
            }
        }
        let now = Date()
        return content.summaries.map { summary in
            if let (old, row) = built[summary.threadId], old == summary { return row }
            return makeRowModel(
                from: summary,
                currentMailboxId: content.info.mailboxId,
                labels: content.labels,
                referenceDate: now
            )
        }
    }

    private static func floor(of reach: MailboxHistory.Reach?) -> Double? {
        if case .since(let date) = reach { date } else { nil }
    }

    /// Whether the list now has a thread that isn't among `shownIds`. Unlike `fetchPage`, builds no rows.
    static func hasThread(
        outside shownIds: Set<String>,
        accountId: String,
        mailboxId: String,
        stoppingAtHistory: Bool,
        from reader: any DatabaseReader
    ) async throws -> Bool {
        try await reader.read { db in
            let reach = try MailboxHistory.reach(accountId: accountId, mailboxId: mailboxId, in: db)
            let page = try projector.fetchThreadPage(
                accountId: accountId,
                mailboxId: mailboxId,
                notOlderThan: stoppingAtHistory ? floor(of: reach) : nil,
                limit: shownIds.count + 1,
                in: db
            )
            return page.items.contains { !shownIds.contains($0.threadId) }
        }
    }

    /// The writes that can change what a saved search matches. A search goes by each email, and a thread's
    /// summaries can stay as they are when one of its emails changes. By column, as bodies are stored and
    /// indexed all the time.
    static let searchedRegions: [any DatabaseRegionConvertible] = [
        Table("thread_mailbox_summaries"), Table("mailboxes"),
        Table("emails").select(Column("mailboxIdsJson"), Column("keywordsJson")),
    ]

    /// The rows of a saved search: the mail stored here that matches, with what the server matched.
    static func savedSearchRows(
        query: String,
        server: ServerMatches?,
        accountId: String,
        in db: Database
    ) throws -> (rows: [ThreadRowModel], storedIds: Set<String>) {
        let server = server?.query == query ? server : nil
        let pass = try HybridSearchCoordinator.localPass(
            accountId: accountId, query: query, serverItems: server?.items ?? [],
            storedIds: server?.storedIds ?? [], limit: 100, in: db
        )
        return (try searchRows(pass.items, accountId: accountId, in: db), pass.storedIds)
    }

    private static func searchRows(
        _ items: [HybridSearchItem],
        accountId: String,
        in db: Database
    ) throws -> [ThreadRowModel] {
        guard !items.isEmpty else { return [] }
        let threadIds = Array(Set(items.map(\.email.threadId)))
        let labels = try fetchLabelBadges(accountId: accountId, in: db)
        var summaryByThread: [String: ThreadMailboxSummaryRecord] = [:]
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
        for summary in summaries where summaryByThread[summary.threadId] == nil {
            summaryByThread[summary.threadId] = summary
        }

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
                        labels: labels,
                        referenceDate: now
                    )
                )
            } else {
                let fromAddresses = email.parsedFrom
                let primarySender = fromAddresses.first
                let senders = fromAddresses.map(\.displayName)
                let senderText = senders.isEmpty ? "Unknown Sender" : senders.prefix(3).joined(separator: ", ")
                let mailboxIds = Array(email.parsedMailboxIds).sorted()
                let badges = labelBadges(
                    for: mailboxIds,
                    excluding: nil,
                    labels: labels
                )
                result.append(
                    ThreadRowModel(
                        threadId: email.threadId,
                        latestEmailId: email.id,
                        senderText: senderText,
                        avatarInitials: ThreadSenderAvatar.initials(for: primarySender),
                        avatarColorToken: ThreadSenderAvatar.colorToken(for: primarySender),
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

    /// Fetches email IDs belonging to `threadIds` along with their current mailbox memberships.
    ///
    /// - Parameters:
    ///   - inMailboxId: When provided, strictly scopes the result via `JOIN email_mailboxes`
    ///     so mutations (especially permanent delete & move-to-trash) never affect copies in other mailboxes.
    ///   - excludingRoles: When `inMailboxId` is nil, excludes emails that belong to any mailbox with one of these roles
    ///     (e.g., excluding Trash/Junk when labeling or acting from Smart Views / Saved Searches).
    static func snapshotEmails(
        accountId: String,
        threadIds: [String],
        inMailboxId: String? = nil,
        excludingRoles: Set<String> = [],
        from reader: any DatabaseReader
    ) async throws -> [EmailMailboxUndoSnapshot] {
        guard !threadIds.isEmpty else { return [] }
        let normalizedExcludedRoles = Set(excludingRoles.map { $0.lowercased() })

        return try await reader.read { db in
            let placeholders = Array(repeating: "?", count: threadIds.count).joined(separator: ", ")

            if let inMailboxId {
                var args: [any DatabaseValueConvertible] = [accountId]
                args.append(contentsOf: threadIds)
                args.append(inMailboxId)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT e.id, e.mailboxIdsJson, e.keywordsJson
                        FROM emails e
                        JOIN email_mailboxes em
                          ON em.accountId = e.accountId AND em.emailId = e.id
                        WHERE e.accountId = ?
                          AND e.threadId IN (\(placeholders))
                          AND em.mailboxId = ?
                    """,
                    arguments: StatementArguments(args)
                )
                return rows.map { row in
                    let emailId: String = row["id"]
                    let mbJson: String = row["mailboxIdsJson"]
                    return EmailMailboxUndoSnapshot(
                        emailId: emailId,
                        previousMailboxIds: StorageJSON.parseMailboxIDs(from: mbJson),
                        isDraft: StorageJSON.parseKeywords(from: row["keywordsJson"])["$draft"] == true
                    )
                }
            }

            var excludedMailboxIds = Set<String>()
            if !normalizedExcludedRoles.isEmpty {
                let roleList = Array(normalizedExcludedRoles)
                let rolePlaceholders = Array(repeating: "?", count: roleList.count).joined(separator: ", ")
                var roleArgs: [any DatabaseValueConvertible] = [accountId]
                roleArgs.append(contentsOf: roleList)
                let excludedIds = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) IN (\(rolePlaceholders))",
                    arguments: StatementArguments(roleArgs)
                )
                excludedMailboxIds = Set(excludedIds)
            }

            var args: [any DatabaseValueConvertible] = [accountId]
            args.append(contentsOf: threadIds)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, mailboxIdsJson, keywordsJson
                    FROM emails
                    WHERE accountId = ? AND threadId IN (\(placeholders))
                """,
                arguments: StatementArguments(args)
            )
            return rows.compactMap { row in
                let emailId: String = row["id"]
                let mbJson: String = row["mailboxIdsJson"]
                let mailboxIds = StorageJSON.parseMailboxIDs(from: mbJson)
                if !excludedMailboxIds.isEmpty && !mailboxIds.isDisjoint(with: excludedMailboxIds) {
                    return nil
                }
                return EmailMailboxUndoSnapshot(
                    emailId: emailId,
                    previousMailboxIds: mailboxIds,
                    isDraft: StorageJSON.parseKeywords(from: row["keywordsJson"])["$draft"] == true
                )
            }
        }
    }

    /// Looks up the account's Archive mailbox ID off the main actor.
    static func fetchArchiveMailboxId(
        accountId: String,
        from reader: any DatabaseReader
    ) async throws -> String? {
        try await reader.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                arguments: [accountId, StorageConstants.MailboxRole.archive]
            )
        }
    }

    private static func makeRowModel(
        from summary: ThreadMailboxSummaryRecord,
        currentMailboxId: String?,
        labels: [String: ThreadLabelBadge],
        referenceDate: Date
    ) -> ThreadRowModel {
        let participants = summary.parsedParticipants
        let primaryParticipant = participants.first
        let names = participants.map(\.displayName)
        let senderText = names.isEmpty ? "Unknown Sender" : names.prefix(3).joined(separator: ", ")
        let mailboxIds = summary.parsedMailboxIds
        let badges = labelBadges(
            for: mailboxIds,
            excluding: currentMailboxId,
            labels: labels
        )

        return ThreadRowModel(
            threadId: summary.threadId,
            latestEmailId: summary.latestEmailId,
            senderText: senderText,
            avatarInitials: ThreadSenderAvatar.initials(for: primaryParticipant),
            avatarColorToken: ThreadSenderAvatar.colorToken(for: primaryParticipant),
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
        labels: [String: ThreadLabelBadge]
    ) -> [ThreadLabelBadge] {
        mailboxIds
            .compactMap { mbId in mbId == currentMailboxId ? nil : labels[mbId] }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
