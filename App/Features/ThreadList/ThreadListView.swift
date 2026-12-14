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
    @State private var rows: [ThreadRowModel] = []
    @State private var nextLocalCursor: ThreadPageCursor?
    @State private var hasMoreLocalPages: Bool = false
    @State private var loadedPageLimit: Int = 50
    @State private var isLoadingOlderRemote: Bool = false
    @State private var remoteOlderExhausted: Bool = false
    @State private var isRemoteSearchPending: Bool = false
    @State private var savedSearchTask: Task<Void, Never>?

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

    private var swipeConfig: ThreadListSwipeConfig {
        ThreadListSwipeConfig(
            leading: environment.settings.leadingSwipeAction,
            trailingPrimary: environment.settings.trailingSwipeAction,
            trailingSecondary: environment.settings.trailingSecondarySwipeAction,
            isTrashOrJunk: resolvedInfo.isTrashOrJunk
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
            if resolvedInfo.isScheduled {
                ScheduledSubmissionsView()
            } else {
                threadListContent
            }
        }
        .background(ThemePalette.backgroundPrimary)
        .navigationTitle(resolvedInfo.title)
        .toolbar {
            threadListToolbar
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isMultiSelectMode && !resolvedInfo.isScheduled {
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
            Text("All messages in \(resolvedInfo.title) will be permanently deleted. This cannot be undone.")
        }
        .confirmationDialog(
            deleteConfirmationTitle,
            isPresented: Binding(
                get: { !pendingConfirmDeleteThreads.isEmpty },
                set: { if !$0 { pendingConfirmDeleteThreads = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button(resolvedInfo.isTrashOrJunk ? "Delete Forever" : "Move to Trash", role: .destructive) {
                let ids = pendingConfirmDeleteThreads
                pendingConfirmDeleteThreads = []
                Task { await executeDelete(threadIds: ids, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {
                pendingConfirmDeleteThreads = []
            }
        } message: {
            Text(
                resolvedInfo.isTrashOrJunk
                    ? "Selected conversations will be permanently deleted."
                    : "Selected conversations will be moved to Trash."
            )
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
        .task(id: ReloadKey(accountId: environment.accountId, destination: destination, dbRev: environment.dbChangeRevision, localRev: localReloadToken)) {
            reloadCurrentDestination()
        }
        .onDisappear {
            savedSearchTask?.cancel()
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
            if let savedSearch = resolvedInfo.savedSearch {
                savedSearchHeader(savedSearch)
            }

            if resolvedInfo.isTrashOrJunk && !rows.isEmpty && !isMultiSelectMode {
                trashOrJunkActionBar
            }

            if isMultiSelectMode {
                multiSelectHeaderBar
            }

            ZStack(alignment: .bottom) {
                if rows.isEmpty && !isRemoteSearchPending {
                    emptyStateView
                } else {
                    ThreadListCollectionViewRepresentable(
                        pinned: pinnedRows,
                        regular: regularRows,
                        activeThreadId: router.selectedThreadID,
                        isMultiSelectMode: isMultiSelectMode,
                        selectedThreadIds: selectedThreadIds,
                        swipeConfig: swipeConfig,
                        callbacks: ThreadListCollectionCallbacks(
                            onSelectThread: { threadId in
                                router.selectedThreadID = threadId
                            },
                            onToggleMultiSelect: { threadId in
                                toggleSelection(threadId)
                            },
                            onSwipeAction: { action, model in
                                handleSwipeAction(action, on: model)
                            },
                            onPullToRefresh: { finish in
                                Task {
                                    await environment.triggerSync()
                                    if resolvedInfo.savedSearch != nil {
                                        startSavedSearchStream()
                                    } else {
                                        localReloadToken &+= 1
                                    }
                                    finish()
                                }
                            },
                            onReachBottom: {
                                loadNextPageOrOlderMail()
                            }
                        )
                    )
                }

                if isLoadingOlderRemote {
                    olderMailLoadingPill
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
        resolvedInfo.isTrash ? "Empty Trash" : "Empty Spam"
    }

    private var emptyMailboxDialogTitle: String {
        resolvedInfo.isTrash ? "Empty Trash?" : "Empty Spam?"
    }

    private var deleteConfirmationTitle: String {
        let count = pendingConfirmDeleteThreads.count
        if resolvedInfo.isTrashOrJunk {
            return count == 1 ? "Delete Conversation Forever?" : "Delete \(count) Conversations Forever?"
        }
        return count == 1 ? "Move Conversation to Trash?" : "Move \(count) Conversations to Trash?"
    }

    private var trashOrJunkActionBar: some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            Image(systemName: resolvedInfo.isTrash ? "trash" : "exclamationmark.octagon")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ThemePalette.destructive)

            Text(
                resolvedInfo.isTrash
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

    private var olderMailLoadingPill: some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            ProgressView()
                .controlSize(.small)
                .tint(ThemePalette.accent)
            Text("Loading older mail…")
                .font(Typography.labelPill)
                .foregroundStyle(ThemePalette.textSecondary)
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingXS + 2)
        .background(
            Capsule(style: .continuous)
                .fill(ThemePalette.backgroundElevated)
                .shadow(color: ThemePalette.shadow, radius: 6, y: 2)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
        .accessibilityIdentifier("threadList.loadingOlder")
    }

    // MARK: - Bulk Action Toolbar

    private var bulkActionToolbar: some View {
        let hasSelection = !selectedThreadIds.isEmpty

        return VStack(spacing: 0) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            HStack(spacing: 0) {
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

                bulkToolbarButton(
                    title: resolvedInfo.isTrashOrJunk ? "Delete" : "Trash",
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
                        currentMailboxId: resolvedInfo.mailboxId
                    )
                }
            }
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(ThemePalette.backgroundElevated)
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
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !resolvedInfo.isScheduled && !rows.isEmpty {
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
        if let savedSearch = resolvedInfo.savedSearch {
            EmptyMailboxView.noSearchResults(
                query: savedSearch.query,
                accessibilityIdentifier: "threadList.empty.savedSearch"
            )
        } else if resolvedInfo.mailboxRole == StorageConstants.MailboxRole.inbox {
            EmptyMailboxView.inboxZero(accessibilityIdentifier: "threadList.empty.inbox")
        } else if resolvedInfo.isTrash {
            EmptyMailboxView(
                systemImage: "trash",
                title: "Trash is empty",
                message: "Deleted conversations appear here before permanent removal.",
                accessibilityIdentifier: "threadList.empty.trash"
            )
        } else if resolvedInfo.isJunk {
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
                title: "No messages in \(resolvedInfo.title)",
                message: "Conversations assigned to this mailbox will appear here.",
                accessibilityIdentifier: "threadList.empty.generic"
            )
        }
    }

    // MARK: - Data Loading & Keyset Pagination

    private func handleDestinationChange() {
        savedSearchTask?.cancel()
        savedSearchTask = nil
        isMultiSelectMode = false
        selectedThreadIds.removeAll()
        loadedPageLimit = Self.pageSize
        nextLocalCursor = nil
        hasMoreLocalPages = false
        remoteOlderExhausted = false
        isLoadingOlderRemote = false
        isRemoteSearchPending = false
        reloadCurrentDestination()
    }

    private func reloadCurrentDestination() {
        guard let accountId = environment.accountId else {
            rows = []
            return
        }

        guard let info = try? ThreadListDataLoader.resolveDestination(
            destination,
            accountId: accountId,
            from: environment.database.reader
        ) else {
            return
        }
        resolvedInfo = info

        if info.isScheduled {
            rows = []
            return
        }

        if info.savedSearch != nil {
            startSavedSearchStream()
            return
        }

        guard let mailboxId = info.mailboxId else {
            rows = []
            return
        }

        // Keyset pagination directly from local SQLite (< 15ms, never blocks on network!).
        if let page = try? ThreadListDataLoader.fetchPage(
            accountId: accountId,
            mailboxId: mailboxId,
            after: nil,
            limit: loadedPageLimit,
            from: environment.database.reader
        ) {
            rows = page.rows
            nextLocalCursor = page.nextCursor
            hasMoreLocalPages = page.hasMore

            if isMultiSelectMode {
                let validIds = Set(page.rows.map(\.threadId))
                selectedThreadIds = selectedThreadIds.intersection(validIds)
            }
        }
    }

    private func loadNextPageOrOlderMail() {
        guard let accountId = environment.accountId,
              let mailboxId = resolvedInfo.mailboxId,
              !resolvedInfo.isScheduled,
              resolvedInfo.savedSearch == nil
        else { return }

        // 1. If more local SQLite pages exist, fetch the next keyset page immediately.
        if hasMoreLocalPages, let cursor = nextLocalCursor {
            if let nextPage = try? ThreadListDataLoader.fetchPage(
                accountId: accountId,
                mailboxId: mailboxId,
                after: cursor,
                limit: Self.pageSize,
                from: environment.database.reader
            ) {
                let existingIds = Set(rows.map(\.threadId))
                let appended = nextPage.rows.filter { !existingIds.contains($0.threadId) }
                rows.append(contentsOf: appended)
                loadedPageLimit = max(loadedPageLimit, rows.count)
                nextLocalCursor = nextPage.nextCursor
                hasMoreLocalPages = nextPage.hasMore
                return
            }
        }

        // 2. Local SQLite pages exhausted: automatically paginate older mail from JMAP server!
        guard resolvedInfo.isRealMailbox,
              !isLoadingOlderRemote,
              !remoteOlderExhausted,
              !environment.isOffline,
              let engine = environment.syncEngine
        else { return }

        isLoadingOlderRemote = true
        Task {
            defer { isLoadingOlderRemote = false }
            do {
                let result = try await engine.loadOlderMail(inMailbox: mailboxId, limit: Self.pageSize)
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

    private func startSavedSearchStream() {
        savedSearchTask?.cancel()
        guard let accountId = environment.accountId,
              let saved = resolvedInfo.savedSearch
        else {
            rows = []
            isRemoteSearchPending = false
            return
        }

        let query = saved.query
        if let engine = environment.syncEngine {
            isRemoteSearchPending = true
            savedSearchTask = Task {
                let stream = engine.searchCoordinator.searchStream(
                    query: query,
                    limit: 100,
                    collapseByThread: true
                )
                for await snapshot in stream {
                    guard !Task.isCancelled else { return }
                    let mapped = ThreadListDataLoader.rowsFromSearchItems(
                        snapshot.items,
                        accountId: accountId,
                        from: environment.database.reader
                    )
                    rows = mapped
                    isRemoteSearchPending = snapshot.isRemotePending
                }
                isRemoteSearchPending = false
            }
        } else {
            // Instant local FTS5 fallback if syncEngine is unavailable.
            let hits = (try? environment.database.reader.read { db in
                try FTS5Indexer().search(
                    accountId: accountId,
                    query: query,
                    limit: 100,
                    sort: .dateDescending,
                    in: db
                )
            }) ?? []
            let items = hits.map { HybridSearchItem(email: $0.email, source: .local, rank: $0.rank) }
            rows = ThreadListDataLoader.rowsFromSearchItems(items, accountId: accountId, from: environment.database.reader)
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

    private func handleSwipeAction(_ action: SwipeAction, on model: ThreadRowModel) {
        switch action {
        case .archive:
            Task { await executeArchive(threadIds: [model.threadId]) }
        case .delete:
            Task { await executeDelete(threadIds: [model.threadId], confirmed: false) }
        case .toggleRead:
            Task { await executeSetRead(threadIds: [model.threadId], isRead: model.isUnread) }
        case .togglePin:
            Task { await executeSetPinned(threadIds: [model.threadId], isPinned: !model.isPinned) }
        case .move:
            labelMoveTarget = ThreadLabelMoveTarget(
                threadIds: [model.threadId],
                currentMailboxId: resolvedInfo.mailboxId
            )
        case .none:
            break
        }
    }

    private func executeArchive(threadIds: [String]) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        do {
            let snapshots = try ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else { return }

            _ = try await engine.outbox.archive(emailIds: emailIds)
            if let active = router.selectedThreadID, threadIds.contains(active) {
                router.selectedThreadID = nil
            }
            exitMultiSelectIfNeeded()
            localReloadToken &+= 1

            let count = threadIds.count
            router.showUndoBanner(
                message: count == 1 ? "Archived conversation" : "Archived \(count) conversations",
                systemImage: "archivebox",
                onUndo: {
                    Task {
                        await restoreMailboxes(snapshots: snapshots)
                    }
                }
            )
            Task {
                _ = try? await engine.flushOutbox()
            }
        } catch {
            // Keep UI stable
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
            let snapshots = try ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else { return }

            if resolvedInfo.isTrashOrJunk {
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
                _ = try await engine.outbox.moveToTrash(emailIds: emailIds)
                if let active = router.selectedThreadID, threadIds.contains(active) {
                    router.selectedThreadID = nil
                }
                exitMultiSelectIfNeeded()
                localReloadToken &+= 1

                let count = threadIds.count
                router.showUndoBanner(
                    message: count == 1 ? "Moved to Trash" : "Moved \(count) conversations to Trash",
                    systemImage: "trash",
                    onUndo: {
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
            // Keep UI stable
        }
    }

    private func executeSetRead(threadIds: [String], isRead: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        do {
            let snapshots = try ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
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
            // Keep UI stable
        }
    }

    private func executeSetPinned(threadIds: [String], isPinned: Bool) async {
        guard !threadIds.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        do {
            let snapshots = try ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: threadIds,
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
            // Keep UI stable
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
            // Keep UI stable
        }
    }

    /// Restores emails back to their exact pre-mutation mailbox memberships for Undo Archive / Undo Trash.
    private func restoreMailboxes(snapshots: [EmailMailboxUndoSnapshot]) async {
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine,
              !snapshots.isEmpty
        else { return }

        for snap in snapshots where !snap.previousMailboxIds.isEmpty {
            let currentIds = (try? await environment.database.reader.read { db -> Set<String> in
                try EmailRecord.fetchOne(accountId: accountId, id: snap.emailId, in: db)?.parsedMailboxIds ?? []
            }) ?? []

            var patch = PatchObject()
            for mb in currentIds where !snap.previousMailboxIds.contains(mb) {
                patch.setMailbox(mb, included: false)
            }
            for mb in snap.previousMailboxIds where !currentIds.contains(mb) {
                patch.setMailbox(mb, included: true)
            }
            if !patch.isEmpty {
                _ = try? await engine.outbox.enqueueEmailPatch(emailIds: [snap.emailId], patch: patch)
            }
        }
        localReloadToken &+= 1
        Task {
            _ = try? await engine.flushOutbox()
        }
    }
}
