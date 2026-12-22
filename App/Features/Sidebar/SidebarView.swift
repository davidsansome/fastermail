import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine
import UIKit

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

    /// Compact single-line row height (scales with Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var rowMinHeight: CGFloat = 40
    /// Monochrome Fastmail icon size (scales with Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 20
    /// Secondary glyphs (add, ⋯, bottom bar) size (scales with Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var smallIconSize: CGFloat = 18
    /// Navigation bar toolbar glyph size (scales with Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var toolbarIconSize: CGFloat = 22
    /// Disclosure chevron size (scales with Dynamic Type).
    @ScaledMetric(relativeTo: .body) private var chevronSize: CGFloat = 14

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

    /// In the iPhone drawer, rows run flush to the drawer edges and carry their own horizontal padding.
    /// On iPad (`NavigationSplitView` sidebar column) the system sidebar insets are kept.
    private var rowHorizontalPadding: CGFloat {
        isDrawerPresentation ? DesignMetrics.spacingLG : 0
    }

    public var body: some View {
        sidebarList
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
                    SidebarIcon.search.image
                        .resizable()
                        .scaledToFit()
                        .frame(width: toolbarIconSize, height: toolbarIconSize)
                        .foregroundStyle(ThemePalette.textPrimary)
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("sidebar.searchButton")

                Button {
                    editorMode = .create()
                } label: {
                    (isFolderMode ? SidebarIcon.folder : SidebarIcon.label).image
                        .resizable()
                        .scaledToFit()
                        .frame(width: toolbarIconSize, height: toolbarIconSize)
                        .foregroundStyle(ThemePalette.textPrimary)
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
            // Plain list: no inset section cards, no rounded corners clipping rows, no side margins.
            List {
                systemMailboxesSection
                smartViewsSection
                userLabelsSection
                savedSearchesSection
            }
            .listStyle(.plain)
            .listRowSeparator(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
        } else {
            @Bindable var bindableRouter = router
            List(selection: $bindableRouter.selectedDestination) {
                systemMailboxesSection
                smartViewsSection
                userLabelsSection
                savedSearchesSection
            }
            .listStyle(.sidebar)
        }
    }

    // MARK: - Row Building Blocks

    /// Compact single-line row: `[monochrome icon] [title] … [trailing]`, icon tinted with the text colour.
    private func sidebarRowContent<Trailing: View>(
        icon: SidebarIcon,
        title: String,
        isSelected: Bool,
        isDimmed: Bool = false,
        indentLevel: Int = 0,
        padsTrailingEdge: Bool = true,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let isHighlighted = isSelected && isDrawerPresentation
        let tint: Color = isHighlighted
            ? ThemePalette.accent
            : (isDimmed ? ThemePalette.textSecondary : ThemePalette.textPrimary)

        return HStack(spacing: DesignMetrics.spacingMD) {
            icon.image
                .resizable()
                .scaledToFit()
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)

            Text(title)
                .font(isHighlighted ? .body.weight(.semibold) : .body)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: DesignMetrics.spacingSM)

            trailing()
        }
        .foregroundStyle(tint)
        .padding(.leading, rowHorizontalPadding + CGFloat(indentLevel) * 16)
        .padding(.trailing, padsTrailingEdge ? rowHorizontalPadding : 0)
        .frame(minHeight: rowMinHeight)
    }

    private func sidebarRowContent(
        icon: SidebarIcon,
        title: String,
        isSelected: Bool,
        isDimmed: Bool = false,
        indentLevel: Int = 0,
        padsTrailingEdge: Bool = true
    ) -> some View {
        sidebarRowContent(
            icon: icon,
            title: title,
            isSelected: isSelected,
            isDimmed: isDimmed,
            indentLevel: indentLevel,
            padsTrailingEdge: padsTrailingEdge
        ) {
            EmptyView()
        }
    }

    /// Drawer: flat section with an inline (non-sticky) header row so rows stay flush.
    /// iPad split view: native `Section(header:)` so headers keep system styling, are never
    /// selectable rows, and keep native header accessibility semantics.
    @ViewBuilder
    private func sidebarSection<Content: View, Trailing: View>(
        _ title: String,
        isFirst: Bool = false,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        if isDrawerPresentation {
            Section {
                sectionHeaderRow(title, isFirst: isFirst, trailing: trailing)
                content()
            }
            .listSectionSeparator(.hidden)
        } else {
            Section {
                content()
            } header: {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Text(title)
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)

                    Spacer(minLength: DesignMetrics.spacingSM)

                    trailing()
                }
            }
        }
    }

    private func sidebarSection<Content: View>(
        _ title: String,
        isFirst: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        sidebarSection(title, isFirst: isFirst, content: content) {
            EmptyView()
        }
    }

    /// Inline (non-sticky) section header row so plain-list headers never float over rows.
    private func sectionHeaderRow<Trailing: View>(
        _ title: String,
        isFirst: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Text(title)
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: DesignMetrics.spacingSM)

            trailing()
        }
        .padding(.top, isFirst ? DesignMetrics.spacingSM : DesignMetrics.spacingLG)
        .padding(.bottom, DesignMetrics.spacingXS)
        .padding(.horizontal, rowHorizontalPadding)
        .sidebarRowChrome(isFlush: isDrawerPresentation, background: ThemePalette.clear)
    }


    private func icon(for role: SystemMailboxRoleOrder) -> SidebarIcon {
        switch role {
        case .inbox: .inbox
        case .archive: .archive
        case .drafts: .drafts
        case .sent: .sent
        case .scheduled: .scheduled
        case .trash: .trash
        case .junk: .spam
        }
    }

    private func icon(for smart: SmartView) -> SidebarIcon {
        switch smart {
        case .unread: .unread
        case .pinned: .pinned
        case .attachments: .attachments
        }
    }

    /// Fastmail chevron, pointing down when expanded and toward the trailing edge when collapsed
    /// (mirrored in right-to-left layouts).
    private func disclosureChevron(isExpanded: Bool) -> some View {
        SidebarIcon.chevronDown.image
            .resizable()
            .scaledToFit()
            .frame(width: chevronSize, height: chevronSize)
            .rotationEffect(.degrees(isExpanded ? 0 : -90))
            .flipsForRightToLeftLayoutDirection(true)
            .foregroundStyle(ThemePalette.textTertiary)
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
        sidebarSection("Mailboxes", isFirst: true) {

            ForEach(snapshot.systemMailboxes) { item in
                let isSelected = isDestinationSelected(item.destination, isInbox: item.role == .inbox)
                destinationRow(for: item.destination) {
                    sidebarRowContent(
                        icon: icon(for: item.role),
                        title: item.title,
                        isSelected: isSelected
                    ) {
                        if item.badgeCount > 0 {
                            UnreadCountBadgeView(
                                count: item.badgeCount,
                                kind: item.role == .drafts || item.role == .scheduled ? .messageCount : .unread,
                                accessibilityIdentifier: "\(item.accessibilityID).badge"
                            )
                        }
                    }
                }
                .sidebarRowChrome(
                    isFlush: isDrawerPresentation,
                    background: rowBackground(for: item.destination, isInbox: item.role == .inbox)
                )
                .accessibilityIdentifier(item.accessibilityID)
            }
        }
    }

    private var smartViewsSection: some View {
        sidebarSection("Smart Views") {

            ForEach(snapshot.smartViews) { item in
                let destination = SidebarDestination.smartView(item.smartView)
                let isSelected = isDestinationSelected(destination)
                destinationRow(for: destination) {
                    sidebarRowContent(
                        icon: icon(for: item.smartView),
                        title: item.title,
                        isSelected: isSelected
                    ) {
                        if item.count > 0 {
                            UnreadCountBadgeView(
                                count: item.count,
                                kind: item.smartView == .unread ? .unread : .messageCount,
                                accessibilityIdentifier: "sidebar.smartView.\(item.smartView.rawValue).badge"
                            )
                        }
                    }
                }
                .sidebarRowChrome(isFlush: isDrawerPresentation, background: rowBackground(for: destination))
                .accessibilityIdentifier("sidebar.smartView.\(item.smartView.rawValue)")
            }
        }
    }

    private var userLabelsSection: some View {
        sidebarSection(userSectionTitle) {
            userLabelsContent
        } trailing: {
            addLabelButton
        }
    }

    private var addLabelButton: some View {
        Button {
            editorMode = .create()
        } label: {
            SidebarIcon.add.image
                .resizable()
                .scaledToFit()
                .frame(width: smallIconSize, height: smallIconSize)
                .foregroundStyle(ThemePalette.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add \(isFolderMode ? "Folder" : "Label")")
        .accessibilityIdentifier("sidebar.labels.addButton")
    }

    @ViewBuilder
    private var userLabelsContent: some View {
            if flattenedUserItems.isEmpty && snapshot.hiddenUserMailboxCount == 0 {
                Button {
                    editorMode = .create()
                } label: {
                    sidebarRowContent(
                        icon: .add,
                        title: "New \(isFolderMode ? "Folder" : "Label")",
                        isSelected: false,
                        isDimmed: true
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sidebarRowChrome(isFlush: isDrawerPresentation, background: ThemePalette.clear)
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
    }

    private var hiddenLabelsDisclosureRow: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                isHiddenLabelsExpanded.toggle()
            }
        } label: {
            HStack(spacing: DesignMetrics.spacingMD) {
                disclosureChevron(isExpanded: isHiddenLabelsExpanded)
                    .frame(width: iconSize, height: iconSize)

                Text("Hidden \(isFolderMode ? "folders" : "labels") (\(snapshot.hiddenUserMailboxCount))")
                    .font(.subheadline)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: DesignMetrics.spacingSM)
            }
            .padding(.horizontal, rowHorizontalPadding)
            .frame(minHeight: rowMinHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sidebarRowChrome(isFlush: isDrawerPresentation, background: ThemePalette.clear)
        .accessibilityValue(isHiddenLabelsExpanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("sidebar.hiddenLabels.toggle")
    }

    @ViewBuilder
    private func userMailboxRow(_ item: FlattenedMailboxTreeItem, isHidden: Bool = false) -> some View {
        let mailbox = item.node.mailbox
        let destination = SidebarDestination.mailbox(id: mailbox.id)
        let isExpanded = expandedParentIds.contains(mailbox.id)
        let isSelected = isDestinationSelected(destination)

        HStack(spacing: 0) {
            destinationRow(for: destination) {
                sidebarRowContent(
                    icon: isFolderMode ? .folder : .label,
                    title: mailbox.name,
                    isSelected: isSelected,
                    isDimmed: isHidden,
                    indentLevel: item.depth,
                    padsTrailingEdge: false
                ) {
                    if item.hasChildren {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                toggleExpanded(mailbox.id)
                            }
                        } label: {
                            disclosureChevron(isExpanded: isExpanded)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isExpanded ? "Collapse \(mailbox.name)" : "Expand \(mailbox.name)")
                        .accessibilityIdentifier("sidebar.mailbox.\(mailbox.id).disclosure")
                    }

                    if item.node.unreadCount > 0 {
                        UnreadCountBadgeView(
                            count: item.node.unreadCount,
                            kind: .unread,
                            accessibilityIdentifier: "sidebar.mailbox.\(mailbox.id).badge"
                        )
                    }
                }
            }
            .accessibilityIdentifier("sidebar.mailbox.\(mailbox.id)")

            Menu {
                userMailboxMenuItems(for: item)
            } label: {
                SidebarIcon.more.image
                    .resizable()
                    .scaledToFit()
                    .frame(width: smallIconSize, height: smallIconSize)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .frame(width: 32, height: rowMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, max(rowHorizontalPadding - DesignMetrics.spacingXS, 0))
            .accessibilityLabel("Options for \(mailbox.name)")
            .accessibilityIdentifier("sidebar.labelMenu.\(mailbox.id)")
        }
        .opacity(isHidden ? 0.68 : 1.0)
        .sidebarRowChrome(isFlush: isDrawerPresentation, background: rowBackground(for: destination))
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
        sidebarSection("Saved Searches") {

            if snapshot.savedSearches.isEmpty {
                Button {
                    if isDrawerPresentation {
                        onDismissDrawer?()
                    }
                    router.isSearchPresented = true
                } label: {
                    sidebarRowContent(
                        icon: .search,
                        title: "Save a filter from Search",
                        isSelected: false,
                        isDimmed: true
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sidebarRowChrome(isFlush: isDrawerPresentation, background: ThemePalette.clear)
                .accessibilityIdentifier("sidebar.savedSearch.empty")
            } else {
                ForEach(snapshot.savedSearches, id: \.id) { search in
                    let destination = SidebarDestination.savedSearch(id: search.id)
                    let isSelected = isDestinationSelected(destination)
                    let symbolName = search.symbolName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    destinationRow(for: destination) {
                        sidebarRowContent(
                            icon: symbolName.isEmpty ? .search : .symbol(symbolName),
                            title: search.name,
                            isSelected: isSelected
                        )
                    }
                    .sidebarRowChrome(isFlush: isDrawerPresentation, background: rowBackground(for: destination))
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Task { await deleteSavedSearch(search) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .tint(ThemePalette.swipeDelete)
                    }
                    .accessibilityHint(search.query)
                    .accessibilityIdentifier("sidebar.savedSearch.\(search.id)")
                }
            }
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
                        SidebarIcon.settings.image
                            .resizable()
                            .scaledToFit()
                            .frame(width: smallIconSize, height: smallIconSize)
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
                        SidebarIcon.compose.image
                            .resizable()
                            .scaledToFit()
                            .frame(width: smallIconSize, height: smallIconSize)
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
                if isDrawerPresentation {
                    // Flush, full-bleed highlight (no rounded corners) with a slim leading accent bar.
                    Rectangle()
                        .fill(ThemePalette.selectedRowBackground)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(ThemePalette.accent)
                                .frame(width: 3)
                        }
                } else {
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .fill(ThemePalette.selectedRowBackground)
                }
            } else {
                ThemePalette.clear
            }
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

// MARK: - Fastmail Sidebar Icons

/// Template-rendered vector assets in `Assets.xcassets/SidebarIcons`
/// (Fastmail's 24pt / 1.5 stroke icon set).
enum SidebarAsset: String, CaseIterable, Sendable {
    case inbox = "fm-inbox"
    case archive = "fm-archive"
    case drafts = "fm-draft"
    case sent = "fm-sent"
    case scheduled = "fm-scheduled"
    case trash = "fm-trash"
    case spam = "fm-spam"
    case unread = "fm-unread"
    case pinned = "fm-pin"
    case attachments = "fm-attachment"
    case label = "fm-label"
    case folder = "fm-folder"
    case search = "fm-search"
    case settings = "fm-settings"
    case compose = "fm-compose"
    case add = "fm-add"
    case more = "fm-more"
    case chevronDown = "fm-chevron-down"

    var assetName: String { rawValue }
}

/// Monochrome sidebar icon: either a bundled Fastmail asset or a user-chosen SF Symbol
/// (e.g. a saved search's custom symbol). Every icon renders as a template image so it
/// inherits the row's text colour in Light and Dark mode.
enum SidebarIcon: Equatable, Sendable {
    case asset(SidebarAsset)
    case symbol(String)

    static let inbox = SidebarIcon.asset(.inbox)
    static let archive = SidebarIcon.asset(.archive)
    static let drafts = SidebarIcon.asset(.drafts)
    static let sent = SidebarIcon.asset(.sent)
    static let scheduled = SidebarIcon.asset(.scheduled)
    static let trash = SidebarIcon.asset(.trash)
    static let spam = SidebarIcon.asset(.spam)
    static let unread = SidebarIcon.asset(.unread)
    static let pinned = SidebarIcon.asset(.pinned)
    static let attachments = SidebarIcon.asset(.attachments)
    static let label = SidebarIcon.asset(.label)
    static let folder = SidebarIcon.asset(.folder)
    static let search = SidebarIcon.asset(.search)
    static let settings = SidebarIcon.asset(.settings)
    static let compose = SidebarIcon.asset(.compose)
    static let add = SidebarIcon.asset(.add)
    static let more = SidebarIcon.asset(.more)
    static let chevronDown = SidebarIcon.asset(.chevronDown)

    /// Falls back to the search icon when a custom SF Symbol name doesn't exist on this OS,
    /// so a stale or mistyped saved-search symbol never renders as a blank icon.
    var resolved: SidebarIcon {
        if case .symbol(let name) = self, UIImage(systemName: name) == nil {
            return .search
        }
        return self
    }

    var image: Image {
        switch resolved {
        case .asset(let asset):
            Image(asset.assetName).renderingMode(.template)
        case .symbol(let name):
            Image(systemName: name)
        }
    }
}

private extension View {
    /// Shared list-row chrome: flush (zero) insets in the drawer, hidden separators, custom background.
    func sidebarRowChrome<Background: View>(isFlush: Bool, background: Background) -> some View {
        self
            .listRowInsets(isFlush ? EdgeInsets() : nil)
            .listRowSeparator(.hidden)
            .listRowBackground(background)
    }
}
