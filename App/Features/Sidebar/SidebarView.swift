import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine

/// Primary navigation sidebar displaying system mailboxes in Fastmail order,
/// collapsible nested user Labels/Folders with CRUD controls, Smart Views,
/// Saved Searches, and quick access to Settings & Compose.
public struct SidebarView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    @State private var snapshot: SidebarSnapshot = .empty
    @State private var expandedParentIds: Set<String> = []
    @State private var knownParentIds: Set<String> = []
    @State private var loadedAccountId: String?
    @State private var editorMode: LabelEditorMode?
    @State private var pendingDeleteMailbox: MailboxRecord?
    @State private var alertTitle: String?
    @State private var alertMessage: String?
    @State private var localReloadToken: Int = 0
    @State private var loadGeneration: Int = 0
    @State private var isHiddenLabelsExpanded: Bool = false

    private let isDrawerPresentation: Bool
    private let onDismissDrawer: (() -> Void)?

    public init(
        isDrawerPresentation: Bool = false,
        onDismissDrawer: (() -> Void)? = nil
    ) {
        self.isDrawerPresentation = isDrawerPresentation
        self.onDismissDrawer = onDismissDrawer
    }

    private var isFolderMode: Bool {
        environment.settings.mailboxMode == .folders
    }

    private var userSectionTitle: String {
        isFolderMode ? "Folders" : "Labels"
    }

    private var headerTitle: String {
        let candidate = environment.accountDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate, !candidate.isEmpty {
            return candidate
        }
        let email = environment.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let email, !email.isEmpty {
            return email
        }
        return "Fastermail"
    }

    private var flattenedUserItems: [FlattenedMailboxTreeItem] {
        SidebarDataLoader.flatten(nodes: snapshot.userMailboxTree, expandedIds: expandedParentIds)
    }

    private var flattenedHiddenUserItems: [FlattenedMailboxTreeItem] {
        SidebarDataLoader.flatten(nodes: snapshot.hiddenUserMailboxTree, expandedIds: expandedParentIds)
    }

    public var body: some View {
        sidebarList
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(ThemePalette.sidebarBackground)
        .navigationTitle(headerTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(headerTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .allowsTightening(true)
                    .accessibilityIdentifier("sidebar.headerTitle")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    if isDrawerPresentation {
                        onDismissDrawer?()
                    }
                    router.isSearchPresented = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(ThemePalette.textPrimary)
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("sidebar.searchButton")

                Button {
                    editorMode = .create()
                } label: {
                    Image(systemName: isFolderMode ? "folder.badge.plus" : "tag")
                        .foregroundStyle(ThemePalette.accent)
                }
                .accessibilityLabel(isFolderMode ? "New Folder" : "New Label")
                .accessibilityIdentifier("sidebar.newLabelButton")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomQuickBar
        }
        .sheet(item: $editorMode) { mode in
            LabelEditorSheet(
                mode: mode,
                allUserMailboxes: snapshot.allUserMailboxes,
                onComplete: {
                    localReloadToken &+= 1
                }
            )
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(
                get: { pendingDeleteMailbox != nil },
                set: { if !$0 { pendingDeleteMailbox = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let mailbox = pendingDeleteMailbox {
                Button("Delete \(isFolderMode ? "Folder" : "Label")", role: .destructive) {
                    Task { await deleteMailbox(mailbox) }
                }
                Button("Cancel", role: .cancel) {
                    pendingDeleteMailbox = nil
                }
            }
        } message: {
            if let mailbox = pendingDeleteMailbox {
                Text("Messages in “\(mailbox.name)” will remain in All Mail unless removed separately.")
            }
        }
        .alert(
            alertTitle ?? "Error",
            isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil; alertTitle = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                alertMessage = nil
                alertTitle = nil
            }
        } message: {
            if let alertMessage {
                Text(alertMessage)
            }
        }
        .task(id: SidebarReloadKey(accountId: environment.accountId, dbRev: environment.dbChangeRevision, localRev: localReloadToken)) {
            await loadSidebar()
        }
        .accessibilityIdentifier("sidebar.root")
    }

    private struct SidebarReloadKey: Equatable {
        let accountId: String?
        let dbRev: Int
        let localRev: Int
    }

    private var deleteDialogTitle: String {
        guard let mailbox = pendingDeleteMailbox else { return "Delete?" }
        return "Delete “\(mailbox.name)”?"
    }

    // MARK: - Sections

    @ViewBuilder
    private var sidebarList: some View {
        if isDrawerPresentation {
            List {
                systemMailboxesSection
                smartViewsSection
                userLabelsSection
                savedSearchesSection
            }
        } else {
            @Bindable var bindableRouter = router
            List(selection: $bindableRouter.selectedDestination) {
                systemMailboxesSection
                smartViewsSection
                userLabelsSection
                savedSearchesSection
            }
        }
    }

    @ViewBuilder
    private func destinationRow<Label: View>(
        for destination: SidebarDestination,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if isDrawerPresentation {
            Button {
                if let onDismissDrawer {
                    router.selectDestination(destination, closeDrawer: false)
                    onDismissDrawer()
                } else {
                    router.selectDestination(destination, closeDrawer: true)
                }
            } label: {
                label()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: destination) {
                label()
            }
        }
    }

    private var systemMailboxesSection: some View {
        Section {
            ForEach(snapshot.systemMailboxes) { item in
                let isSelected = isDestinationSelected(item.destination, isInbox: item.role == .inbox)
                destinationRow(for: item.destination) {
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: item.systemImage)
                            .font(.subheadline.weight(isSelected && isDrawerPresentation ? .semibold : .medium))
                            .foregroundStyle(iconTint(for: item.role))
                            .frame(width: 22, alignment: .center)

                        Text(item.title)
                            .font(isSelected && isDrawerPresentation ? .body.weight(.semibold) : .body)
                            .foregroundStyle(isSelected && isDrawerPresentation ? ThemePalette.accent : ThemePalette.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: DesignMetrics.spacingSM)

                        if item.badgeCount > 0 {
                            UnreadCountBadgeView(
                                count: item.badgeCount,
                                kind: item.role == .drafts || item.role == .scheduled ? .messageCount : .unread,
                                accessibilityIdentifier: "\(item.accessibilityID).badge"
                            )
                        }
                    }
                }
                .listRowBackground(rowBackground(for: item.destination, isInbox: item.role == .inbox))
                .accessibilityIdentifier(item.accessibilityID)
            }
        } header: {
            Text("Mailboxes")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)
        }
    }

    private var smartViewsSection: some View {
        Section {
            ForEach(snapshot.smartViews) { item in
                let destination = SidebarDestination.smartView(item.smartView)
                let isSelected = isDestinationSelected(destination)
                destinationRow(for: destination) {
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: item.smartView == .pinned ? "pin.fill" : item.systemImage)
                            .font(.subheadline.weight(isSelected && isDrawerPresentation ? .semibold : .medium))
                            .foregroundStyle(smartViewTint(for: item.smartView))
                            .frame(width: 22, alignment: .center)

                        Text(item.title)
                            .font(isSelected && isDrawerPresentation ? .body.weight(.semibold) : .body)
                            .foregroundStyle(isSelected && isDrawerPresentation ? ThemePalette.accent : ThemePalette.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: DesignMetrics.spacingSM)

                        if item.count > 0 {
                            UnreadCountBadgeView(
                                count: item.count,
                                kind: item.smartView == .unread ? .unread : .messageCount,
                                accessibilityIdentifier: "sidebar.smartView.\(item.smartView.rawValue).badge"
                            )
                        }
                    }
                }
                .listRowBackground(rowBackground(for: destination))
                .accessibilityIdentifier("sidebar.smartView.\(item.smartView.rawValue)")
            }
        } header: {
            Text("Smart Views")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)
        }
    }

    private var userLabelsSection: some View {
        Section {
            if flattenedUserItems.isEmpty && snapshot.hiddenUserMailboxCount == 0 {
                Button {
                    editorMode = .create()
                } label: {
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: "plus.circle")
                            .foregroundStyle(ThemePalette.accent)
                            .frame(width: 22, alignment: .center)
                        Text("New \(isFolderMode ? "Folder" : "Label")")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.accent)
                    }
                }
                .listRowBackground(ThemePalette.clear)
                .accessibilityIdentifier("sidebar.emptyNewLabelButton")
            } else {
                ForEach(flattenedUserItems) { item in
                    userMailboxRow(item, isHidden: false)
                }

                if snapshot.hiddenUserMailboxCount > 0 {
                    hiddenLabelsDisclosureRow

                    if isHiddenLabelsExpanded {
                        ForEach(flattenedHiddenUserItems) { item in
                            userMailboxRow(item, isHidden: true)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text(userSectionTitle)
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.textTertiary)

                Spacer()

                Button {
                    editorMode = .create()
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(ThemePalette.accent)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(isFolderMode ? "Folder" : "Label")")
                .accessibilityIdentifier("sidebar.labels.addButton")
            }
        }
    }

    private var hiddenLabelsDisclosureRow: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                isHiddenLabelsExpanded.toggle()
            }
        } label: {
            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: isHiddenLabelsExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ThemePalette.textTertiary)
                    .frame(width: 22, alignment: .center)

                Text("Hidden \(isFolderMode ? "folders" : "labels") (\(snapshot.hiddenUserMailboxCount))")
                    .font(.subheadline)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: DesignMetrics.spacingSM)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(ThemePalette.clear)
        .accessibilityValue(isHiddenLabelsExpanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("sidebar.hiddenLabels.toggle")
    }

    @ViewBuilder
    private func userMailboxRow(_ item: FlattenedMailboxTreeItem, isHidden: Bool = false) -> some View {
        let mailbox = item.node.mailbox
        let destination = SidebarDestination.mailbox(id: mailbox.id)
        let isExpanded = expandedParentIds.contains(mailbox.id)
        let isSelected = isDestinationSelected(destination)

        HStack(spacing: DesignMetrics.spacingXS) {
            destinationRow(for: destination) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    ZStack {
                        Circle()
                            .fill(item.node.colorToken.background.color)
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .strokeBorder(item.node.colorToken.border.color, lineWidth: DesignMetrics.hairlineWidth)
                            )
                        Circle()
                            .fill(item.node.colorToken.foreground.color)
                            .frame(width: 8, height: 8)
                    }
                    .frame(width: 22, alignment: .center)
                    .accessibilityHidden(true)

                    HStack(spacing: DesignMetrics.spacingXS) {
                        Text(mailbox.name)
                            .font(isSelected && isDrawerPresentation ? .body.weight(.semibold) : .body)
                            .foregroundStyle(
                                isSelected && isDrawerPresentation
                                    ? ThemePalette.accent
                                    : (isHidden ? ThemePalette.textSecondary : ThemePalette.textPrimary)
                            )
                            .lineLimit(1)

                        if item.hasChildren {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    toggleExpanded(mailbox.id)
                                }
                            } label: {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(ThemePalette.textTertiary)
                                    .frame(width: 20, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isExpanded ? "Collapse \(mailbox.name)" : "Expand \(mailbox.name)")
                            .accessibilityIdentifier("sidebar.mailbox.\(mailbox.id).disclosure")
                        }
                    }

                    Spacer(minLength: DesignMetrics.spacingSM)

                    if item.node.unreadCount > 0 {
                        UnreadCountBadgeView(
                            count: item.node.unreadCount,
                            kind: .unread,
                            accessibilityIdentifier: "sidebar.mailbox.\(mailbox.id).badge"
                        )
                    }
                }
                .padding(.leading, item.depth > 0 ? CGFloat(item.depth) * 16 : 0)
            }
            .accessibilityIdentifier("sidebar.mailbox.\(mailbox.id)")

            Menu {
                userMailboxMenuItems(for: item)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ThemePalette.textTertiary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Options for \(mailbox.name)")
            .accessibilityIdentifier("sidebar.labelMenu.\(mailbox.id)")
        }
        .opacity(isHidden ? 0.68 : 1.0)
        .listRowBackground(rowBackground(for: destination))
        .contextMenu {
            userMailboxMenuItems(for: item)
        }
    }

    @ViewBuilder
    private func userMailboxMenuItems(for item: FlattenedMailboxTreeItem) -> some View {
        let mailbox = item.node.mailbox

        Button {
            editorMode = .edit(mailbox)
        } label: {
            Label("Rename / Edit…", systemImage: "pencil")
        }

        Button {
            editorMode = .create(defaultParentId: mailbox.id)
        } label: {
            Label("New Sub-\(isFolderMode ? "Folder" : "Label")", systemImage: "folder.badge.plus")
        }

        Menu {
            ForEach(SidebarVisibility.allCases) { option in
                Button {
                    Task { await updateSidebarVisibility(mailboxId: mailbox.id, visibility: option) }
                } label: {
                    if mailbox.sidebarVisibility == option {
                        Label(option.displayName, systemImage: "checkmark")
                    } else {
                        Text(option.displayName)
                    }
                }
            }
        } label: {
            Label("Show in sidebar", systemImage: "sidebar.left")
        }

        Menu {
            ForEach(ThemePalette.labelColors) { colorToken in
                Button {
                    Task { await updateColor(mailboxId: mailbox.id, colorId: colorToken.id) }
                } label: {
                    let isCurrent = item.node.colorToken.id == colorToken.id
                    Label(
                        colorToken.name,
                        systemImage: isCurrent ? "checkmark.circle.fill" : "circle.fill"
                    )
                }
            }
        } label: {
            Label("Pick Color", systemImage: "paintpalette")
        }

        Divider()

        Button(role: .destructive) {
            requestDeleteMailbox(mailbox)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private var savedSearchesSection: some View {
        Section {
            if snapshot.savedSearches.isEmpty {
                Button {
                    if isDrawerPresentation {
                        onDismissDrawer?()
                    }
                    router.isSearchPresented = true
                } label: {
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.textTertiary)
                            .frame(width: 22, alignment: .center)
                        Text("Save a filter from Search")
                            .font(Typography.previewSnippet)
                            .foregroundStyle(ThemePalette.textSecondary)
                    }
                }
                .listRowBackground(ThemePalette.clear)
                .accessibilityIdentifier("sidebar.savedSearch.empty")
            } else {
                ForEach(snapshot.savedSearches, id: \.id) { search in
                    let destination = SidebarDestination.savedSearch(id: search.id)
                    let isSelected = isDestinationSelected(destination)
                    destinationRow(for: destination) {
                        HStack(spacing: DesignMetrics.spacingSM) {
                            let symbolName = search.symbolName?.trimmingCharacters(in: .whitespacesAndNewlines)
                            Image(systemName: (symbolName?.isEmpty == false) ? symbolName! : "bookmark")
                                .font(.subheadline.weight(isSelected && isDrawerPresentation ? .semibold : .medium))
                                .foregroundStyle(ThemePalette.accent)
                                .frame(width: 22, alignment: .center)

                            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                                Text(search.name)
                                    .font(isSelected && isDrawerPresentation ? .body.weight(.semibold) : .body)
                                    .foregroundStyle(isSelected && isDrawerPresentation ? ThemePalette.accent : ThemePalette.textPrimary)
                                    .lineLimit(1)

                                Text(search.query)
                                    .font(Typography.monoCaption)
                                    .foregroundStyle(ThemePalette.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .listRowBackground(rowBackground(for: destination))
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Task { await deleteSavedSearch(search) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .tint(ThemePalette.swipeDelete)
                    }
                    .accessibilityIdentifier("sidebar.savedSearch.\(search.id)")
                }
            }
        } header: {
            Text("Saved Searches")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)
        }
    }

    // MARK: - Bottom Quick Bar

    private var bottomQuickBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            HStack(spacing: DesignMetrics.spacingMD) {
                Button {
                    if isDrawerPresentation {
                        onDismissDrawer?()
                    }
                    router.isSettingsPresented = true
                } label: {
                    HStack(spacing: DesignMetrics.spacingXS) {
                        Image(systemName: "gearshape")
                            .font(.subheadline.weight(.medium))
                        Text("Settings")
                            .font(Typography.buttonLabel)
                    }
                    .foregroundStyle(ThemePalette.textSecondary)
                    .padding(.horizontal, DesignMetrics.spacingSM)
                    .frame(minHeight: DesignMetrics.minimumTapTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.settingsButton")

                Spacer()

                Button {
                    if isDrawerPresentation {
                        onDismissDrawer?()
                    }
                    router.presentCompose(.new())
                } label: {
                    HStack(spacing: DesignMetrics.spacingXS) {
                        Image(systemName: "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                        Text("Compose")
                            .font(Typography.buttonLabel)
                    }
                    .foregroundStyle(ThemePalette.onAccent)
                    .padding(.horizontal, DesignMetrics.spacingMD)
                    .frame(minHeight: 36)
                    .background(
                        Capsule(style: .continuous)
                            .fill(ThemePalette.accent)
                    )
                    .frame(minHeight: DesignMetrics.minimumTapTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.composeButton")
            }
            .padding(.horizontal, DesignMetrics.spacingMD)
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(ThemePalette.sidebarBackground)
        }
        .accessibilityIdentifier("sidebar.bottomBar")
    }

    // MARK: - Styling Helpers

    private func isDestinationSelected(_ destination: SidebarDestination, isInbox: Bool = false) -> Bool {
        if router.selectedDestination == destination {
            return true
        }
        return isInbox && router.selectedDestination == nil
    }

    private func rowBackground(for destination: SidebarDestination, isInbox: Bool = false) -> some View {
        Group {
            if isDestinationSelected(destination, isInbox: isInbox) {
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .fill(ThemePalette.selectedRowBackground)
                    .overlay {
                        if isDrawerPresentation {
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .strokeBorder(
                                    ThemePalette.accent.opacity(0.28),
                                    lineWidth: DesignMetrics.hairlineWidth
                                )
                        }
                    }
            } else {
                ThemePalette.clear
            }
        }
    }

    private func iconTint(for role: SystemMailboxRoleOrder) -> Color {
        switch role {
        case .inbox: ThemePalette.accent
        case .archive: ThemePalette.success
        case .drafts: ThemePalette.textSecondary
        case .sent: ThemePalette.accent
        case .scheduled: ThemePalette.warning
        case .junk: ThemePalette.warning
        case .trash: ThemePalette.destructive
        }
    }

    private func smartViewTint(for smart: SmartView) -> Color {
        switch smart {
        case .unread: ThemePalette.unreadIndicator
        case .pinned: ThemePalette.pinHighlight
        case .attachments: ThemePalette.accent
        }
    }

    // MARK: - Data & Mutations

    private func loadSidebar() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        guard let accountId = environment.accountId else {
            snapshot = .empty
            loadedAccountId = nil
            expandedParentIds = []
            knownParentIds = []
            isHiddenLabelsExpanded = false
            return
        }
        do {
            let loaded = try await SidebarDataLoader.load(accountId: accountId, from: environment.database.reader)
            guard !Task.isCancelled, loadGeneration == gen else { return }
            let isSameAccount = (loadedAccountId == accountId)
            if !isSameAccount {
                loadedAccountId = accountId
                expandedParentIds = []
                knownParentIds = []
                isHiddenLabelsExpanded = false
            }

            // Default any newly-seen parent nodes to expanded so nested labels
            // (e.g., Finance -> Receipts) are immediately visible without overriding
            // parents the user explicitly collapsed.
            var currentParentIds = Set<String>()
            func collectParents(_ nodes: [MailboxTreeNode]) {
                for node in nodes where !node.children.isEmpty {
                    currentParentIds.insert(node.id)
                    collectParents(node.children)
                }
            }
            collectParents(loaded.userMailboxTree)
            collectParents(loaded.hiddenUserMailboxTree)

            let previousVisibleIds = Self.collectAllIds(in: snapshot.userMailboxTree)
            let nextVisibleIds = Self.collectAllIds(in: loaded.userMailboxTree)
            let previousHiddenCount = snapshot.hiddenUserMailboxCount
            let shouldAnimateListChange = isSameAccount
                && (previousVisibleIds != nextVisibleIds || previousHiddenCount != loaded.hiddenUserMailboxCount)

            let applySnapshot = {
                snapshot = loaded
                if loaded.hiddenUserMailboxCount == 0 {
                    isHiddenLabelsExpanded = false
                }
                let newlyDiscoveredParents = currentParentIds.subtracting(knownParentIds)
                if !newlyDiscoveredParents.isEmpty {
                    expandedParentIds.formUnion(newlyDiscoveredParents)
                }
                knownParentIds = currentParentIds
                expandedParentIds.formIntersection(currentParentIds)
            }

            if shouldAnimateListChange {
                withAnimation(.default) {
                    applySnapshot()
                }
            } else {
                applySnapshot()
            }
        } catch is CancellationError {
            return
        } catch {
            // Keep existing sidebar snapshot stable if DB read fails transiently
        }
    }

    private func requestDeleteMailbox(_ mailbox: MailboxRecord) {
        let hasChildren = snapshot.allUserMailboxes.contains { $0.parentId == mailbox.id }
        if hasChildren {
            let singular = isFolderMode ? "Folder" : "Label"
            let plural = isFolderMode ? "sub-folders" : "sub-labels"
            alertTitle = "Cannot Delete \(singular)"
            alertMessage = "“\(mailbox.name)” still contains \(plural). Delete or move them before deleting this \(singular.lowercased())."
            return
        }
        pendingDeleteMailbox = mailbox
    }

    private static func collectAllIds(in nodes: [MailboxTreeNode]) -> [String] {
        var ids: [String] = []
        for node in nodes {
            ids.append(node.id)
            if !node.children.isEmpty {
                ids.append(contentsOf: collectAllIds(in: node.children))
            }
        }
        return ids
    }

    private func toggleExpanded(_ id: String) {
        if expandedParentIds.contains(id) {
            expandedParentIds.remove(id)
        } else {
            expandedParentIds.insert(id)
        }
    }

    private func updateColor(mailboxId: String, colorId: String) async {
        guard let accountId = environment.accountId else { return }
        try? await environment.database.writer.write { db in
            try db.execute(
                sql: "UPDATE mailboxes SET localColor = ? WHERE accountId = ? AND id = ?",
                arguments: [colorId, accountId, mailboxId]
            )
        }
        localReloadToken &+= 1
    }

    private func updateSidebarVisibility(mailboxId: String, visibility: SidebarVisibility) async {
        guard let accountId = environment.accountId else { return }
        try? await SidebarDataLoader.updateSidebarVisibility(
            visibility,
            for: mailboxId,
            accountId: accountId,
            in: environment.database.writer
        )
        localReloadToken &+= 1
    }

    private func deleteMailbox(_ mailbox: MailboxRecord) async {
        defer { pendingDeleteMailbox = nil }
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }
        do {
            // Re-verify in SQLite that this mailbox has no sub-mailboxes (server rejects with `mailboxHasChild`).
            let (childCount, memberEmailIds) = try await environment.database.reader.read { db -> (Int, [String]) in
                let children = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM mailboxes WHERE accountId = ? AND parentId = ?",
                    arguments: [accountId, mailbox.id]
                ) ?? 0
                let emailIds = try String.fetchAll(
                    db,
                    sql: "SELECT emailId FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                    arguments: [accountId, mailbox.id]
                )
                return (children, emailIds)
            }

            if childCount > 0 {
                let singular = isFolderMode ? "Folder" : "Label"
                let plural = isFolderMode ? "sub-folders" : "sub-labels"
                alertTitle = "Cannot Delete \(singular)"
                alertMessage = "“\(mailbox.name)” still contains \(plural). Delete or move them before deleting this \(singular.lowercased())."
                return
            }

            // First remove the label from all member emails so any email whose only mailbox
            // was this label is cleanly moved to Archive before destroying the mailbox.
            if !memberEmailIds.isEmpty {
                _ = try await engine.outbox.removeLabel(emailIds: memberEmailIds, mailboxId: mailbox.id)
            }

            // Destroy with `onDestroyRemoveEmails: true` so the server won't reject with `mailboxHasEmail`
            // if any email outside our local 90-day cache still references this mailbox.
            _ = try await engine.outbox.deleteMailbox(mailboxId: mailbox.id, onDestroyRemoveEmails: true)
            if router.selectedDestination == .mailbox(id: mailbox.id) {
                if let inbox = snapshot.systemMailboxes.first(where: { $0.role == .inbox }) {
                    router.selectedDestination = inbox.destination
                } else {
                    router.selectedDestination = nil
                }
            }
            localReloadToken &+= 1
            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            alertTitle = "Could Not Delete \(isFolderMode ? "Folder" : "Label")"
            alertMessage = error.localizedDescription
        }
    }

    private func deleteSavedSearch(_ search: SavedSearchRecord) async {
        guard let accountId = environment.accountId else { return }
        do {
            try await environment.database.writer.write { db in
                try db.execute(
                    sql: "DELETE FROM saved_searches WHERE accountId = ? AND id = ?",
                    arguments: [accountId, search.id]
                )
            }
            if router.selectedDestination == .savedSearch(id: search.id) {
                if let inbox = snapshot.systemMailboxes.first(where: { $0.role == .inbox }) {
                    router.selectedDestination = inbox.destination
                } else {
                    router.selectedDestination = nil
                }
            }
            localReloadToken &+= 1
        } catch {
            alertTitle = "Could Not Delete Saved Search"
            alertMessage = error.localizedDescription
        }
    }
}
