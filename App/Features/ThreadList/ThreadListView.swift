import DesignSystem
import GRDB
import JMAPClient
import Storage
import SwiftUI
import SyncEngine

/// Primary thread list screen backed by a 120Hz UIKit `UICollectionView`,
/// sticky Pinned section, configurable swipe actions, full bulk multi-select,
/// Empty Trash/Spam shortcut, Saved Search execution, and Scheduled Send management.
public struct ThreadListView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    public let destination: SidebarDestination?

    @State private var resolvedInfo = ResolvedDestinationInfo(
        title: "Inbox",
        mailboxId: nil,
        mailboxRole: StorageConstants.MailboxRole.inbox,
        savedSearch: nil,
        isScheduled: false,
        isRealMailbox: false
    )
    @State private var resolvedInfoKey: String = ""
    @State private var destinationInfoCache = DestinationInfoCache()
    @State private var rows: [ThreadRowModel] = []
    /// What `rows` came from, `nil` if not from the database's list of threads.
    @State private var shownList: ShownThreadList?
    /// Counts the changes to the stored threads, which decides whether those shown may be kept.
    @State private var threadChanges = 0
    /// Counts the user's own actions here, after which a saved search is run at once.
    @State private var actionCount = 0
    /// Counts the writes to what a saved search shows.
    @State private var searchedDataChanges = 0
    /// Since when the local search has been waiting for the writes to stop.
    @State private var searchDueSince: ContinuousClock.Instant?
    /// Counts returns to the app, so that the dates are looked at again.
    @State private var activationCount = 0
    /// What the saved search's rows were last read for, `nil` before the first read.
    @State private var searchedFor: SearchAsked?
    /// The server's matches for the saved search shown, merged into each read of the stored mail.
    @State private var serverMatches: ServerMatches?
    @State private var serverAnswers = 0
    /// Counts the times search indexing has caught up.
    @State private var indexedCount = 0
    @State private var hasMoreLocalPages: Bool = false
    @State private var olderMail = OlderMailLoader()
    @State private var activePullToRefreshCount: Int = 0
    @State private var suppressSyncingBannerUntilIdle: Bool = false
    @State private var showSyncingNewMailBanner: Bool = false
    @State private var isRemoteSearchPending: Bool = false
    @State private var savedSearchTask: Task<Void, Never>?
    @State private var visibleThreadPreloader = VisibleThreadPreloader()
    @State private var reloads = ReloadOrder()
    @State private var savedSearchGeneration: Int = 0
    @State private var lastRemoteSavedSearchId: String?
    @State private var destinationKey: String = ""

    // Multi-select & contextual sheets/confirmations
    @State private var isMultiSelectMode: Bool = false
    @State private var selectedThreadIds: Set<String> = []
    @State private var labelMoveTarget: ThreadLabelMoveTarget?
    @State private var pendingConfirmDeleteThreads: [String] = []
    @State private var isEmptyMailboxConfirmationPresented: Bool = false

    private static let pageSize = 50

    public init(destination: SidebarDestination?) {
        self.destination = destination
    }

    private var pinnedRows: [ThreadRowModel] {
        rows.filter(\.isPinned)
    }

    private var regularRows: [ThreadRowModel] {
        rows.filter { !$0.isPinned }
    }

    private var stopsAtFetchedHistory: Bool {
        resolvedInfo.stopsAtFetchedHistory && mayStopAtHistory
    }

    /// Whether older mail can be asked for, so that a mailbox's list may end short of what is stored.
    private var mayStopAtHistory: Bool {
        !environment.isOffline
            && olderMail.state != .failed
            && environment.syncEngine != nil
    }

    private var isLoadingOlderRemote: Bool {
        olderMail.state == .loading
    }

    private var currentDestinationKey: String {
        Self.makeDestinationKey(accountId: environment.accountId, destination: destination)
    }

    /// False while switching lists, when the rows and metadata held are still the previous one's.
    private var isShowingCurrentDestination: Bool {
        destinationKey == currentDestinationKey && resolvedInfoKey == currentDestinationKey
    }

    /// Always returns up-to-date metadata for `destination` on the very first render frame,
    /// memoized per `currentDestinationKey` so a synchronous SQLite lookup runs at most once
    /// per destination change while preventing any flash of the previous mailbox/label title.
    private var displayInfo: ResolvedDestinationInfo {
        if resolvedInfoKey == currentDestinationKey {
            return resolvedInfo
        }
        return destinationInfoCache.resolve(
            key: currentDestinationKey,
            destination: destination,
            accountId: environment.accountId,
            reader: environment.database.reader
        )
    }

    private var swipeConfig: ThreadListSwipeConfig {
        ThreadListSwipeConfig(
            leading: environment.settings.leadingSwipeAction,
            trailingPrimary: environment.settings.trailingSwipeAction,
            trailingSecondary: environment.settings.trailingSecondarySwipeAction,
            isTrashOrJunk: displayInfo.isTrashOrJunk,
            canArchive: displayInfo.canArchive
        )
    }

    private var allVisibleSelected: Bool {
        !rows.isEmpty && selectedThreadIds.count >= rows.count && rows.allSatisfy { selectedThreadIds.contains($0.threadId) }
    }

    private var anySelectedUnread: Bool {
        rows.contains { selectedThreadIds.contains($0.threadId) && $0.isUnread }
    }

    private var anySelectedUnpinned: Bool {
        rows.contains { selectedThreadIds.contains($0.threadId) && !$0.isPinned }
    }

    public var body: some View {
        @Bindable var bindableRouter = router

        Group {
            if displayInfo.isScheduled {
                ScheduledSubmissionsView()
            } else {
                threadListContent
            }
        }
        .background(ThemePalette.backgroundPrimary)
        .navigationTitle(displayInfo.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            threadListToolbar
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isMultiSelectMode && !displayInfo.isScheduled {
                bulkActionToolbar
            }
        }
        .sheet(item: $labelMoveTarget) { target in
            ThreadLabelMoveSheet(target: target) {
                actionCount &+= 1
                exitMultiSelectIfNeeded()
            }
        }
        .confirmationDialog(
            emptyMailboxDialogTitle,
            isPresented: $isEmptyMailboxConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button(emptyMailboxActionTitle, role: .destructive) {
                Task { await performEmptyMailbox() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(emptyMailboxDialogMessage)
        }
        .confirmationDialog(
            deleteConfirmationTitle,
            isPresented: Binding(
                get: { !pendingConfirmDeleteThreads.isEmpty },
                set: { if !$0 { pendingConfirmDeleteThreads = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button(displayInfo.isTrashOrJunk ? "Delete Forever" : "Move to Trash", role: .destructive) {
                let ids = pendingConfirmDeleteThreads
                pendingConfirmDeleteThreads = []
                Task { await executeDelete(threadIds: ids, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {
                pendingConfirmDeleteThreads = []
            }
        } message: {
            Text(deleteConfirmationMessage)
        }
        .navigationDestination(
            isPresented: Binding(
                get: { horizontalSizeClass == .compact && router.selectedThreadID != nil },
                set: { isPresented in
                    if !isPresented && horizontalSizeClass == .compact {
                        router.selectedThreadID = nil
                    }
                }
            )
        ) {
            ThreadDetailView(threadId: router.selectedThreadID)
        }
        .task(id: DestinationResetKey(accountId: environment.accountId, destination: destination)) {
            handleDestinationChange()
        }
        .task(id: watchKey) {
            await followThreads()
        }
        .task(id: watchKey) {
            await followHeader()
        }
        .task(id: SearchWatchKey(accountId: environment.accountId, search: shownSearch)) {
            await followSearchedData()
        }
        .task(id: SearchRunKey(accountId: environment.accountId, search: shownSearch, dataChanges: searchedDataChanges, indexedCount: indexedCount, activationCount: activationCount, actionCount: actionCount, serverAnswers: serverAnswers)) {
            await runLocalSearch()
        }
        .task(id: IndexingWatchKey(accountId: environment.accountId, isSearch: resolvedInfo.savedSearch != nil)) {
            await followSearchIndexing()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                activationCount &+= 1
                refreshPreloader()
            }
        }
        // Not in the background, where the system changes the appearance for its snapshots of the app.
        .onChange(of: ThreadRenderSettingsCache.Inputs(
            environment: environment,
            isDarkMode: colorScheme == .dark,
            isCompactWidth: horizontalSizeClass == .compact
        )) {
            if scenePhase == .active {
                refreshPreloader()
            }
        }
        .background {
            SyncStatusFollower(onSyncingChange: followSyncingBanner, onStatusChange: syncStatusDidChange)
        }
        .onChange(of: environment.isOffline) { _, isOffline in
            if !isOffline {
                olderMail.retryAfterFailure()
            }
        }
        .onDisappear {
            savedSearchTask?.cancel()
            savedSearchTask = nil
            olderMail.leave()
            showSyncingNewMailBanner = false
            suppressSyncingBannerUntilIdle = false
            visibleThreadPreloader.cancel()
        }
        .accessibilityIdentifier("threadList.root")
    }

    private func refreshPreloader() {
        visibleThreadPreloader.refresh(
            isDarkMode: colorScheme == .dark, isCompactWidth: horizontalSizeClass == .compact
        )
    }

    /// Shows the "syncing" banner for a sync that takes a while, or at once on an empty list.
    private func followSyncingBanner() async {
        if environment.syncStatus.isSyncing {
            if rows.isEmpty {
                showSyncingNewMailBanner = true
            } else {
                showSyncingNewMailBanner = false
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, environment.syncStatus.isSyncing else { return }
                showSyncingNewMailBanner = true
            }
        } else {
            showSyncingNewMailBanner = false
        }
    }

    private func syncStatusDidChange(from oldStatus: SyncStatus, to newStatus: SyncStatus) {
        let isActiveSync: Bool
        switch newStatus {
        case .syncing, .bootstrapping:
            isActiveSync = true
        case .idle, .listening, .offline, .failed:
            isActiveSync = false
        }
        if !isActiveSync && activePullToRefreshCount == 0 && suppressSyncingBannerUntilIdle {
            suppressSyncingBannerUntilIdle = false
        }

        // A sync that got through shows the server can be reached again.
        if oldStatus.isSyncing {
            switch newStatus {
            case .idle, .listening:
                olderMail.retryAfterFailure()
            case .bootstrapping, .syncing, .offline, .failed:
                break
            }
        }

        if case .bootstrapping = oldStatus {
            switch newStatus {
            case .bootstrapping:
                break
            case .idle, .listening, .syncing:
                if olderMail.bootstrapEnded(succeeded: true) {
                    loadNextPageOrOlderMail()
                }
            case .offline, .failed:
                _ = olderMail.bootstrapEnded(succeeded: false)
            }
        }
    }

    private struct DestinationResetKey: Equatable {
        let accountId: String?
        let destination: SidebarDestination?
    }

    private struct WatchKey: Equatable {
        let accountId: String?
        let destination: SidebarDestination?
        let mayStopAtHistory: Bool
        let activationCount: Int
    }

    private var watchKey: WatchKey {
        WatchKey(accountId: environment.accountId, destination: destination, mayStopAtHistory: mayStopAtHistory, activationCount: activationCount)
    }

    private struct SearchWatchKey: Equatable {
        let accountId: String?
        let search: SavedSearchRecord?
    }

    private struct SearchRunKey: Equatable {
        let accountId: String?
        let search: SavedSearchRecord?
        let dataChanges: Int
        let indexedCount: Int
        let activationCount: Int
        let actionCount: Int
        let serverAnswers: Int
    }

    private struct SearchAsked: Equatable {
        let actionCount: Int
        let serverAnswers: Int
    }

    /// Whether a saved search has yet to read what would fill it.
    private var isSearchUnread: Bool {
        shownSearch != nil && searchedFor?.serverAnswers != serverAnswers
    }

    private var shownSearch: SavedSearchRecord? {
        isShowingCurrentDestination ? resolvedInfo.savedSearch : nil
    }

    private struct IndexingWatchKey: Equatable {
        let accountId: String?
        let isSearch: Bool
    }

    // MARK: - Main Content

    @ViewBuilder
    private var threadListContent: some View {
        VStack(spacing: 0) {
            if let savedSearch = displayInfo.savedSearch {
                savedSearchHeader(savedSearch)
            }

            if displayInfo.isTrashOrJunk && !rows.isEmpty && !isMultiSelectMode {
                trashOrJunkActionBar
            }

            if isMultiSelectMode {
                multiSelectHeaderBar
            }

            ZStack(alignment: .bottom) {
                if rows.isEmpty && !isRemoteSearchPending && !isSearchUnread && !isLoadingOlderRemote && destinationKey == currentDestinationKey {
                    emptyStateView
                } else {
                    ThreadListCollectionViewRepresentable(
                        pinned: pinnedRows,
                        regular: regularRows,
                        activeThreadId: router.selectedThreadID,
                        isMultiSelectMode: isMultiSelectMode,
                        selectedThreadIds: selectedThreadIds,
                        isLoadingOlderRemote: isLoadingOlderRemote,
                        hasMoreLocalPages: hasMoreLocalPages,
                        canLoadOlder: isShowingCurrentDestination && olderMail.state == .idle && !environment.isOffline
                            && environment.syncEngine != nil,
                        destinationKey: destinationKey,
                        swipeConfig: swipeConfig,
                        footer: displayInfo.coverageNote,
                        callbacks: ThreadListCollectionCallbacks(
                            onSelectThread: { threadId in
                                ThreadPerfLogger.markTap(threadId: threadId, source: "threadList")
                                if router.isSidebarDrawerOpen {
                                    router.closeSidebarDrawer()
                                }
                                let row = (pinnedRows + regularRows).first { $0.threadId == threadId }
                                router.openThreadFromList(threadId, header: row.map {
                                    ThreadOpeningHeader(threadId: threadId, subject: $0.subject, senders: $0.senderText)
                                })
                            },
                            onToggleMultiSelect: { threadId in
                                toggleSelection(threadId)
                            },
                            onSwipeAction: { action, model in
                                handleSwipeAction(action, on: model)
                            },
                            onPullToRefresh: { finish in
                                Task { @MainActor in
                                    activePullToRefreshCount += 1
                                    olderMail.retryAfterFailure()
                                    suppressSyncingBannerUntilIdle = true
                                    defer {
                                        activePullToRefreshCount = max(0, activePullToRefreshCount - 1)
                                        showSyncingNewMailBanner = false
                                        if activePullToRefreshCount == 0 && !environment.syncStatus.isSyncing {
                                            if case .bootstrapping = environment.syncStatus {
                                                // Keep suppressed until bootstrap finishes
                                            } else {
                                                suppressSyncingBannerUntilIdle = false
                                            }
                                        }
                                        finish()
                                    }
                                    await withTaskGroup(of: Void.self) { group in
                                        group.addTask {
                                            await environment.triggerSync()
                                        }
                                        group.addTask {
                                            try? await Task.sleep(for: .seconds(15))
                                        }
                                        await group.next()
                                        group.cancelAll()
                                    }
                                    if resolvedInfo.savedSearch != nil {
                                        lastRemoteSavedSearchId = nil
                                        startSavedSearchStream()
                                    }
                                }
                            },
                            onReachBottom: {
                                loadNextPageOrOlderMail()
                            },
                            onVisibleThreadsChanged: { threadIds in
                                visibleThreadPreloader.update(
                                    threadIds: threadIds,
                                    environment: environment,
                                    isDarkMode: colorScheme == .dark,
                                    isCompactWidth: horizontalSizeClass == .compact
                                )
                            }
                        )
                    )
                }

                ThreadListLoadingBanner(
                    isLoadingOlderRemote: isLoadingOlderRemote,
                    isPullToRefreshing: activePullToRefreshCount > 0 || suppressSyncingBannerUntilIdle,
                    cachedRowCount: rows.count,
                    mailboxTotalThreads: displayInfo.totalThreads,
                    syncingBannerVisible: showSyncingNewMailBanner
                )
            }
        }
    }

    // MARK: - Contextual Header Bars

    private func savedSearchHeader(_ search: SavedSearchRecord) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ThemePalette.accent)

            Text(search.query)
                .font(Typography.monoCaption)
                .foregroundStyle(ThemePalette.textSecondary)
                .lineLimit(1)

            Spacer()

            if isRemoteSearchPending {
                ProgressView()
                    .controlSize(.small)
                    .tint(ThemePalette.accent)
            }
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.vertical, DesignMetrics.spacingSM)
        .background(ThemePalette.backgroundSecondary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityIdentifier("threadList.savedSearchHeader")
    }

    private var emptyMailboxActionTitle: String {
        displayInfo.isTrash ? "Empty Trash" : "Empty Spam"
    }

    private var emptyMailboxDialogTitle: String {
        displayInfo.isTrash ? "Empty Trash?" : "Empty Spam?"
    }

    private var emptyMailboxDialogMessage: String {
        let message = "All messages in \(displayInfo.title) will be permanently deleted. Copies in other mailboxes will not be affected. This cannot be undone."
        // The server can't be asked for mail that isn't stored here.
        return environment.isOffline ? message + " While offline, only messages on this device are deleted." : message
    }

    private var deleteConfirmationTitle: String {
        let count = pendingConfirmDeleteThreads.count
        if displayInfo.isTrashOrJunk {
            return count == 1 ? "Delete Conversation Forever?" : "Delete \(count) Visible Conversations Forever?"
        }
        return count == 1 ? "Move Conversation to Trash?" : "Move \(count) Visible Conversations to Trash?"
    }

    private var deleteConfirmationMessage: String {
        let count = pendingConfirmDeleteThreads.count
        if displayInfo.isTrashOrJunk {
            if count == 1 {
                return "Messages from this conversation in \(displayInfo.title) will be permanently deleted. Copies in other mailboxes will not be affected."
            }
            return "Messages from the \(count) selected visible conversations in \(displayInfo.title) will be permanently deleted. Copies in other mailboxes will not be affected."
        }
        if count == 1 {
            return "Messages from this conversation in \(displayInfo.title) will be moved to Trash."
        }
        return "Messages from the \(count) selected visible conversations will be moved to Trash."
    }

    private var trashOrJunkActionBar: some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            Image(systemName: displayInfo.isTrash ? "trash" : "exclamationmark.octagon")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ThemePalette.destructive)

            Text(
                displayInfo.isTrash
                    ? "Messages in Trash can be cleared permanently."
                    : "Spam messages can be cleared permanently."
            )
            .font(Typography.previewSnippet)
            .foregroundStyle(ThemePalette.textSecondary)
            .lineLimit(2)

            Spacer(minLength: DesignMetrics.spacingSM)

            Button {
                isEmptyMailboxConfirmationPresented = true
            } label: {
                Text(emptyMailboxActionTitle)
                    .font(Typography.labelPill)
                    .foregroundStyle(ThemePalette.destructive)
                    .padding(.horizontal, DesignMetrics.spacingMD)
                    .padding(.vertical, DesignMetrics.spacingXS + 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(ThemePalette.backgroundElevated)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(ThemePalette.destructive.opacity(0.45), lineWidth: DesignMetrics.hairlineWidth)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("threadList.emptyMailboxButton")
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.vertical, DesignMetrics.spacingSM)
        .background(ThemePalette.backgroundSecondary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityIdentifier("threadList.trashJunkBar")
    }

    private var multiSelectHeaderBar: some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            Text(
                selectedThreadIds.isEmpty
                    ? "Select conversations"
                    : "\(selectedThreadIds.count) selected"
            )
            .font(Typography.buttonLabel)
            .foregroundStyle(ThemePalette.textPrimary)

            Spacer()

            Button {
                if allVisibleSelected {
                    selectedThreadIds.removeAll()
                } else {
                    selectedThreadIds = Set(rows.map(\.threadId))
                }
            } label: {
                Text(allVisibleSelected ? "Deselect All" : "Select All Visible")
                    .font(Typography.buttonLabel)
                    .foregroundStyle(ThemePalette.accent)
            }
            .buttonStyle(.plain)
            .disabled(rows.isEmpty)
            .accessibilityIdentifier("threadList.selectAllButton")
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.vertical, DesignMetrics.spacingSM + 2)
        .background(ThemePalette.backgroundSecondary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityIdentifier("threadList.multiSelectHeader")
    }

    // MARK: - Bulk Action Toolbar

    private var bulkActionToolbar: some View {
        let hasSelection = !selectedThreadIds.isEmpty

        return VStack(spacing: 0) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            HStack(spacing: 0) {
                if displayInfo.canArchive {
                    bulkToolbarButton(
                        title: "Archive",
                        systemImage: "archivebox",
                        tint: ThemePalette.swipeArchive,
                        disabled: !hasSelection,
                        accessibilityID: "threadList.bulk.archive"
                    ) {
                        let ids = Array(selectedThreadIds)
                        Task { await executeArchive(threadIds: ids) }
                    }
                }

                bulkToolbarButton(
                    title: displayInfo.isTrashOrJunk ? "Delete" : "Trash",
                    systemImage: "trash",
                    tint: ThemePalette.destructive,
                    disabled: !hasSelection,
                    accessibilityID: "threadList.bulk.delete"
                ) {
                    let ids = Array(selectedThreadIds)
                    Task { await executeDelete(threadIds: ids, confirmed: false) }
                }

                bulkToolbarButton(
                    title: anySelectedUnread ? "Read" : "Unread",
                    systemImage: anySelectedUnread ? "envelope.open" : "envelope.badge",
                    tint: ThemePalette.accent,
                    disabled: !hasSelection,
                    accessibilityID: "threadList.bulk.toggleRead"
                ) {
                    let ids = Array(selectedThreadIds)
                    let markRead = anySelectedUnread
                    Task { await executeSetRead(threadIds: ids, isRead: markRead) }
                }

                bulkToolbarButton(
                    title: anySelectedUnpinned ? "Pin" : "Unpin",
                    systemImage: anySelectedUnpinned ? "pin" : "pin.slash",
                    tint: ThemePalette.pinHighlight,
                    disabled: !hasSelection,
                    accessibilityID: "threadList.bulk.togglePin"
                ) {
                    let ids = Array(selectedThreadIds)
                    let markPinned = anySelectedUnpinned
                    Task { await executeSetPinned(threadIds: ids, isPinned: markPinned) }
                }

                bulkToolbarButton(
                    title: environment.settings.mailboxMode == .labels ? "Label" : "Move",
                    systemImage: environment.settings.mailboxMode == .labels ? "tag" : "folder",
                    tint: ThemePalette.swipeMove,
                    disabled: !hasSelection,
                    accessibilityID: "threadList.bulk.move"
                ) {
                    labelMoveTarget = ThreadLabelMoveTarget(
                        threadIds: Array(selectedThreadIds),
                        currentMailboxId: resolvedInfo.mailboxId,
                        currentMailboxRole: resolvedInfo.mailboxRole,
                        isRealMailbox: resolvedInfo.isRealMailbox
                    )
                }
            }
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(ThemePalette.backgroundElevated)
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .preference(key: ToastBottomBarHeightPreferenceKey.self, value: proxy.size.height)
            }
        }
        .accessibilityIdentifier("threadList.bulkToolbar")
    }

    private func bulkToolbarButton(
        title: String,
        systemImage: String,
        tint: Color,
        disabled: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.medium))
                Text(title)
                    .font(Typography.labelPill)
                    .lineLimit(1)
            }
            .foregroundStyle(disabled ? ThemePalette.textTertiary : tint)
            .frame(maxWidth: .infinity, minHeight: DesignMetrics.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityIdentifier(accessibilityID)
    }

    // MARK: - Navigation Toolbar

    @ToolbarContentBuilder
    private var threadListToolbar: some ToolbarContent {
        if horizontalSizeClass == .compact && !isMultiSelectMode {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                        router.openSidebarDrawer()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .foregroundStyle(ThemePalette.textPrimary)
                }
                .accessibilityLabel("Sidebar")
                .accessibilityIdentifier("threadList.sidebarButton")
            }
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            if !displayInfo.isScheduled && !rows.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if isMultiSelectMode {
                            isMultiSelectMode = false
                            selectedThreadIds.removeAll()
                        } else {
                            isMultiSelectMode = true
                        }
                    }
                } label: {
                    Text(isMultiSelectMode ? "Done" : "Select")
                        .font(Typography.buttonLabel)
                        .foregroundStyle(ThemePalette.accent)
                }
                .accessibilityIdentifier("threadList.selectButton")
            }

            if !isMultiSelectMode {
                Button {
                    router.isSearchPresented = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(ThemePalette.textPrimary)
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("threadList.searchButton")

                Button {
                    router.presentCompose(.new())
                } label: {
                    Image(systemName: "square.and.pencil")
                        .foregroundStyle(ThemePalette.accent)
                }
                .accessibilityLabel("Compose")
                .accessibilityIdentifier("threadList.composeButton")
            }
        }
    }

    // MARK: - Empty States

    @ViewBuilder
    private var emptyStateView: some View {
        if let savedSearch = displayInfo.savedSearch {
            EmptyMailboxView.noSearchResults(
                query: savedSearch.query,
                accessibilityIdentifier: "threadList.empty.savedSearch"
            )
        } else if displayInfo.mailboxRole == StorageConstants.MailboxRole.inbox {
            EmptyMailboxView.inboxZero(accessibilityIdentifier: "threadList.empty.inbox")
        } else if displayInfo.isArchive {
            EmptyMailboxView(
                systemImage: "archivebox",
                title: "No messages in All Mail",
                message: "Archived and stored conversations will appear here.",
                accessibilityIdentifier: "threadList.empty.allMail"
            )
        } else if displayInfo.isTrash {
            EmptyMailboxView(
                systemImage: "trash",
                title: "Trash is empty",
                message: "Deleted conversations appear here before permanent removal.",
                accessibilityIdentifier: "threadList.empty.trash"
            )
        } else if displayInfo.isJunk {
            EmptyMailboxView(
                systemImage: "checkmark.shield",
                title: "No spam",
                message: "Messages marked as spam will appear here.",
                accessibilityIdentifier: "threadList.empty.junk"
            )
        } else if case .smartView(let smart) = destination {
            switch smart {
            case .unread:
                EmptyMailboxView(
                    systemImage: "envelope.open",
                    title: "No unread messages",
                    message: displayInfo.coverageNote ?? "You’ve read everything across your mailboxes.",
                    accessibilityIdentifier: "threadList.empty.unread"
                )
            case .pinned:
                EmptyMailboxView(
                    systemImage: "pin",
                    title: "No pinned conversations",
                    message: displayInfo.coverageNote ?? "Pin important threads to keep them at the top of your inbox.",
                    accessibilityIdentifier: "threadList.empty.pinned"
                )
            case .attachments:
                EmptyMailboxView(
                    systemImage: "paperclip",
                    title: "No attachments found",
                    message: displayInfo.coverageNote ?? "Conversations with files or documents will appear here.",
                    accessibilityIdentifier: "threadList.empty.attachments"
                )
            }
        } else {
            EmptyMailboxView(
                systemImage: "folder",
                title: "No messages in \(displayInfo.title)",
                message: "Conversations assigned to this mailbox will appear here.",
                accessibilityIdentifier: "threadList.empty.generic"
            )
        }
    }

    // MARK: - Data Loading & Keyset Pagination

    private static func makeDestinationKey(accountId: String?, destination: SidebarDestination?) -> String {
        let acct = accountId ?? ""
        switch destination {
        case .mailbox(let id):
            return "\(acct)|mailbox|\(id)"
        case .smartView(let smart):
            return "\(acct)|smart|\(smart.rawValue)"
        case .savedSearch(let id):
            return "\(acct)|search|\(id)"
        case .scheduled:
            return "\(acct)|scheduled"
        case .none:
            return "\(acct)|default-inbox"
        }
    }

    private func handleDestinationChange() {
        savedSearchTask?.cancel()
        savedSearchTask = nil
        olderMail.open(currentDestinationKey)
        visibleThreadPreloader.cancel()
        reloads.invalidate()
        reloads.pageLimit = Self.pageSize
        savedSearchGeneration &+= 1
        lastRemoteSavedSearchId = nil
        // Back on the same list, what was built for it can be taken over.
        if destinationKey != currentDestinationKey {
            shownList = nil
        }
        isMultiSelectMode = false
        selectedThreadIds.removeAll()
        hasMoreLocalPages = false
        isRemoteSearchPending = false
        // `followThreads` loads it.
    }

    /// Reloads whenever what the list shows changes, and for no other write.
    /// Loads the list, and again after each write to the stored threads. The first load is this too.
    private func followThreads() async {
        // Without an account there is nothing to follow, only the list to empty.
        guard environment.accountId != nil else {
            await reloadCurrentDestination()
            return
        }
        // Nothing is read here: the reload reads the threads, once for all the writes made while it last ran.
        await follow(
            environment.database.reader,
            isDuplicate: { _, _ in false },
            regions: [Table("thread_mailbox_summaries")]
        ) { _ in
            0
        } onChange: { _ in
            threadChanges &+= 1
            await reloadCurrentDestination()
        }
    }

    /// Follows the rest of what the list shows: the mailbox, its labels and how far its mail goes back. A change
    /// to those alone, such as a mailbox's count, reads no threads.
    private func followHeader() async {
        guard let accountId = environment.accountId else { return }
        let destination = destination
        let mayStop = mayStopAtHistory
        await follow(environment.database.reader, isDuplicate: { _, _ in false }) { db in
            // The limit is left out of the comparison below.
            try ThreadListDataLoader.fetchHeader(
                destination, accountId: accountId, limit: 0, mayStopAtHistory: mayStop, in: db
            )
        } onChange: { header in
            // Until there is something to compare with, `followThreads` is loading it.
            guard let shown = shownList?.content else { return }
            var header = header
            header.page = header.page.map {
                ThreadListPageQuery(
                    accountId: $0.accountId, mailboxId: $0.mailboxId,
                    limit: shown.page?.limit ?? 0, notOlderThan: $0.notOlderThan
                )
            }
            if !header.hasSameHeader(as: shown) {
                await reloadCurrentDestination(keepingThreads: true)
            }
        }
    }

    private func followSearchedData() async {
        guard shownSearch != nil else { return }
        await follow(
            environment.database.reader,
            isDuplicate: { _, _ in false },
            regions: ThreadListDataLoader.searchedRegions
        ) { _ in
            0
        } onChange: { _ in
            searchedDataChanges &+= 1
        }
    }

    /// Shows what a saved search matches: the stored mail, and what the server matched once it has answered.
    /// Only this sets a saved search's rows.
    ///
    /// Each change cancels this and starts it again. One sync writes several times over, and the search is dear,
    /// so it waits for the writes to stop, unless nothing is shown yet, the server has answered or the user has
    /// just acted here. It is too dear to run after each batch of the indexer too: `followSearchIndexing` has it
    /// run again once that has caught up.
    private func runLocalSearch() async {
        guard let accountId = environment.accountId, let query = shownSearch?.query else { return }
        let targetKey = currentDestinationKey
        let asked = SearchAsked(actionCount: actionCount, serverAnswers: serverAnswers)
        if asked == searchedFor {
            let since = searchDueSince ?? .now
            searchDueSince = since
            // Writes that never stop still get an answer a second.
            try? await Task.sleep(until: min(.now + .milliseconds(200), since + .seconds(1)), clock: .continuous)
            guard !Task.isCancelled else { return }
        }
        searchDueSince = nil
        let server = serverMatches
        let found = try? await environment.database.reader.read { db in
            try ThreadListDataLoader.savedSearchRows(query: query, server: server, accountId: accountId, in: db)
        }
        guard let found, !Task.isCancelled, currentDestinationKey == targetKey else { return }
        searchedFor = asked
        serverMatches?.storedIds.formUnion(found.storedIds)
        if rows != found.rows {
            rows = found.rows
        }
    }

    private func followSearchIndexing() async {
        guard let accountId = environment.accountId, resolvedInfo.savedSearch != nil else { return }
        var wasIndexing = false
        await follow(environment.database.reader) { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM emails WHERE accountId = ? AND needsFtsIndex = 1)",
                arguments: [accountId]
            ) ?? false
        } onChange: { isIndexing in
            if wasIndexing, !isIndexing {
                indexedCount &+= 1
            }
            wasIndexing = isIndexing
        }
    }

    private func forgetSearch() {
        searchedFor = nil
        serverMatches = nil
    }

    private func clearRows() {
        rows = []
        shownList = nil
        forgetSearch()
    }

    /// `keepingThreads` reads no threads, unless some have changed since those shown were read.
    private func reloadCurrentDestination(keepingThreads: Bool = false) async {
        let reload = reloads.begin()
        let targetKey = Self.makeDestinationKey(accountId: environment.accountId, destination: destination)

        guard let accountId = environment.accountId else {
            let fallback = ThreadListDataLoader.fallbackDestinationInfo(for: destination)
            resolvedInfo = fallback
            resolvedInfoKey = targetKey
            destinationInfoCache.update(key: targetKey, info: fallback)
            clearRows()
            destinationKey = targetKey
            return
        }

        let isSameDestination = (destinationKey == targetKey)
        let limit = isSameDestination ? max(reloads.pageLimit, rows.count) : Self.pageSize
        let mayStop = mayStopAtHistory
        let destination = destination
        // Assigned only when it differs, so that the screen is not drawn again for nothing.
        if reloads.pageLimit != limit {
            reloads.pageLimit = limit
        }

        let changes = threadChanges
        let kept = keepingThreads && shownList?.threadChanges == changes ? shownList?.content : nil

        // Read and built off the main actor.
        let content: ThreadListContent
        do {
            content = try await environment.database.reader.read { db in
                try ThreadListDataLoader.fetchContent(
                    destination, accountId: accountId, limit: limit, mayStopAtHistory: mayStop, keepingThreadsOf: kept, in: db
                )
            }
        } catch {
            guard !Task.isCancelled, !reloads.isSuperseded(reload) else { return }
            if !isSameDestination {
                let fallback = ThreadListDataLoader.fallbackDestinationInfo(for: destination)
                resolvedInfo = fallback
                resolvedInfoKey = targetKey
                destinationInfoCache.update(key: targetKey, info: fallback)
                clearRows()
            }
            destinationKey = targetKey
            return
        }
        let previous = shownList
        let isUnchanged = isSameDestination && previous?.content == content
        let built = isUnchanged ? [] : await ThreadListDataLoader.buildRows(content, reusing: previous)
        guard !Task.isCancelled, !reloads.isSuperseded(reload) else { return }

        let info = content.info
        if resolvedInfo != info || resolvedInfoKey != targetKey {
            resolvedInfo = info
            resolvedInfoKey = targetKey
            destinationInfoCache.update(key: targetKey, info: info)
        }

        if let saved = info.savedSearch {
            shownList = ShownThreadList(content: content, rows: [], threadChanges: changes)
            // Only invoke a remote JMAP search when the saved search destination changes (or on pull-to-refresh).
            // The stored mail is followed by `runLocalSearch`.
            if lastRemoteSavedSearchId != saved.id {
                lastRemoteSavedSearchId = saved.id
                if destinationKey != targetKey {
                    rows = []
                    forgetSearch()
                }
                startSavedSearchStream()
            }
            destinationKey = targetKey
            return
        }

        reloads.show(reload)
        if isUnchanged {
            shownList?.threadChanges = changes
        } else {
            shownList = ShownThreadList(content: content, rows: built, threadChanges: changes)
            // The content holds more than the rows show, such as the mailbox's count.
            if rows != built {
                rows = built
            }
        }
        destinationKey = targetKey
        guard !info.isScheduled, info.mailboxId != nil else { return }
        hasMoreLocalPages = content.hasMore

        if isMultiSelectMode {
            let validIds = Set(rows.map(\.threadId))
            selectedThreadIds = selectedThreadIds.intersection(validIds)
        }
        olderMail.historyIs(content.reach)
        // With no row to scroll to, nothing else would ask for the older mail.
        if rows.isEmpty, stopsAtFetchedHistory, case .since = content.reach {
            loadNextPageOrOlderMail()
        }
    }

    private func loadNextPageOrOlderMail() {
        guard isShowingCurrentDestination,
              let accountId = environment.accountId,
              let mailboxId = resolvedInfo.mailboxId,
              !resolvedInfo.isScheduled,
              resolvedInfo.savedSearch == nil
        else { return }

        let targetMailboxId = mailboxId

        // 1. More local SQLite pages: reload with more rows. Appending a page fetched on its own could lose
        // it to a reload running at the same time.
        if hasMoreLocalPages {
            reloads.askForPage(after: rows.count, size: Self.pageSize)
            let asked = reloads.latest
            Task { @MainActor in
                // A reload begun since, and already shown, has the page.
                guard !reloads.isSuperseded(asked) else { return }
                await reloadCurrentDestination()
            }
            return
        }

        // 2. Local SQLite pages exhausted: automatically paginate older mail from JMAP server.
        // If an initial bootstrap sync is still populating the 90-day window, defer until
        // bootstrap finishes so pagination resumes automatically without requiring another scroll.
        if case .bootstrapping = environment.syncStatus {
            if resolvedInfo.isRealMailbox && !environment.isOffline {
                olderMail.waitForBootstrap()
            }
            return
        }
        guard resolvedInfo.isRealMailbox,
              !environment.isOffline,
              let engine = environment.syncEngine
        else { return }

        let shownIds = Set(rows.map(\.threadId))
        olderMail.load(
            page: {
                let result = try await engine.loadOlderMail(inMailbox: targetMailboxId, limit: Self.pageSize)
                // Switching lists cancels the load, and the limit is then the new list's.
                if !Task.isCancelled {
                    reloads.pageLimit += result.fetchedCount
                }
                return result
            },
            addedRow: {
                try await ThreadListDataLoader.hasThread(
                    outside: shownIds,
                    accountId: accountId,
                    mailboxId: targetMailboxId,
                    stoppingAtHistory: stopsAtFetchedHistory,
                    from: environment.database.reader
                )
            },
            show: { await reloadCurrentDestination() }
        )
    }

    /// Asks the server. Its answer goes to `runLocalSearch`, which shows it.
    private func startSavedSearchStream() {
        savedSearchTask?.cancel()
        savedSearchGeneration &+= 1
        let gen = savedSearchGeneration

        // Without an engine, `runLocalSearch` shows what is stored.
        guard let query = resolvedInfo.savedSearch?.query, let engine = environment.syncEngine else {
            isRemoteSearchPending = false
            return
        }
        isRemoteSearchPending = true
        savedSearchTask = Task { @MainActor in
            let stream = engine.searchCoordinator.searchStream(
                query: query,
                limit: 100,
                collapseByThread: true
            )
            for await snapshot in stream {
                guard !Task.isCancelled, savedSearchGeneration == gen else { return }
                // A search that failed leaves the last answer standing.
                if !snapshot.isRemotePending, snapshot.remoteError == nil {
                    serverMatches = ServerMatches(query: query, items: snapshot.serverItems)
                    serverAnswers &+= 1
                }
                isRemoteSearchPending = snapshot.isRemotePending
            }
            guard !Task.isCancelled, savedSearchGeneration == gen else { return }
            isRemoteSearchPending = false
        }
    }

    // MARK: - Selection & Swipe Mutations

    private func toggleSelection(_ threadId: String) {
        if selectedThreadIds.contains(threadId) {
            selectedThreadIds.remove(threadId)
        } else {
            selectedThreadIds.insert(threadId)
        }
    }

    private func exitMultiSelectIfNeeded() {
        if isMultiSelectMode {
            isMultiSelectMode = false
            selectedThreadIds.removeAll()
        }
    }

    /// Returns `true` when the action executes immediately, or `false` when a confirmation dialog is pending.
    private func handleSwipeAction(_ action: SwipeAction, on model: ThreadRowModel) -> Bool {
        switch action {
        case .archive:
            guard resolvedInfo.canArchive else { return false }
            Task { await executeArchive(threadIds: [model.threadId]) }
            return true
        case .delete:
            let requiresConfirmation = resolvedInfo.isTrashOrJunk || environment.settings.confirmBeforeDelete
            if requiresConfirmation {
                pendingConfirmDeleteThreads = [model.threadId]
                return false
            }
            Task { await executeDelete(threadIds: [model.threadId], confirmed: true) }
            return true
        case .toggleRead:
            Task { await executeSetRead(threadIds: [model.threadId], isRead: model.isUnread) }
            return true
        case .togglePin:
            Task { await executeSetPinned(threadIds: [model.threadId], isPinned: !model.isPinned) }
            return true
        case .move:
            labelMoveTarget = ThreadLabelMoveTarget(
                threadIds: [model.threadId],
                currentMailboxId: resolvedInfo.mailboxId,
                currentMailboxRole: resolvedInfo.mailboxRole,
                isRealMailbox: resolvedInfo.isRealMailbox
            )
            return true
        case .none:
            return false
        }
    }

    /// What every action does once recorded: the selection has been acted on. The list follows the database.
    private func finishListAction(closing threadIds: [String] = []) {
        actionCount &+= 1
        if let active = router.selectedThreadID, threadIds.contains(active) {
            router.selectedThreadID = nil
        }
        exitMultiSelectIfNeeded()
    }

    private func showMovedBanner(_ message: String, systemImage: String, snapshots: [EmailMailboxUndoSnapshot]) {
        let undoGuard = OneShotUndoGuard()
        router.showUndoBanner(
            message: message,
            systemImage: systemImage,
            onUndo: {
                guard undoGuard.tryInvoke() else { return }
                Task {
                    await restoreMailboxes(snapshots: snapshots)
                }
            }
        )
    }

    private func executeArchive(threadIds: [String]) async {
        guard !threadIds.isEmpty,
              resolvedInfo.canArchive,
              let currentMailboxId = resolvedInfo.mailboxId,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        let isInbox = resolvedInfo.isInbox
        var snapshots: [EmailMailboxUndoSnapshot] = []
        await router.perform("archive", engine: engine, write: { outbox in
            snapshots = try await ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
                inMailboxId: currentMailboxId,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            if isInbox {
                return try await outbox.archive(emailIds: emailIds)
            }
            guard let archiveId = try await ThreadListDataLoader.fetchArchiveMailboxId(
                accountId: accountId,
                from: environment.database.reader
            ) else {
                throw SyncEngineError.mailboxNotFound(StorageConstants.MailboxRole.archive)
            }
            return try await outbox.moveToMailbox(
                emailIds: emailIds,
                toMailboxId: archiveId,
                fromMailboxId: currentMailboxId
            )
        }) {
            finishListAction(closing: threadIds)
            let count = threadIds.count
            showMovedBanner(
                count == 1 ? "Archived conversation" : "Archived \(count) conversations",
                systemImage: "archivebox",
                snapshots: snapshots
            )
        }
    }

    private func executeDelete(threadIds: [String], confirmed: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        let requiresConfirmation = !confirmed && (resolvedInfo.isTrashOrJunk || environment.settings.confirmBeforeDelete)
        if requiresConfirmation {
            pendingConfirmDeleteThreads = threadIds
            return
        }

        let count = threadIds.count
        if resolvedInfo.isTrashOrJunk {
            // CRITICAL: Always scope permanent deletion strictly to the current Trash/Spam mailbox
            // so messages from the same conversation living in Inbox, Sent, or Archive are never destroyed.
            guard resolvedInfo.isRealMailbox, let currentMailboxId = resolvedInfo.mailboxId else { return }
            await router.perform("delete", engine: engine, write: { outbox in
                let snapshots = try await ThreadListDataLoader.snapshotEmails(
                    accountId: accountId,
                    threadIds: threadIds,
                    inMailboxId: currentMailboxId,
                    from: environment.database.reader
                )
                return [try await outbox.deletePermanently(emailIds: snapshots.map(\.emailId), from: .mailbox(currentMailboxId))]
            }) {
                finishListAction(closing: threadIds)
                router.showUndoBanner(
                    message: count == 1 ? "Deleted permanently" : "Deleted \(count) conversations permanently",
                    systemImage: "trash",
                    onUndo: nil
                )
            }
        } else {
            // Scope move-to-trash to the current mailbox when viewing a concrete mailbox.
            let scopedMailboxId: String? = resolvedInfo.isRealMailbox ? resolvedInfo.mailboxId : nil
            let excludedRoles: Set<String> = scopedMailboxId == nil ? [StorageConstants.MailboxRole.trash] : []
            var snapshots: [EmailMailboxUndoSnapshot] = []
            await router.perform("move to Trash", engine: engine, write: { outbox in
                snapshots = try await ThreadListDataLoader.snapshotEmails(
                    accountId: accountId,
                    threadIds: threadIds,
                    inMailboxId: scopedMailboxId,
                    excludingRoles: excludedRoles,
                    from: environment.database.reader
                )
                return try await outbox.moveToTrash(emailIds: snapshots.map(\.emailId))
            }) {
                finishListAction(closing: threadIds)
                showMovedBanner(
                    count == 1 ? "Moved to Trash" : "Moved \(count) conversations to Trash",
                    systemImage: "trash",
                    snapshots: snapshots
                )
            }
        }
    }

    /// The messages of these threads that the list's read and pin actions apply to.
    private func listScopedEmailIds(threadIds: [String], accountId: String) async throws -> [String] {
        let scopedMailboxId: String? = resolvedInfo.isRealMailbox ? resolvedInfo.mailboxId : nil
        let excludedRoles: Set<String> = scopedMailboxId == nil
            ? [StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
            : []
        return try await ThreadListDataLoader.snapshotEmails(
            accountId: accountId,
            threadIds: threadIds,
            inMailboxId: scopedMailboxId,
            excludingRoles: excludedRoles,
            from: environment.database.reader
        ).map(\.emailId)
    }

    private func executeSetRead(threadIds: [String], isRead: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        await router.perform("update read status", engine: engine, write: { outbox in
            let emailIds = try await listScopedEmailIds(threadIds: threadIds, accountId: accountId)
            return [try await outbox.markRead(emailIds: emailIds, isRead: isRead)]
        }) {
            finishListAction()
        }
    }

    private func executeSetPinned(threadIds: [String], isPinned: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        await router.perform("update pin status", engine: engine, write: { outbox in
            let emailIds = try await listScopedEmailIds(threadIds: threadIds, accountId: accountId)
            return [try await outbox.setPinned(emailIds: emailIds, isPinned: isPinned)]
        }) {
            finishListAction()
        }
    }

    private func performEmptyMailbox() async {
        guard let mailboxId = resolvedInfo.mailboxId,
              let engine = environment.syncEngine
        else { return }

        await router.perform("empty the mailbox", engine: engine, write: {
            try await $0.emptyMailbox(mailboxId: mailboxId)
        }) {
            router.selectedThreadID = nil
            finishListAction()
            router.showUndoBanner(
                message: resolvedInfo.isTrash ? "Emptied Trash" : "Emptied Spam",
                systemImage: "trash",
                onUndo: nil
            )
        }
    }

    /// Restores emails back to their exact pre-mutation mailbox memberships for Undo Archive / Undo Trash,
    /// batching identical patches and surfacing any error to the user.
    private func restoreMailboxes(snapshots: [EmailMailboxUndoSnapshot]) async {
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine,
              !snapshots.isEmpty
        else { return }

        await router.perform("undo everything", engine: engine, write: { outbox in
            let emailIds = snapshots.map(\.emailId)
            let currentByEmailId: [String: Set<String>] = try await environment.database.reader.read { db in
                let placeholders = Array(repeating: "?", count: emailIds.count).joined(separator: ", ")
                var args: [any DatabaseValueConvertible] = [accountId]
                args.append(contentsOf: emailIds)
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT id, mailboxIdsJson FROM emails WHERE accountId = ? AND id IN (\(placeholders))",
                    arguments: StatementArguments(args)
                )
                var result: [String: Set<String>] = [:]
                for row in rows {
                    let id: String = row["id"]
                    let mbJson: String = row["mailboxIdsJson"]
                    result[id] = StorageJSON.parseMailboxIDs(from: mbJson)
                }
                return result
            }

            var groupedPatches: [PatchObject: [String]] = [:]
            for snap in snapshots where !snap.previousMailboxIds.isEmpty {
                let currentIds = currentByEmailId[snap.emailId] ?? []
                var patch = PatchObject()
                for mb in currentIds where !snap.previousMailboxIds.contains(mb) {
                    patch.setMailbox(mb, included: false)
                }
                for mb in snap.previousMailboxIds where !currentIds.contains(mb) {
                    patch.setMailbox(mb, included: true)
                }
                if !patch.isEmpty {
                    groupedPatches[patch, default: []].append(snap.emailId)
                }
            }

            var records: [PendingMutationRecord?] = []
            for (patch, ids) in groupedPatches {
                records.append(try await outbox.enqueueEmailPatch(emailIds: ids, patch: patch))
            }
            return records
        }) {
            actionCount &+= 1
        }
    }
}

/// Prevents double-invocation of an Undo action (e.g., tapping banner and shaking simultaneously).
@MainActor
private final class OneShotUndoGuard {
    private var invoked = false

    func tryInvoke() -> Bool {
        guard !invoked else { return false }
        invoked = true
        return true
    }
}

/// Non-observable memoizer ensuring synchronous destination metadata resolution runs
/// at most once per destination key change before the async reload task completes.
@MainActor
private final class DestinationInfoCache {
    private var lastKey: String = ""
    private var lastInfo: ResolvedDestinationInfo?

    func resolve(
        key: String,
        destination: SidebarDestination?,
        accountId: String?,
        reader: any DatabaseReader
    ) -> ResolvedDestinationInfo {
        if lastKey == key, let lastInfo {
            return lastInfo
        }
        let info = ThreadListDataLoader.resolveDestinationSync(
            destination,
            accountId: accountId,
            from: reader
        )
        lastKey = key
        lastInfo = info
        return info
    }

    func update(key: String, info: ResolvedDestinationInfo) {
        lastKey = key
        lastInfo = info
    }
}

// The sync status changes with every sync and every step of a long one. Only the views here read it,
// so that the list isn't evaluated again for what it doesn't show.

/// Draws nothing.
private struct SyncStatusFollower: View {
    @Environment(AppEnvironment.self) private var environment
    let onSyncingChange: () async -> Void
    let onStatusChange: (SyncStatus, SyncStatus) -> Void

    var body: some View {
        Color.clear
            .task(id: environment.syncStatus.isSyncing) {
                await onSyncingChange()
            }
            .onChange(of: environment.syncStatus) { oldStatus, newStatus in
                onStatusChange(oldStatus, newStatus)
            }
    }
}

private struct ThreadListLoadingBanner: View {
    @Environment(AppEnvironment.self) private var environment
    let isLoadingOlderRemote: Bool
    let isPullToRefreshing: Bool
    let cachedRowCount: Int
    let mailboxTotalThreads: Int?
    let syncingBannerVisible: Bool

    var body: some View {
        let state = ThreadListLoadingBannerState.resolve(
            syncStatus: environment.syncStatus,
            isLoadingOlderRemote: isLoadingOlderRemote,
            isPullToRefreshing: isPullToRefreshing,
            hasCachedRows: cachedRowCount > 0,
            cachedRowCount: cachedRowCount,
            mailboxTotalThreads: mailboxTotalThreads,
            syncingBannerVisible: syncingBannerVisible
        )
        if let state {
            pill(for: state)
                .padding(.bottom, DesignMetrics.spacingMD)
        }
    }

    private func pill(for state: ThreadListLoadingBannerState) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            ProgressView()
                .controlSize(.small)
                .tint(ThemePalette.accent)
            Text(state.title)
                .font(Typography.labelPill)
                .monospacedDigit()
                .foregroundStyle(ThemePalette.textSecondary)
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingXS + 2)
        .background(ThemePalette.backgroundElevated)
        .overlay(alignment: .bottomLeading) {
            if let fraction = state.progress?.fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(ThemePalette.accent.opacity(0.18))
                        Rectangle()
                            .fill(ThemePalette.accent)
                            .frame(width: geo.size.width * fraction)
                            .animation(.easeOut(duration: 0.2), value: fraction)
                    }
                }
                .frame(height: 2)
                .accessibilityIdentifier("\(state.accessibilityIdentifier).progressBar")
            }
        }
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
        .shadow(color: ThemePalette.shadow, radius: 6, y: 2)
        .accessibilityIdentifier(state.accessibilityIdentifier)
    }
}
