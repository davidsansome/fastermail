import DesignSystem
import GRDB
import Storage
import SwiftUI

/// Thread list feature entry point (stub reading live `thread_mailbox_summaries` for Wave 4 expansion).
public struct ThreadListView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    public let destination: SidebarDestination?

    @State private var title: String = "Inbox"
    @State private var threads: [ThreadMailboxSummaryRecord] = []

    public init(destination: SidebarDestination?) {
        self.destination = destination
    }

    public var body: some View {
        @Bindable var bindableRouter = router

        Group {
            if threads.isEmpty {
                EmptyMailboxView.inboxZero()
            } else {
                List(threads, id: \.threadId, selection: $bindableRouter.selectedThreadID) { thread in
                    threadRow(thread)
                        .tag(thread.threadId)
                        .listRowBackground(
                            router.selectedThreadID == thread.threadId
                                ? ThemePalette.selectedRowBackground
                                : ThemePalette.backgroundPrimary
                        )
                        .accessibilityIdentifier("threadList.row.\(thread.threadId)")
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(ThemePalette.backgroundPrimary)
                .refreshable {
                    await environment.triggerSync()
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    router.isSearchPresented = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("threadList.searchButton")

                Button {
                    router.presentCompose(.new())
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("Compose")
                .accessibilityIdentifier("threadList.composeButton")
            }
        }
        .task(id: ThreadListReloadKey(destination: destination, revision: environment.dbChangeRevision)) {
            loadThreads()
        }
        .accessibilityIdentifier("threadList.root")
    }

    private struct ThreadListReloadKey: Equatable {
        let destination: SidebarDestination?
        let revision: Int
    }

    private func threadRow(_ thread: ThreadMailboxSummaryRecord) -> some View {
        HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
            UnreadDotView(isUnread: thread.isUnread)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                HStack(spacing: DesignMetrics.spacingXS) {
                    Text(senderSummary(for: thread))
                        .font(Typography.sender(isUnread: thread.isUnread))
                        .foregroundStyle(ThemePalette.textPrimary)
                        .lineLimit(1)

                    if thread.messageCount > 1 {
                        UnreadCountBadgeView(count: thread.messageCount, kind: .messageCount)
                    }

                    Spacer()

                    if thread.isPinned {
                        PinBadgeView(style: .iconOnly)
                    }

                    if thread.hasAttachment {
                        Image(systemName: "paperclip")
                            .font(.caption2)
                            .foregroundStyle(ThemePalette.textTertiary)
                    }

                    Text(Date(timeIntervalSince1970: thread.latestReceivedAt), style: .time)
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.textTertiary)
                }

                Text(thread.subject.isEmpty ? "(No Subject)" : thread.subject)
                    .font(Typography.subject(isUnread: thread.isUnread))
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)

                Text(thread.preview)
                    .font(Typography.previewSnippet)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, DesignMetrics.spacingXS)
    }

    private func senderSummary(for thread: ThreadMailboxSummaryRecord) -> String {
        let names = thread.parsedParticipants.map(\.displayName)
        return names.isEmpty ? "Unknown Sender" : names.prefix(3).joined(separator: ", ")
    }

    private func loadThreads() {
        guard let accountId = environment.accountId else {
            threads = []
            return
        }

        let resolvedMailboxId: String?
        switch destination {
        case .mailbox(let id):
            resolvedMailboxId = id
        case .smartView(let smart):
            resolvedMailboxId = smart.mailboxId
            title = smart.title
        case .savedSearch:
            resolvedMailboxId = nil
            title = "Saved Search"
        case .scheduled:
            resolvedMailboxId = nil
            title = "Scheduled"
        case .none:
            resolvedMailboxId = nil
            title = "Inbox"
        }

        let loaded = try? environment.database.reader.read { db -> (String, [ThreadMailboxSummaryRecord]) in
            var mailboxId = resolvedMailboxId
            var resolvedTitle = destination?.displayFallbackTitle ?? "Inbox"

            if let mbId = mailboxId, case .mailbox = destination {
                if let record = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND id = ?",
                    arguments: [accountId, mbId]
                ) {
                    resolvedTitle = record.name
                }
            } else if mailboxId == nil && destination == nil {
                if let inbox = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                    arguments: [accountId, StorageConstants.MailboxRole.inbox]
                ) {
                    mailboxId = inbox.id
                    resolvedTitle = inbox.name
                }
            }

            guard let targetId = mailboxId else {
                return (resolvedTitle, [])
            }

            let rows = try ThreadMailboxSummaryRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM thread_mailbox_summaries
                    WHERE accountId = ? AND mailboxId = ?
                    ORDER BY isPinned DESC, latestReceivedAt DESC, threadId DESC
                    LIMIT 100
                """,
                arguments: [accountId, targetId]
            )
            return (resolvedTitle, rows)
        }

        if let loaded {
            title = loaded.0
            threads = loaded.1
        }
    }
}
