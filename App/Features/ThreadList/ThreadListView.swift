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
    @State private var nextLocalCursor: ThreadPageCursor?
    @State private var hasMoreLocalPages: Bool = false
    @State private var loadedPageLimit: Int = 50
    @State private var isLoadingOlderRemote: Bool = false
    @State private var activePullToRefreshCount: Int = 0
    @State private var suppressSyncingBannerUntilIdle: Bool = false
    @State private var showSyncingNewMailBanner: Bool = false
    @State private var pendingOlderLoadAfterBootstrap: Bool = false
    @State private var remoteOlderExhausted: Bool = false
    @State private var isLoadingLocalPage: Bool = false
    @State private var isRemoteSearchPending: Bool = false
    @State private var savedSearchTask: Task<Void, Never>?
    @State private var loadOlderMailTask: Task<Void, Never>?
    @State private var prefetchDebounceTask: Task<Void, Never>?
    @State private var activePrefetchTask: Task<Void, Never>?
    @State private var pendingPrefetchThreadIds: [String] = []
    @State private var inFlightPrefetchThreadIds: Set<String> = []
    @State private var prefetchedThreadIds: Set<String> = []
    @State private var prefetchedThreadIdOrder: [String] = []
    @State private var loadGeneration: Int = 0
    @State private var savedSearchGeneration: Int = 0
    @State private var lastRemoteSavedSearchId: String?
    @State private var destinationKey: String = ""

    // Multi-select & contextual sheets/confirmations
    @State private var isMultiSelectMode: Bool = false
    @State private var selectedThreadIds: Set<String> = []
    @State private var labelMoveTarget: ThreadLabelMoveTarget?
    @State private var pendingConfirmDeleteThreads: [String] = []
    @State private var isEmptyMailboxConfirmationPresented: Bool = false
    @State private var localReloadToken: Int = 0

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

    private var currentDestinationKey: String {
        Self.makeDestinationKey(accountId: environment.accountId, destination: destination)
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

    private var loadingBannerState: ThreadListLoadingBannerState? {
        ThreadListLoadingBannerState.resolve(
            syncStatus: environment.syncStatus,
            isLoadingOlderRemote: isLoadingOlderRemote,
            isPullToRefreshing: activePullToRefreshCount > 0 || suppressSyncingBannerUntilIdle,
            hasCachedRows: !rows.isEmpty,
            cachedRowCount: rows.count,
            mailboxTotalThreads: displayInfo.totalThreads,
            syncingBannerVisible: showSyncingNewMailBanner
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
                exitMultiSelectIfNeeded()
                localReloadToken &+= 1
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
            Text("All messages in \(displayInfo.title) will be permanently deleted. This cannot be undone.")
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
            await handleDestinationChange()
        }
        .task(id: ReloadKey(accountId: environment.accountId, destination: destination, dbRev: environment.dbChangeRevision, localRev: localReloadToken)) {
            await reloadCurrentDestination()
        }
        .task(id: environment.syncStatus.isSyncing) {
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
        .onChange(of: environment.syncStatus) { oldStatus, newStatus in
            let isActiveSync: Bool
            switch newStatus {
            case .syncing, .bootstrapping:
                isActiveSync = true
            case .idle, .listening, .offline, .failed:
                isActiveSync = false
            }
            if !isActiveSync && activePullToRefreshCount == 0 {
                suppressSyncingBannerUntilIdle = false
            }

            if case .bootstrapping = oldStatus {
                switch newStatus {
                case .bootstrapping:
                    break
                case .idle, .listening, .syncing:
                    if pendingOlderLoadAfterBootstrap {
                        pendingOlderLoadAfterBootstrap = false
                        loadNextPageOrOlderMail()
                    }
                case .offline, .failed:
                    pendingOlderLoadAfterBootstrap = false
                }
            }
        }
        .onDisappear {
            savedSearchTask?.cancel()
            savedSearchTask = nil
            loadOlderMailTask?.cancel()
            loadOlderMailTask = nil
            showSyncingNewMailBanner = false
            suppressSyncingBannerUntilIdle = false
            pendingOlderLoadAfterBootstrap = false
            cancelAllViewportPrefetch()
        }
        .accessibilityIdentifier("threadList.root")
    }

    private struct DestinationResetKey: Equatable {
        let accountId: String?
        let destination: SidebarDestination?
    }

    private struct ReloadKey: Equatable {
        let accountId: String?
        let destination: SidebarDestination?
        let dbRev: Int
        let localRev: Int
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
                if rows.isEmpty && !isRemoteSearchPending && destinationKey == currentDestinationKey {
                    emptyStateView
                } else {
                    ThreadListCollectionViewRepresentable(
                        pinned: pinnedRows,
                        regular: regularRows,
                        activeThreadId: router.selectedThreadID,
                        isMultiSelectMode: isMultiSelectMode,
                        selectedThreadIds: selectedThreadIds,
                        isLoadingOlderRemote: isLoadingOlderRemote,
                        destinationKey: destinationKey,
                        swipeConfig: swipeConfig,
                        callbacks: ThreadListCollectionCallbacks(
                            onSelectThread: { threadId in
                                ThreadPerfLogger.markTap(threadId: threadId, source: "threadList")
                                if router.isSidebarDrawerOpen {
                                    router.closeSidebarDrawer()
                                }
                                router.selectedThreadID = threadId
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
                                        startSavedSearchStream(
                                            runRemote: true,
                                            targetDestinationKey: Self.makeDestinationKey(
                                                accountId: environment.accountId,
                                                destination: destination
                                            )
                                        )
                                    } else {
                                        localReloadToken &+= 1
                                    }
                                }
                            },
                            onReachBottom: {
                                loadNextPageOrOlderMail()
                            },
                            onPrefetchThreads: { threadIds in
                                enqueueViewportPrefetch(threadIds: threadIds)
                            },
                            onCancelPrefetchThreads: { threadIds in
                                cancelViewportPrefetch(threadIds: threadIds)
                            }
                        )
                    )
                }

                if let loadingState = loadingBannerState {
                    loadingStatusPill(for: loadingState)
                        .padding(.bottom, DesignMetrics.spacingMD)
                }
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

    private func loadingStatusPill(for state: ThreadListLoadingBannerState) -> some View {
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
                    message: "You’ve read everything across your mailboxes.",
                    accessibilityIdentifier: "threadList.empty.unread"
                )
            case .pinned:
                EmptyMailboxView(
                    systemImage: "pin",
                    title: "No pinned conversations",
                    message: "Pin important threads to keep them at the top of your inbox.",
                    accessibilityIdentifier: "threadList.empty.pinned"
                )
            case .attachments:
                EmptyMailboxView(
                    systemImage: "paperclip",
                    title: "No attachments found",
                    message: "Conversations with files or documents will appear here.",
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

    private func handleDestinationChange() async {
        savedSearchTask?.cancel()
        savedSearchTask = nil
        loadOlderMailTask?.cancel()
        loadOlderMailTask = nil
        cancelAllViewportPrefetch()
        loadGeneration &+= 1
        savedSearchGeneration &+= 1
        lastRemoteSavedSearchId = nil
        isMultiSelectMode = false
        selectedThreadIds.removeAll()
        loadedPageLimit = Self.pageSize
        nextLocalCursor = nil
        hasMoreLocalPages = false
        isLoadingLocalPage = false
        remoteOlderExhausted = false
        isLoadingOlderRemote = false
        pendingOlderLoadAfterBootstrap = false
        isRemoteSearchPending = false
        await reloadCurrentDestination()
    }

    private func reloadCurrentDestination() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        let targetKey = Self.makeDestinationKey(accountId: environment.accountId, destination: destination)

        guard let accountId = environment.accountId else {
            let fallback = ThreadListDataLoader.fallbackDestinationInfo(for: destination)
            resolvedInfo = fallback
            resolvedInfoKey = targetKey
            destinationInfoCache.update(key: targetKey, info: fallback)
            rows = []
            destinationKey = targetKey
            return
        }

        let info: ResolvedDestinationInfo
        do {
            info = try await ThreadListDataLoader.resolveDestination(
                destination,
                accountId: accountId,
                from: environment.database.reader
            )
        } catch {
            guard !Task.isCancelled, loadGeneration == gen else { return }
            let fallback = ThreadListDataLoader.fallbackDestinationInfo(for: destination)
            resolvedInfo = fallback
            resolvedInfoKey = targetKey
            destinationInfoCache.update(key: targetKey, info: fallback)
            if destinationKey != targetKey {
                rows = []
            }
            destinationKey = targetKey
            return
        }
        guard !Task.isCancelled, loadGeneration == gen else { return }
        resolvedInfo = info
        resolvedInfoKey = targetKey
        destinationInfoCache.update(key: targetKey, info: info)

        if info.isScheduled {
            rows = []
            destinationKey = targetKey
            return
        }

        if let saved = info.savedSearch {
            // Only invoke a remote JMAP search when the saved search destination changes (or on pull-to-refresh).
            // On routine `dbChangeRevision` bumps, re-run only the local FTS5 pass if no remote search is in flight.
            if lastRemoteSavedSearchId != saved.id {
                lastRemoteSavedSearchId = saved.id
                if destinationKey != targetKey {
                    rows = []
                }
                startSavedSearchStream(runRemote: true, targetDestinationKey: targetKey)
            } else if !isRemoteSearchPending {
                startSavedSearchStream(runRemote: false, targetDestinationKey: targetKey)
            }
            return
        }

        guard let mailboxId = info.mailboxId else {
            rows = []
            destinationKey = targetKey
            return
        }

        let isSameDestination = (destinationKey == targetKey)
        let effectiveLimit = isSameDestination ? max(loadedPageLimit, rows.count) : Self.pageSize
        loadedPageLimit = effectiveLimit

        // Keyset pagination off the main actor (< 15ms, never blocks UI or network).
        do {
            let page = try await ThreadListDataLoader.fetchPage(
                accountId: accountId,
                mailboxId: mailboxId,
                after: nil,
                limit: effectiveLimit,
                from: environment.database.reader
            )
            guard !Task.isCancelled, loadGeneration == gen, resolvedInfo.mailboxId == mailboxId else { return }
            rows = page.rows
            destinationKey = targetKey
            nextLocalCursor = page.nextCursor
            hasMoreLocalPages = page.hasMore

            if isMultiSelectMode {
                let validIds = Set(rows.map(\.threadId))
                selectedThreadIds = selectedThreadIds.intersection(validIds)
            }

            // Warm the initial visible viewport (up to 10 threads) when entering a destination
            // so opening an email in All Mail, labels, or Smart Views feels instant.
            if !isSameDestination && !page.rows.isEmpty {
                enqueueViewportPrefetch(threadIds: Array(page.rows.prefix(10).map(\.threadId)))
            }
        } catch {
            guard !Task.isCancelled, loadGeneration == gen else { return }
            if !isSameDestination {
                rows = []
            }
            destinationKey = targetKey
        }
    }

    private func loadNextPageOrOlderMail() {
        guard let accountId = environment.accountId,
              let mailboxId = resolvedInfo.mailboxId,
              !resolvedInfo.isScheduled,
              resolvedInfo.savedSearch == nil
        else { return }

        let targetMailboxId = mailboxId
        let gen = loadGeneration

        // 1. If more local SQLite pages exist, fetch the next keyset page off the main actor.
        if hasMoreLocalPages, let cursor = nextLocalCursor, !isLoadingLocalPage {
            isLoadingLocalPage = true
            Task { @MainActor in
                defer { isLoadingLocalPage = false }
                do {
                    let nextPage = try await ThreadListDataLoader.fetchPage(
                        accountId: accountId,
                        mailboxId: targetMailboxId,
                        after: cursor,
                        limit: Self.pageSize,
                        from: environment.database.reader
                    )
                    guard !Task.isCancelled,
                          loadGeneration == gen,
                          resolvedInfo.mailboxId == targetMailboxId
                    else { return }

                    let existingIds = Set(rows.map(\.threadId))
                    let appended = nextPage.rows.filter { !existingIds.contains($0.threadId) }
                    rows.append(contentsOf: appended)
                    loadedPageLimit = max(loadedPageLimit, rows.count)
                    nextLocalCursor = nextPage.nextCursor
                    hasMoreLocalPages = nextPage.hasMore
                } catch {
                    // Keep currently displayed pages intact
                }
            }
            return
        }

        // 2. Local SQLite pages exhausted: automatically paginate older mail from JMAP server.
        // If an initial bootstrap sync is still populating the 90-day window, defer until
        // bootstrap finishes so pagination resumes automatically without requiring another scroll.
        if case .bootstrapping = environment.syncStatus {
            if resolvedInfo.isRealMailbox && !remoteOlderExhausted && !environment.isOffline {
                pendingOlderLoadAfterBootstrap = true
            }
            return
        }
        guard resolvedInfo.isRealMailbox,
              !isLoadingOlderRemote,
              !remoteOlderExhausted,
              !environment.isOffline,
              let engine = environment.syncEngine
        else { return }

        isLoadingOlderRemote = true
        loadOlderMailTask?.cancel()
        loadOlderMailTask = Task { @MainActor in
            defer {
                if loadGeneration == gen && resolvedInfo.mailboxId == targetMailboxId {
                    isLoadingOlderRemote = false
                }
            }
            do {
                let result = try await engine.loadOlderMail(inMailbox: targetMailboxId, limit: Self.pageSize)
                guard !Task.isCancelled,
                      loadGeneration == gen,
                      resolvedInfo.mailboxId == targetMailboxId
                else { return }

                if !result.hasMore || result.fetchedCount == 0 {
                    remoteOlderExhausted = true
                }
                if result.fetchedCount > 0 {
                    loadedPageLimit += result.fetchedCount
                    localReloadToken &+= 1
                }
            } catch {
                // Keep cached list usable if offline or server unreachable
            }
        }
    }

    private func startSavedSearchStream(runRemote: Bool, targetDestinationKey: String) {
        savedSearchTask?.cancel()
        savedSearchGeneration &+= 1
        let gen = savedSearchGeneration

        guard let accountId = environment.accountId,
              let saved = resolvedInfo.savedSearch
        else {
            rows = []
            destinationKey = targetDestinationKey
            isRemoteSearchPending = false
            return
        }

        let query = saved.query
        let reader = environment.database.reader

        if runRemote, let engine = environment.syncEngine {
            isRemoteSearchPending = true
            savedSearchTask = Task { @MainActor in
                let stream = engine.searchCoordinator.searchStream(
                    query: query,
                    limit: 100,
                    collapseByThread: true
                )
                for await snapshot in stream {
                    guard !Task.isCancelled, savedSearchGeneration == gen else { return }
                    let mapped = await ThreadListDataLoader.rowsFromSearchItems(
                        snapshot.items,
                        accountId: accountId,
                        from: reader
                    )
                    guard !Task.isCancelled, savedSearchGeneration == gen else { return }
                    rows = mapped
                    destinationKey = targetDestinationKey
                    isRemoteSearchPending = snapshot.isRemotePending
                }
                guard !Task.isCancelled, savedSearchGeneration == gen else { return }
                destinationKey = targetDestinationKey
                isRemoteSearchPending = false
            }
        } else {
            // Local FTS5 pass off the main actor (used on DB change bumps or offline/unconnected state).
            savedSearchTask = Task { @MainActor in
                let hits = (try? await reader.read { db in
                    try FTS5Indexer().search(
                        accountId: accountId,
                        query: query,
                        limit: 100,
                        sort: .dateDescending,
                        in: db
                    )
                }) ?? []
                guard !Task.isCancelled, savedSearchGeneration == gen else { return }
                let items = hits.map { HybridSearchItem(email: $0.email, source: .local, rank: $0.rank) }
                let mapped = await ThreadListDataLoader.rowsFromSearchItems(
                    items,
                    accountId: accountId,
                    from: reader
                )
                guard !Task.isCancelled, savedSearchGeneration == gen else { return }
                rows = mapped
                destinationKey = targetDestinationKey
                isRemoteSearchPending = false
            }
        }
    }

    // MARK: - Viewport Body Prefetching

    private static let viewportPrefetchDebounceMs: Int = 150
    private static let viewportPrefetchBatchLimit: Int = 12
    private static let viewportPrefetchQueueCap: Int = 16
    private static let viewportPrefetchCacheCap: Int = 300

    private func enqueueViewportPrefetch(threadIds: [String]) {
        guard !threadIds.isEmpty,
              !environment.isOffline,
              let engine = environment.syncEngine
        else { return }

        var changed = false
        for id in threadIds where !prefetchedThreadIds.contains(id) && !inFlightPrefetchThreadIds.contains(id) {
            if !pendingPrefetchThreadIds.contains(id) {
                pendingPrefetchThreadIds.append(id)
                changed = true
            }
        }

        guard !pendingPrefetchThreadIds.isEmpty, (changed || prefetchDebounceTask == nil) else { return }

        if pendingPrefetchThreadIds.count > Self.viewportPrefetchQueueCap {
            pendingPrefetchThreadIds = Array(pendingPrefetchThreadIds.suffix(Self.viewportPrefetchQueueCap))
        }

        let targetDestinationKey = currentDestinationKey
        prefetchDebounceTask?.cancel()
        prefetchDebounceTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(Self.viewportPrefetchDebounceMs))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  currentDestinationKey == targetDestinationKey,
                  !environment.isOffline
            else { return }

            let visibleRowIds = Set(rows.map(\.threadId))
            let batch = Array(
                pendingPrefetchThreadIds
                    .filter {
                        visibleRowIds.contains($0)
                            && !prefetchedThreadIds.contains($0)
                            && !inFlightPrefetchThreadIds.contains($0)
                    }
                    .prefix(Self.viewportPrefetchBatchLimit)
            )
            pendingPrefetchThreadIds.removeAll()
            prefetchDebounceTask = nil
            guard !batch.isEmpty else { return }

            let batchSet = Set(batch)
            inFlightPrefetchThreadIds = batchSet
            activePrefetchTask?.cancel()
            activePrefetchTask = Task(priority: .utility) {
                await engine.prefetchBodiesForThreads(threadIds: batch)
                let wasCancelled = Task.isCancelled
                await MainActor.run {
                    if inFlightPrefetchThreadIds == batchSet {
                        inFlightPrefetchThreadIds.removeAll()
                    }
                    if !wasCancelled && currentDestinationKey == targetDestinationKey {
                        recordPrefetchedThreadIds(batch)
                    }
                }
            }
        }
    }

    private func recordPrefetchedThreadIds(_ ids: [String]) {
        for id in ids where prefetchedThreadIds.insert(id).inserted {
            prefetchedThreadIdOrder.append(id)
        }
        if prefetchedThreadIdOrder.count > Self.viewportPrefetchCacheCap {
            let overflow = prefetchedThreadIdOrder.count - Self.viewportPrefetchCacheCap
            let evicted = prefetchedThreadIdOrder.prefix(overflow)
            prefetchedThreadIds.subtract(evicted)
            prefetchedThreadIdOrder.removeFirst(overflow)
        }
    }

    private func cancelViewportPrefetch(threadIds: [String]) {
        guard !threadIds.isEmpty else { return }
        let cancelled = Set(threadIds)
        pendingPrefetchThreadIds.removeAll { cancelled.contains($0) }
        if pendingPrefetchThreadIds.isEmpty {
            prefetchDebounceTask?.cancel()
            prefetchDebounceTask = nil
        }
    }

    private func cancelAllViewportPrefetch() {
        prefetchDebounceTask?.cancel()
        prefetchDebounceTask = nil
        activePrefetchTask?.cancel()
        activePrefetchTask = nil
        pendingPrefetchThreadIds.removeAll()
        inFlightPrefetchThreadIds.removeAll()
        prefetchedThreadIds.removeAll()
        prefetchedThreadIdOrder.removeAll()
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

    private func executeArchive(threadIds: [String]) async {
        guard !threadIds.isEmpty,
              resolvedInfo.canArchive,
              let currentMailboxId = resolvedInfo.mailboxId,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        do {
            let snapshots = try await ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
                inMailboxId: currentMailboxId,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else { return }

            if resolvedInfo.isInbox {
                _ = try await engine.outbox.archive(emailIds: emailIds)
            } else {
                guard let archiveId = try await ThreadListDataLoader.fetchArchiveMailboxId(
                    accountId: accountId,
                    from: environment.database.reader
                ) else {
                    router.showUndoBanner(
                        message: "Archive mailbox not found",
                        systemImage: "exclamationmark.triangle.fill",
                        duration: 4.0
                    )
                    return
                }
                _ = try await engine.outbox.moveToMailbox(
                    emailIds: emailIds,
                    toMailboxId: archiveId,
                    fromMailboxId: currentMailboxId
                )
            }

            if let active = router.selectedThreadID, threadIds.contains(active) {
                router.selectedThreadID = nil
            }
            exitMultiSelectIfNeeded()
            localReloadToken &+= 1

            let count = threadIds.count
            let undoGuard = OneShotUndoGuard()
            router.showUndoBanner(
                message: count == 1 ? "Archived conversation" : "Archived \(count) conversations",
                systemImage: "archivebox",
                onUndo: {
                    guard undoGuard.tryInvoke() else { return }
                    Task {
                        await restoreMailboxes(snapshots: snapshots)
                    }
                }
            )
            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            router.showUndoBanner(
                message: "Could not archive: \(error.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 4.5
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

        do {
            if resolvedInfo.isTrashOrJunk {
                // CRITICAL: Always scope permanent deletion strictly to the current Trash/Spam mailbox
                // so messages from the same conversation living in Inbox, Sent, or Archive are never destroyed.
                guard resolvedInfo.isRealMailbox, let currentMailboxId = resolvedInfo.mailboxId else { return }
                let snapshots = try await ThreadListDataLoader.snapshotEmails(
                    accountId: accountId,
                    threadIds: threadIds,
                    inMailboxId: currentMailboxId,
                    from: environment.database.reader
                )
                let emailIds = snapshots.map(\.emailId)
                guard !emailIds.isEmpty else { return }

                _ = try await engine.outbox.deletePermanently(emailIds: emailIds)
                if let active = router.selectedThreadID, threadIds.contains(active) {
                    router.selectedThreadID = nil
                }
                exitMultiSelectIfNeeded()
                localReloadToken &+= 1

                let count = threadIds.count
                router.showUndoBanner(
                    message: count == 1 ? "Deleted permanently" : "Deleted \(count) conversations permanently",
                    systemImage: "trash",
                    onUndo: nil
                )
            } else {
                // Scope move-to-trash to the current mailbox when viewing a concrete mailbox.
                let scopedMailboxId: String? = resolvedInfo.isRealMailbox ? resolvedInfo.mailboxId : nil
                let excludedRoles: Set<String> = scopedMailboxId == nil ? [StorageConstants.MailboxRole.trash] : []
                let snapshots = try await ThreadListDataLoader.snapshotEmails(
                    accountId: accountId,
                    threadIds: threadIds,
                    inMailboxId: scopedMailboxId,
                    excludingRoles: excludedRoles,
                    from: environment.database.reader
                )
                let emailIds = snapshots.map(\.emailId)
                guard !emailIds.isEmpty else { return }

                _ = try await engine.outbox.moveToTrash(emailIds: emailIds)
                if let active = router.selectedThreadID, threadIds.contains(active) {
                    router.selectedThreadID = nil
                }
                exitMultiSelectIfNeeded()
                localReloadToken &+= 1

                let count = threadIds.count
                let undoGuard = OneShotUndoGuard()
                router.showUndoBanner(
                    message: count == 1 ? "Moved to Trash" : "Moved \(count) conversations to Trash",
                    systemImage: "trash",
                    onUndo: {
                        guard undoGuard.tryInvoke() else { return }
                        Task {
                            await restoreMailboxes(snapshots: snapshots)
                        }
                    }
                )
            }

            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            router.showUndoBanner(
                message: "Could not delete: \(error.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 4.5
            )
        }
    }

    private func executeSetRead(threadIds: [String], isRead: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        do {
            let scopedMailboxId: String? = resolvedInfo.isRealMailbox ? resolvedInfo.mailboxId : nil
            let excludedRoles: Set<String> = scopedMailboxId == nil
                ? [StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
                : []
            let snapshots = try await ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
                inMailboxId: scopedMailboxId,
                excludingRoles: excludedRoles,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else { return }

            _ = try await engine.outbox.markRead(emailIds: emailIds, isRead: isRead)
            exitMultiSelectIfNeeded()
            localReloadToken &+= 1

            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            router.showUndoBanner(
                message: "Could not update read status: \(error.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 4.0
            )
        }
    }

    private func executeSetPinned(threadIds: [String], isPinned: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        do {
            let scopedMailboxId: String? = resolvedInfo.isRealMailbox ? resolvedInfo.mailboxId : nil
            let excludedRoles: Set<String> = scopedMailboxId == nil
                ? [StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
                : []
            let snapshots = try await ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
                inMailboxId: scopedMailboxId,
                excludingRoles: excludedRoles,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else { return }

            _ = try await engine.outbox.setPinned(emailIds: emailIds, isPinned: isPinned)
            exitMultiSelectIfNeeded()
            localReloadToken &+= 1

            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            router.showUndoBanner(
                message: "Could not update pin status: \(error.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 4.0
            )
        }
    }

    private func performEmptyMailbox() async {
        guard let mailboxId = resolvedInfo.mailboxId,
              let engine = environment.syncEngine
        else { return }

        do {
            _ = try await engine.outbox.emptyMailbox(mailboxId: mailboxId)
            router.selectedThreadID = nil
            exitMultiSelectIfNeeded()
            localReloadToken &+= 1
            router.showUndoBanner(
                message: resolvedInfo.isTrash ? "Emptied Trash" : "Emptied Spam",
                systemImage: "trash",
                onUndo: nil
            )
            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            router.showUndoBanner(
                message: "Could not empty mailbox: \(error.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 4.5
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

        do {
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

            for (patch, ids) in groupedPatches {
                _ = try await engine.outbox.enqueueEmailPatch(emailIds: ids, patch: patch)
            }

            localReloadToken &+= 1
            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            router.showUndoBanner(
                message: "Could not undo: \(error.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 4.5
            )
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
