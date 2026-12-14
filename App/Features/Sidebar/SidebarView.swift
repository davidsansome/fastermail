import DesignSystem
import GRDB
import Storage
import SwiftUI

/// Sidebar feature entry point (stub wired to live SQLite mailboxes for Wave 4 expansion).
public struct SidebarView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    @State private var mailboxes: [MailboxRecord] = []

    public init() {}

    public var body: some View {
        @Bindable var bindableRouter = router

        List(selection: $bindableRouter.selectedDestination) {
            Section {
                ForEach(mailboxes, id: \.id) { mailbox in
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: iconName(for: mailbox.role))
                            .foregroundStyle(ThemePalette.accent)
                            .frame(width: 22)
                        Text(mailbox.name)
                            .font(.body)
                            .foregroundStyle(ThemePalette.textPrimary)
                        Spacer()
                        UnreadCountBadgeView(count: mailbox.unreadThreads)
                    }
                    .tag(SidebarDestination.mailbox(id: mailbox.id))
                    .accessibilityIdentifier("sidebar.mailbox.\(mailbox.id)")
                }
            } header: {
                Text("Mailboxes")
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.textTertiary)
            }

            Section {
                ForEach(SmartView.allCases) { smart in
                    Label(smart.title, systemImage: smart.systemImage)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .tag(SidebarDestination.smartView(smart))
                        .accessibilityIdentifier("sidebar.smartView.\(smart.rawValue)")
                }

                Label("Scheduled", systemImage: "clock")
                    .foregroundStyle(ThemePalette.textPrimary)
                    .tag(SidebarDestination.scheduled)
                    .accessibilityIdentifier("sidebar.scheduled")
            } header: {
                Text("Smart Views")
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.textTertiary)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(ThemePalette.sidebarBackground)
        .navigationTitle(environment.accountDisplayName ?? "Fastermail")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    router.isSettingsPresented = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("sidebar.settingsButton")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    router.isSearchPresented = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("sidebar.searchButton")

                Button {
                    router.presentCompose(.new())
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("Compose")
                .accessibilityIdentifier("sidebar.composeButton")
            }
        }
        .task(id: environment.dbChangeRevision) {
            loadMailboxes()
        }
        .accessibilityIdentifier("sidebar.root")
    }

    private func loadMailboxes() {
        guard let accountId = environment.accountId else {
            mailboxes = []
            return
        }
        let fetched = (try? environment.database.reader.read { db in
            try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name COLLATE NOCASE ASC",
                arguments: [accountId]
            )
        }) ?? []
        mailboxes = fetched
    }

    private func iconName(for role: String?) -> String {
        switch role?.lowercased() {
        case StorageConstants.MailboxRole.inbox: return "tray"
        case StorageConstants.MailboxRole.archive: return "archivebox"
        case StorageConstants.MailboxRole.drafts: return "doc.text"
        case StorageConstants.MailboxRole.sent: return "paperplane"
        case StorageConstants.MailboxRole.junk: return "exclamationmark.octagon"
        case StorageConstants.MailboxRole.trash: return "trash"
        case StorageConstants.MailboxRole.scheduled: return "clock"
        default: return "folder"
        }
    }
}
