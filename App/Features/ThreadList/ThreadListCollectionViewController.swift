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

    private let avatarStore: AvatarStore
    private var callbacks: ThreadListCollectionCallbacks?
    private var rowModelsById: [String: ThreadRowModel] = [:]
    private var pinnedIds: [String] = []
    private var regularIds: [String] = []
    private var activeThreadId: String?
    private var isMultiSelectMode: Bool = false
    private var selectedThreadIds: Set<String> = []
    private var archiveSwipe: ArchiveSwipeController!
    private var canArchive: Bool = false
    /// Threads hidden as soon as they are swiped away, until the list data catches up.
    private var archivingThreadIds: Set<String> = []
    /// Applies the last state again, for when `archivingThreadIds` changes.
    private var reapplyState: (() -> Void)?
    private var isCollapsingArchivedRow = false
    private static let archiveCollapseDuration: TimeInterval = 0.15
    private var hasNotifiedBottomForCurrentCount: Int = -1
    private var wasLoadingOlderRemote: Bool = false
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
            guard let self, let model = self.rowModelsById[threadId] else {
                cell.configurePlaceholder()
                return
            }
            cell.configure(
                with: model,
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

        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(
                using: headerRegistration,
                for: indexPath
            )
        }
    }

    // MARK: - Snapshot Updates

    func applyState(
        pinned: [ThreadRowModel],
        regular: [ThreadRowModel],
        activeThreadId: String?,
        isMultiSelectMode: Bool,
        selectedThreadIds: Set<String>,
        isLoadingOlderRemote: Bool,
        destinationKey: String,
        canArchive: Bool,
        callbacks: ThreadListCollectionCallbacks
    ) {
        self.callbacks = callbacks
        reapplyState = { [weak self] in
            self?.applyState(
                pinned: pinned,
                regular: regular,
                activeThreadId: activeThreadId,
                isMultiSelectMode: isMultiSelectMode,
                selectedThreadIds: selectedThreadIds,
                isLoadingOlderRemote: isLoadingOlderRemote,
                destinationKey: destinationKey,
                canArchive: canArchive,
                callbacks: callbacks
            )
        }
        if !archivingThreadIds.isEmpty {
            // Once the data drops a thread there is nothing left to hide, and Undo can bring it back.
            archivingThreadIds.formIntersection((pinned + regular).map(\.threadId))
        }

        let previousModels = self.rowModelsById
        let previousActive = self.activeThreadId
        let previousMultiMode = self.isMultiSelectMode
        let previousSelected = self.selectedThreadIds
        let previousHadPinned = !self.pinnedIds.isEmpty
        let nextHadPinned = !pinned.isEmpty

        var nextMap: [String: ThreadRowModel] = [:]
        nextMap.reserveCapacity(pinned.count + regular.count)
        var nextPinnedIds: [String] = []
        nextPinnedIds.reserveCapacity(pinned.count)
        var nextRegularIds: [String] = []
        nextRegularIds.reserveCapacity(regular.count)

        for row in pinned where !archivingThreadIds.contains(row.threadId) {
            if nextMap[row.threadId] == nil {
                nextMap[row.threadId] = row
                nextPinnedIds.append(row.threadId)
            }
        }
        for row in regular where !archivingThreadIds.contains(row.threadId) {
            if nextMap[row.threadId] == nil {
                nextMap[row.threadId] = row
                nextRegularIds.append(row.threadId)
            }
        }

        let totalChanged = (nextPinnedIds.count + nextRegularIds.count) != (self.pinnedIds.count + self.regularIds.count)
        let loadingFinished = wasLoadingOlderRemote && !isLoadingOlderRemote
        let destinationChanged = !lastDestinationKey.isEmpty && lastDestinationKey != destinationKey
        if totalChanged || loadingFinished || destinationChanged {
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
        self.canArchive = canArchive
        archiveSwipe?.isEnabled = canArchive && !isMultiSelectMode

        guard dataSource != nil else { return }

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
            if previousMultiMode != isMultiSelectMode {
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

        if !itemsToReconfigure.isEmpty {
            newSnapshot.reconfigureItems(itemsToReconfigure)
        }

        // Invalidate layout BEFORE applying when pinned section presence toggles so the layout
        // provider's `headerMode` matches the new snapshot's supplementary items cleanly.
        if previousHadPinned != nextHadPinned {
            collectionView.collectionViewLayout.invalidateLayout()
        }

        let animate = !destinationChanged
            && !oldSet.isEmpty
            && UIView.areAnimationsEnabled
            && previousHadPinned == nextHadPinned
        if animate, isCollapsingArchivedRow {
            // The collection view's own spring takes on this shorter one. A plain duration would cut its spring short, with a jump.
            UIView.animate(springDuration: Self.archiveCollapseDuration, bounce: 0, options: [.allowUserInteraction]) {
                self.dataSource.apply(newSnapshot, animatingDifferences: true)
            }
        } else {
            dataSource.apply(newSnapshot, animatingDifferences: animate)
        }
        // Also covers rows that stay on screen but gained a message, which don't get `willDisplay`.
        if destinationChanged || !itemsToReconfigure.isEmpty || newSnapshot.itemIdentifiers != oldSnapshot.itemIdentifiers {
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
    private func archive(_ threadId: String) {
        guard let callbacks else { return }
        archivingThreadIds.insert(threadId)
        isCollapsingArchivedRow = true
        reapplyState?()
        isCollapsingArchivedRow = false

        callbacks.onArchive(threadId) { [weak self] didArchive in
            guard didArchive else {
                self?.stopHiding(threadId)
                return
            }
            // The data normally drops the thread right away. Show it again if it stayed,
            // for example because a new reply arrived.
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                self?.stopHiding(threadId)
            }
        }
    }

    private func stopHiding(_ threadId: String) {
        guard archivingThreadIds.remove(threadId) != nil else { return }
        reapplyState?()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingScrollToTop = false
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
    let activeThreadId: String?
    let isMultiSelectMode: Bool
    let selectedThreadIds: Set<String>
    let isLoadingOlderRemote: Bool
    let destinationKey: String
    let canArchive: Bool
    let avatarStore: AvatarStore
    let callbacks: ThreadListCollectionCallbacks

    func makeUIViewController(context: Context) -> ThreadListCollectionViewController {
        ThreadListCollectionViewController(avatarStore: avatarStore)
    }

    func updateUIViewController(_ uiViewController: ThreadListCollectionViewController, context: Context) {
        uiViewController.applyState(
            pinned: pinned,
            regular: regular,
            activeThreadId: activeThreadId,
            isMultiSelectMode: isMultiSelectMode,
            selectedThreadIds: selectedThreadIds,
            isLoadingOlderRemote: isLoadingOlderRemote,
            destinationKey: destinationKey,
            canArchive: canArchive,
            callbacks: callbacks
        )
    }
}
