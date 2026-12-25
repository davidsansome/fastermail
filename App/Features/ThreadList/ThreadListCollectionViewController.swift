import DesignSystem
import SwiftUI
import UIKit

/// Callbacks bridged from the 120Hz UIKit `UICollectionView` back to `ThreadListView`.
@MainActor
struct ThreadListCollectionCallbacks {
    let onSelectThread: (String) -> Void
    let onToggleMultiSelect: (String) -> Void
    /// Archives a thread, then reports whether it worked.
    let onArchive: (String, @escaping @MainActor (Bool) -> Void) -> Void
    let onPullToRefresh: (@escaping @MainActor () -> Void) -> Void
    let onReachBottom: () -> Void
    /// The threads on screen, top to bottom, followed by the next few below them.
    let onVisibleThreadsChanged: ([String]) -> Void
}

/// Pure UIKit 120Hz `UICollectionView` controller using `UICollectionLayoutListConfiguration`
/// + `UICollectionViewDiffableDataSource` with sticky Pinned section headers and swipe to archive.
final class ThreadListCollectionViewController: UIViewController, UICollectionViewDelegate {
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<ThreadListSection, String>!
    private let refreshControl = UIRefreshControl()

    /// All that `applyState` draws from.
    private struct Input: Equatable {
        let pinned: [ThreadRowModel]
        let regular: [ThreadRowModel]
        let activeThreadId: String?
        let isMultiSelectMode: Bool
        let selectedThreadIds: Set<String>
        let isLoadingOlderRemote: Bool
        let hasMoreLocalPages: Bool
        let canLoadOlder: Bool
        let destinationKey: String
        let canArchive: Bool
        let archivingThreadIds: Set<String>
        let footer: String?
    }

    private let avatarStore: AvatarStore
    private var lastInput: Input?
    /// Which the rows' dates are written by, as each cell is filled.
    private var dates: DateDisplay?
    /// For tests: how often SwiftUI has updated the list, and how often that changed what is in it.
    private(set) var updateCount = 0
    private(set) var snapshotApplyCount = 0
    var shownThreadIds: [String] { dataSource.snapshot().itemIdentifiers }
    private var callbacks: ThreadListCollectionCallbacks?
    private var rowModelsById: [String: ThreadRowModel] = [:]
    private var pinnedIds: [String] = []
    private var regularIds: [String] = []
    private var activeThreadId: String?
    private var isMultiSelectMode: Bool = false
    private var selectedThreadIds: Set<String> = []
    /// Shown after the last row.
    private var footer: String?
    private var archiveSwipe: ArchiveSwipeController!
    private var canArchive: Bool = false
    /// Threads hidden as soon as they are swiped away, until the list data catches up.
    private var archivingThreadIds: [String: UUID] = [:]
    /// Applies the last state again, for when `archivingThreadIds` changes.
    private var reapplyState: (() -> Void)?
    private var isCollapsingArchivedRow = false
    private static let archiveCollapseDuration: TimeInterval = 0.15
    private var hasNotifiedBottomForCurrentCount: Int = -1
    private var wasLoadingOlderRemote: Bool = false
    private var wasAbleToLoadOlder: Bool = false
    private var hadMoreLocalPages: Bool = false
    private var lastDestinationKey: String = ""
    private var pendingScrollToTop: Bool = false
    private var isVisibleThreadsReportScheduled = false

    init(avatarStore: AvatarStore) {
        self.avatarStore = avatarStore
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        configureCollectionView()
        configureDataSource()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        scheduleVisibleThreadsReport()
        if pendingScrollToTop {
            resetScrollPositionToTop()
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if pendingScrollToTop {
            resetScrollPositionToTop()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if pendingScrollToTop, view.window != nil, collectionView.bounds.height > 0 {
            resetScrollPositionToTop()
            pendingScrollToTop = false
        }
    }

    private func configureCollectionView() {
        let layout = UICollectionViewCompositionalLayout { [weak self] sectionIndex, layoutEnvironment in
            guard let self else {
                let fallback = UICollectionLayoutListConfiguration(appearance: .plain)
                return NSCollectionLayoutSection.list(using: fallback, layoutEnvironment: layoutEnvironment)
            }

            let hasPinned = !self.pinnedIds.isEmpty
            var listConfig = UICollectionLayoutListConfiguration(appearance: .plain)
            listConfig.backgroundColor = ThemePalette.UIKit.backgroundPrimary
            listConfig.showsSeparators = true
            listConfig.headerMode = hasPinned ? .supplementary : .none
            listConfig.headerTopPadding = 0
            let sectionCount = (self.pinnedIds.isEmpty ? 0 : 1) + (self.regularIds.isEmpty ? 0 : 1)
            listConfig.footerMode = self.footer != nil && sectionIndex == sectionCount - 1 ? .supplementary : .none
            listConfig.itemSeparatorHandler = { _, separatorConfig in
                var updated = separatorConfig
                updated.color = ThemePalette.UIKit.separator
                updated.topSeparatorVisibility = .hidden
                updated.bottomSeparatorInsets = NSDirectionalEdgeInsets(
                    top: 0,
                    leading: ThreadListCell.textLeadingInset,
                    bottom: 0,
                    trailing: 0
                )
                return updated
            }

            let section = NSCollectionLayoutSection.list(using: listConfig, layoutEnvironment: layoutEnvironment)
            // Keep Pinned / Messages section headers sticky while scrolling!
            if hasPinned {
                for item in section.boundarySupplementaryItems
                where item.elementKind == UICollectionView.elementKindSectionHeader {
                    item.pinToVisibleBounds = true
                }
            }
            return section
        }

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        collectionView.delegate = self
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .onDrag
        collectionView.accessibilityIdentifier = "threadList.collectionView"

        refreshControl.tintColor = ThemePalette.UIKit.accent
        refreshControl.addTarget(self, action: #selector(handlePullToRefresh), for: .valueChanged)
        collectionView.refreshControl = refreshControl

        archiveSwipe = ArchiveSwipeController(collectionView: collectionView)
        archiveSwipe.isEnabled = canArchive && !isMultiSelectMode
        archiveSwipe.onArchive = { [weak self] threadId in
            self?.archive(threadId)
        }

        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func configureDataSource() {
        let cellRegistration = UICollectionView.CellRegistration<ThreadListCell, String> { [weak self] cell, _, threadId in
            guard let self, let dates = self.dates, let model = self.rowModelsById[threadId] else {
                cell.configurePlaceholder()
                return
            }
            cell.configure(
                with: model,
                dates: dates,
                avatarStore: self.avatarStore,
                isActiveThread: !self.isMultiSelectMode && self.activeThreadId == threadId,
                isMultiSelectMode: self.isMultiSelectMode,
                isMultiSelected: self.isMultiSelectMode && self.selectedThreadIds.contains(threadId)
            )
            // Stands in for the swipe with VoiceOver and Switch Control.
            cell.accessibilityCustomActions = self.canArchive && !self.isMultiSelectMode
                ? [UIAccessibilityCustomAction(name: "Archive") { [weak self] _ in
                    guard let self else { return false }
                    archive(threadId)
                    return true
                }]
                : nil
        }

        let headerRegistration = UICollectionView.SupplementaryRegistration<ThreadSectionHeaderView>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] headerView, _, indexPath in
            guard let self else { return }
            let sections = self.dataSource.snapshot().sectionIdentifiers
            guard indexPath.section < sections.count else { return }
            let section = sections[indexPath.section]
            let count = section == .pinned ? self.pinnedIds.count : self.regularIds.count
            headerView.configure(section: section, count: count)
        }

        dataSource = UICollectionViewDiffableDataSource<ThreadListSection, String>(
            collectionView: collectionView
        ) { collectionView, indexPath, threadId in
            collectionView.dequeueConfiguredReusableCell(
                using: cellRegistration,
                for: indexPath,
                item: threadId
            )
        }

        let footerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter
        ) { [weak self] footerView, _, _ in
            self?.configure(footer: footerView)
        }

        dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
            kind == UICollectionView.elementKindSectionFooter
                ? collectionView.dequeueConfiguredReusableSupplementary(using: footerRegistration, for: indexPath)
                : collectionView.dequeueConfiguredReusableSupplementary(using: headerRegistration, for: indexPath)
        }
    }

    // MARK: - Snapshot Updates

    func applyState(
        pinned: [ThreadRowModel],
        regular: [ThreadRowModel],
        dates: DateDisplay,
        activeThreadId: String?,
        isMultiSelectMode: Bool,
        selectedThreadIds: Set<String>,
        isLoadingOlderRemote: Bool,
        hasMoreLocalPages: Bool,
        canLoadOlder: Bool,
        destinationKey: String,
        canArchive: Bool,
        footer: String? = nil,
        callbacks: ThreadListCollectionCallbacks
    ) {
        self.callbacks = callbacks
        updateCount += 1
        reapplyState = { [weak self] in
            self?.applyState(
                pinned: pinned,
                regular: regular,
                dates: dates,
                activeThreadId: activeThreadId,
                isMultiSelectMode: isMultiSelectMode,
                selectedThreadIds: selectedThreadIds,
                isLoadingOlderRemote: isLoadingOlderRemote,
                hasMoreLocalPages: hasMoreLocalPages,
                canLoadOlder: canLoadOlder,
                destinationKey: destinationKey,
                canArchive: canArchive,
                footer: footer,
                callbacks: callbacks
            )
        }
        if !archivingThreadIds.isEmpty {
            // Once the data drops a thread there is nothing left to hide, and Undo can bring it back.
            // Another list may be right to show it, such as Archive.
            let shown = destinationKey == lastDestinationKey ? Set((pinned + regular).map(\.threadId)) : []
            archivingThreadIds = archivingThreadIds.filter { shown.contains($0.key) }
        }
        // The data source exists from here on, so that no input is remembered without being applied.
        loadViewIfNeeded()
        // Only once the last page is shown is this the end.
        let footer = hasMoreLocalPages ? nil : footer
        // SwiftUI updates for much that the list doesn't show, such as each step of a sync.
        let input = Input(
            pinned: pinned, regular: regular, activeThreadId: activeThreadId, isMultiSelectMode: isMultiSelectMode,
            selectedThreadIds: selectedThreadIds, isLoadingOlderRemote: isLoadingOlderRemote,
            hasMoreLocalPages: hasMoreLocalPages, canLoadOlder: canLoadOlder, destinationKey: destinationKey,
            canArchive: canArchive, archivingThreadIds: Set(archivingThreadIds.keys), footer: footer
        )
        let datesChanged = dates != self.dates
        self.dates = dates
        guard input != lastInput else {
            if datesChanged {
                rewriteDates()
            }
            return
        }
        lastInput = input

        let previousModels = self.rowModelsById
        let previousActive = self.activeThreadId
        let previousMultiMode = self.isMultiSelectMode
        let previousSelected = self.selectedThreadIds
        let previousHadPinned = !self.pinnedIds.isEmpty
        let previousPinnedIds = self.pinnedIds
        let previousRegularIds = self.regularIds
        var nextMap: [String: ThreadRowModel] = [:]
        nextMap.reserveCapacity(pinned.count + regular.count)
        var nextPinnedIds: [String] = []
        nextPinnedIds.reserveCapacity(pinned.count)
        var nextRegularIds: [String] = []
        nextRegularIds.reserveCapacity(regular.count)

        for row in pinned where archivingThreadIds[row.threadId] == nil {
            if nextMap[row.threadId] == nil {
                nextMap[row.threadId] = row
                nextPinnedIds.append(row.threadId)
            }
        }
        for row in regular where archivingThreadIds[row.threadId] == nil {
            if nextMap[row.threadId] == nil {
                nextMap[row.threadId] = row
                nextRegularIds.append(row.threadId)
            }
        }
        let nextHadPinned = !nextPinnedIds.isEmpty

        let totalChanged = (nextPinnedIds.count + nextRegularIds.count) != (self.pinnedIds.count + self.regularIds.count)
        let loadingFinished = wasLoadingOlderRemote && !isLoadingOlderRemote
        let destinationChanged = !lastDestinationKey.isEmpty && lastDestinationKey != destinationKey
        // After a failure, or an end taken back, the bottom may ask again.
        let loadingAllowedAgain = canLoadOlder && !wasAbleToLoadOlder
        wasAbleToLoadOlder = canLoadOlder
        // A next page can turn out empty, leaving the count as it was and only the server to ask.
        let localPagesChanged = hasMoreLocalPages != hadMoreLocalPages
        hadMoreLocalPages = hasMoreLocalPages
        if totalChanged || loadingFinished || destinationChanged || loadingAllowedAgain || localPagesChanged {
            hasNotifiedBottomForCurrentCount = -1
        }
        wasLoadingOlderRemote = isLoadingOlderRemote
        if !destinationKey.isEmpty {
            lastDestinationKey = destinationKey
        }

        self.rowModelsById = nextMap
        self.pinnedIds = nextPinnedIds
        self.regularIds = nextRegularIds
        self.activeThreadId = activeThreadId
        self.isMultiSelectMode = isMultiSelectMode
        self.selectedThreadIds = selectedThreadIds
        let canArchiveChanged = self.canArchive != canArchive
        self.canArchive = canArchive
        archiveSwipe.isEnabled = canArchive && !isMultiSelectMode
        let previousFooterSection = Self.footerSection(self.footer, pinned: previousPinnedIds, regular: previousRegularIds)
        let footerSection = Self.footerSection(footer, pinned: nextPinnedIds, regular: nextRegularIds)
        let footerMoved = previousFooterSection != footerSection
        if self.footer != footer {
            self.footer = footer
            reconfigureFooter()
        }

        let oldSnapshot = dataSource.snapshot()
        let oldSet = Set(oldSnapshot.itemIdentifiers)

        var newSnapshot = NSDiffableDataSourceSnapshot<ThreadListSection, String>()
        if !nextPinnedIds.isEmpty {
            newSnapshot.appendSections([.pinned])
            newSnapshot.appendItems(nextPinnedIds, toSection: .pinned)
        }
        if !nextRegularIds.isEmpty {
            newSnapshot.appendSections([.messages])
            newSnapshot.appendItems(nextRegularIds, toSection: .messages)
        }

        // Determine which existing items need in-place reconfiguration (zero cell teardown!).
        var itemsToReconfigure: [String] = []
        for id in newSnapshot.itemIdentifiers where oldSet.contains(id) {
            if previousMultiMode != isMultiSelectMode || canArchiveChanged {
                itemsToReconfigure.append(id)
                continue
            }
            if previousModels[id] != nextMap[id] {
                itemsToReconfigure.append(id)
                continue
            }
            if id == previousActive || id == activeThreadId {
                if previousActive != activeThreadId {
                    itemsToReconfigure.append(id)
                    continue
                }
            }
            if previousSelected.contains(id) != selectedThreadIds.contains(id) {
                itemsToReconfigure.append(id)
                continue
            }
        }

        let rowsChanged = !itemsToReconfigure.isEmpty
        if datesChanged {
            itemsToReconfigure = newSnapshot.itemIdentifiers.filter(oldSet.contains)
        }

        if previousPinnedIds == nextPinnedIds, previousRegularIds == nextRegularIds, itemsToReconfigure.isEmpty {
            if footerMoved {
                collectionView.collectionViewLayout.invalidateLayout()
            }
            if destinationChanged {
                pendingScrollToTop = true
                resetScrollPositionToTop()
                scheduleVisibleThreadsReport()
            }
            // What let the bottom ask again is above, not in the rows. Later, as this is a SwiftUI update.
            Task { @MainActor [weak self] in
                self?.notifyIfBottomVisible()
            }
            return
        }

        if !itemsToReconfigure.isEmpty {
            newSnapshot.reconfigureItems(itemsToReconfigure)
        }

        // Invalidate layout BEFORE applying when pinned section presence toggles so the layout
        // provider's `headerMode` matches the new snapshot's supplementary items cleanly.
        if previousHadPinned != nextHadPinned || footerMoved {
            collectionView.collectionViewLayout.invalidateLayout()
        }

        let animate = !destinationChanged
            && !oldSet.isEmpty
            && UIView.areAnimationsEnabled
            && previousHadPinned == nextHadPinned
            && !footerMoved
        snapshotApplyCount += 1
        let apply = {
            self.dataSource.apply(newSnapshot, animatingDifferences: animate) { [weak self] in
                Task { @MainActor in
                    self?.notifyIfBottomVisible()
                }
            }
        }
        if animate, isCollapsingArchivedRow {
            // The collection view's own spring takes on this shorter one. A plain duration would cut its spring short, with a jump.
            UIView.animate(springDuration: Self.archiveCollapseDuration, bounce: 0, options: [.allowUserInteraction]) {
                apply()
            }
        } else {
            apply()
        }
        // Also covers rows that stay on screen but gained a message, which don't get `willDisplay`.
        if destinationChanged || rowsChanged || newSnapshot.itemIdentifiers != oldSnapshot.itemIdentifiers {
            scheduleVisibleThreadsReport()
        }

        if destinationChanged {
            pendingScrollToTop = true
            resetScrollPositionToTop()
        }

        // Refresh visible section headers so the Pinned count stays accurate after pin/unpin.
        let currentSections = dataSource.snapshot().sectionIdentifiers
        for (sectionIndex, section) in currentSections.enumerated() {
            if let header = collectionView.supplementaryView(
                forElementKind: UICollectionView.elementKindSectionHeader,
                at: IndexPath(item: 0, section: sectionIndex)
            ) as? ThreadSectionHeaderView {
                let count = section == .pinned ? self.pinnedIds.count : self.regularIds.count
                header.configure(section: section, count: count)
            }
        }
    }

    /// Writes the dates again on the cells there are. The rows stay what they are, so nothing else follows.
    private func rewriteDates() {
        var snapshot = dataSource.snapshot()
        guard !snapshot.itemIdentifiers.isEmpty else { return }
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        snapshotApplyCount += 1
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// The section whose end the footer marks.
    private static func footerSection(_ footer: String?, pinned: [String], regular: [String]) -> ThreadListSection? {
        guard footer != nil else { return nil }
        return !regular.isEmpty ? .messages : !pinned.isEmpty ? .pinned : nil
    }

    /// A footer on screen keeps its text until told otherwise.
    private func reconfigureFooter() {
        for view in collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
            if let view = view as? UICollectionViewListCell {
                configure(footer: view)
            }
        }
    }

    private func configure(footer view: UICollectionViewListCell) {
        var content = UIListContentConfiguration.plainFooter()
        content.text = footer
        content.textProperties.color = ThemePalette.UIKit.textSecondary
        content.textProperties.alignment = .center
        view.contentConfiguration = content
        view.accessibilityIdentifier = "threadList.footer"
    }

    private func resetScrollPositionToTop() {
        guard isViewLoaded, collectionView != nil else {
            pendingScrollToTop = true
            return
        }
        collectionView.layoutIfNeeded()
        let topOffset = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
        if collectionView.contentOffset != topOffset || collectionView.isDecelerating {
            collectionView.setContentOffset(topOffset, animated: false)
            collectionView.layoutIfNeeded()
        }
        if view.window != nil && collectionView.bounds.height > 0 {
            pendingScrollToTop = false
        }
    }

    // MARK: - Actions & Delegate

    /// Collapses the thread's row right away, without waiting for the archive to be saved and the list reloaded.
    func archive(_ threadId: String) {
        guard let callbacks else { return }
        let attempt = UUID()
        archivingThreadIds[threadId] = attempt
        isCollapsingArchivedRow = true
        reapplyState?()
        isCollapsingArchivedRow = false

        callbacks.onArchive(threadId) { [weak self] didArchive in
            guard didArchive else {
                self?.stopHiding(threadId, attempt: attempt)
                return
            }
            // The data normally drops the thread right away. Show it again if it stayed,
            // for example because a new reply arrived.
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                self?.stopHiding(threadId, attempt: attempt)
            }
        }
    }

    private func stopHiding(_ threadId: String, attempt: UUID) {
        // It may have been brought back and archived again since.
        guard archivingThreadIds[threadId] == attempt else { return }
        archivingThreadIds[threadId] = nil
        reapplyState?()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingScrollToTop = false
        // A load asked for may have failed, leaving nothing to re-arm the bottom. Only the user's own
        // scrolling asks again, so a lasting failure can't loop.
        hasNotifiedBottomForCurrentCount = -1
        notifyIfBottomVisible()
    }

    @objc private func handlePullToRefresh() {
        guard let callbacks else {
            refreshControl.endRefreshing()
            return
        }
        callbacks.onPullToRefresh { [weak self] in
            self?.refreshControl.endRefreshing()
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let threadId = dataSource.itemIdentifier(for: indexPath) else { return }
        if isMultiSelectMode {
            callbacks?.onToggleMultiSelect(threadId)
        } else {
            callbacks?.onSelectThread(threadId)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        scheduleVisibleThreadsReport()
        notifyIfNearBottom(indexPath)
    }

    /// A list shorter than the screen, or already at its end, gets no further `willDisplay`.
    private func notifyIfBottomVisible() {
        guard wasAbleToLoadOlder || hadMoreLocalPages else { return }
        for indexPath in collectionView.indexPathsForVisibleItems {
            notifyIfNearBottom(indexPath)
        }
    }

    private func notifyIfNearBottom(_ indexPath: IndexPath) {
        let total = pinnedIds.count + regularIds.count
        guard total > 0, hasNotifiedBottomForCurrentCount != total else { return }

        let sections = dataSource.snapshot().sectionIdentifiers
        guard indexPath.section == sections.count - 1 else { return }
        let lastSection = sections[indexPath.section]
        let sectionCount = lastSection == .pinned ? pinnedIds.count : regularIds.count
        if indexPath.item >= max(0, sectionCount - 8) {
            hasNotifiedBottomForCurrentCount = total
            callbacks?.onReachBottom()
        }
    }

    // MARK: - Visible Threads

    /// Coalesces the many row changes of one layout pass into a single report.
    private func scheduleVisibleThreadsReport() {
        guard !isVisibleThreadsReportScheduled else { return }
        isVisibleThreadsReportScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isVisibleThreadsReportScheduled = false
            reportVisibleThreads()
        }
    }

    private func reportVisibleThreads() {
        guard dataSource != nil else { return }
        let visibleIds = collectionView.indexPathsForVisibleItems.sorted()
            .compactMap { dataSource.itemIdentifier(for: $0) }
        guard let lastVisibleId = visibleIds.last else { return }
        let allIds = pinnedIds + regularIds
        let upcomingIds = allIds.firstIndex(of: lastVisibleId).map { allIds[($0 + 1)...].prefix(4) } ?? []
        callbacks?.onVisibleThreadsChanged(visibleIds + upcomingIds)
    }
}

/// SwiftUI bridge hosting `ThreadListCollectionViewController`.
struct ThreadListCollectionViewRepresentable: UIViewControllerRepresentable {
    let pinned: [ThreadRowModel]
    let regular: [ThreadRowModel]
    let dates: DateDisplay
    let activeThreadId: String?
    let isMultiSelectMode: Bool
    let selectedThreadIds: Set<String>
    let isLoadingOlderRemote: Bool
    let hasMoreLocalPages: Bool
    let canLoadOlder: Bool
    let destinationKey: String
    let canArchive: Bool
    let footer: String?
    let avatarStore: AvatarStore
    let callbacks: ThreadListCollectionCallbacks

    func makeUIViewController(context: Context) -> ThreadListCollectionViewController {
        ThreadListCollectionViewController(avatarStore: avatarStore)
    }

    func updateUIViewController(_ uiViewController: ThreadListCollectionViewController, context: Context) {
        uiViewController.applyState(
            pinned: pinned,
            regular: regular,
            dates: dates,
            activeThreadId: activeThreadId,
            isMultiSelectMode: isMultiSelectMode,
            selectedThreadIds: selectedThreadIds,
            isLoadingOlderRemote: isLoadingOlderRemote,
            hasMoreLocalPages: hasMoreLocalPages,
            canLoadOlder: canLoadOlder,
            destinationKey: destinationKey,
            canArchive: canArchive,
            footer: footer,
            callbacks: callbacks
        )
    }
}
