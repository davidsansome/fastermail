import DesignSystem
import SwiftUI
import UIKit

/// Callbacks bridged from the 120Hz UIKit `UICollectionView` back to `ThreadListView`.
@MainActor
struct ThreadListCollectionCallbacks {
    let onSelectThread: (String) -> Void
    let onToggleMultiSelect: (String) -> Void
    /// Returns `true` when the swipe action executed immediately, or `false` when a confirmation dialog is pending.
    let onSwipeAction: (SwipeAction, ThreadRowModel) -> Bool
    let onPullToRefresh: (@escaping @MainActor () -> Void) -> Void
    let onReachBottom: () -> Void
    /// The threads on screen, top to bottom, followed by the next few below them.
    let onVisibleThreadsChanged: ([String]) -> Void
}

/// Pure UIKit 120Hz `UICollectionView` controller using `UICollectionLayoutListConfiguration`
/// + `UICollectionViewDiffableDataSource` with sticky Pinned section headers and configurable swipes.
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
        let swipeConfig: ThreadListSwipeConfig
        let footer: String?
    }

    private var lastInput: Input?
    /// Which the rows' dates are written by, as each cell is filled.
    private var dates: DateDisplay?
    /// For tests: how often SwiftUI has updated the list, and how often that changed what is in it.
    private(set) var updateCount = 0
    private(set) var snapshotApplyCount = 0
    private var callbacks: ThreadListCollectionCallbacks?
    private var rowModelsById: [String: ThreadRowModel] = [:]
    private var pinnedIds: [String] = []
    private var regularIds: [String] = []
    private var activeThreadId: String?
    private var isMultiSelectMode: Bool = false
    private var selectedThreadIds: Set<String> = []
    /// Shown after the last row.
    private var footer: String?
    private var swipeConfig = ThreadListSwipeConfig(
        leading: .toggleRead,
        trailingPrimary: .archive,
        trailingSecondary: .delete,
        isTrashOrJunk: false,
        canArchive: true
    )
    private var hasNotifiedBottomForCurrentCount: Int = -1
    private var wasLoadingOlderRemote: Bool = false
    private var wasAbleToLoadOlder: Bool = false
    private var hadMoreLocalPages: Bool = false
    private var lastDestinationKey: String = ""
    private var pendingScrollToTop: Bool = false
    private var isVisibleThreadsReportScheduled = false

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

            listConfig.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                self?.makeLeadingSwipeConfiguration(for: indexPath)
            }

            listConfig.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                self?.makeTrailingSwipeConfiguration(for: indexPath)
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
                isActiveThread: !self.isMultiSelectMode && self.activeThreadId == threadId,
                isMultiSelectMode: self.isMultiSelectMode,
                isMultiSelected: self.isMultiSelectMode && self.selectedThreadIds.contains(threadId)
            )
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
        swipeConfig: ThreadListSwipeConfig,
        footer: String? = nil,
        callbacks: ThreadListCollectionCallbacks
    ) {
        self.callbacks = callbacks
        updateCount += 1
        // The data source exists from here on, so that no input is remembered without being applied.
        loadViewIfNeeded()
        // Only once the last page is shown is this the end.
        let footer = hasMoreLocalPages ? nil : footer
        // SwiftUI updates for much that the list doesn't show, such as each step of a sync.
        let input = Input(
            pinned: pinned, regular: regular, activeThreadId: activeThreadId, isMultiSelectMode: isMultiSelectMode,
            selectedThreadIds: selectedThreadIds, isLoadingOlderRemote: isLoadingOlderRemote,
            hasMoreLocalPages: hasMoreLocalPages, canLoadOlder: canLoadOlder, destinationKey: destinationKey,
            swipeConfig: swipeConfig, footer: footer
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
        let nextHadPinned = !pinned.isEmpty

        var nextMap: [String: ThreadRowModel] = [:]
        nextMap.reserveCapacity(pinned.count + regular.count)
        var nextPinnedIds: [String] = []
        nextPinnedIds.reserveCapacity(pinned.count)
        var nextRegularIds: [String] = []
        nextRegularIds.reserveCapacity(regular.count)

        for row in pinned {
            if nextMap[row.threadId] == nil {
                nextMap[row.threadId] = row
                nextPinnedIds.append(row.threadId)
            }
        }
        for row in regular {
            if nextMap[row.threadId] == nil {
                nextMap[row.threadId] = row
                nextRegularIds.append(row.threadId)
            }
        }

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
        self.swipeConfig = swipeConfig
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
        dataSource.apply(newSnapshot, animatingDifferences: animate) { [weak self] in
            Task { @MainActor in
                self?.notifyIfBottomVisible()
            }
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

    // MARK: - Configurable Swipe Actions

    private func isSwipeActionAvailable(_ action: SwipeAction) -> Bool {
        switch action {
        case .none:
            return false
        case .archive:
            return swipeConfig.canArchive
        default:
            return true
        }
    }

    private func makeLeadingSwipeConfiguration(for indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isMultiSelectMode,
              isSwipeActionAvailable(swipeConfig.leading),
              let threadId = dataSource.itemIdentifier(for: indexPath),
              let model = rowModelsById[threadId]
        else { return nil }

        let action = makeContextualAction(for: swipeConfig.leading, model: model)
        let config = UISwipeActionsConfiguration(actions: [action])
        config.performsFirstActionWithFullSwipe = swipeConfig.leading != .move
        return config
    }

    private func makeTrailingSwipeConfiguration(for indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isMultiSelectMode,
              let threadId = dataSource.itemIdentifier(for: indexPath),
              let model = rowModelsById[threadId]
        else { return nil }

        var actions: [UIContextualAction] = []
        var firstAction: SwipeAction?
        if isSwipeActionAvailable(swipeConfig.trailingPrimary) {
            actions.append(makeContextualAction(for: swipeConfig.trailingPrimary, model: model))
            firstAction = swipeConfig.trailingPrimary
        }
        if isSwipeActionAvailable(swipeConfig.trailingSecondary)
            && swipeConfig.trailingSecondary != swipeConfig.trailingPrimary
        {
            actions.append(makeContextualAction(for: swipeConfig.trailingSecondary, model: model))
            if firstAction == nil {
                firstAction = swipeConfig.trailingSecondary
            }
        }
        guard !actions.isEmpty else { return nil }

        let config = UISwipeActionsConfiguration(actions: actions)
        config.performsFirstActionWithFullSwipe = firstAction != .move && !(firstAction == .delete && swipeConfig.isTrashOrJunk)
        return config
    }

    private func makeContextualAction(for swipeAction: SwipeAction, model: ThreadRowModel) -> UIContextualAction {
        let style: UIContextualAction.Style = (swipeAction == .delete && swipeConfig.isTrashOrJunk)
            ? .destructive
            : .normal

        let title: String
        let symbolName: String
        let backgroundColor: UIColor

        switch swipeAction {
        case .archive:
            title = "Archive"
            symbolName = "archivebox.fill"
            backgroundColor = ThemePalette.UIKit.swipeArchive
        case .delete:
            title = swipeConfig.isTrashOrJunk ? "Delete Forever" : "Delete"
            symbolName = "trash.fill"
            backgroundColor = ThemePalette.UIKit.swipeDelete
        case .toggleRead:
            title = model.isUnread ? "Read" : "Unread"
            symbolName = model.isUnread ? "envelope.open.fill" : "envelope.badge.fill"
            backgroundColor = ThemePalette.UIKit.swipeRead
        case .togglePin:
            title = model.isPinned ? "Unpin" : "Pin"
            symbolName = model.isPinned ? "pin.slash.fill" : "pin.fill"
            backgroundColor = ThemePalette.UIKit.swipePin
        case .move:
            title = "Move"
            symbolName = "folder.fill"
            backgroundColor = ThemePalette.UIKit.swipeMove
        case .none:
            title = ""
            symbolName = "minus"
            backgroundColor = ThemePalette.UIKit.backgroundSecondary
        }

        let threadId = model.threadId
        let action = UIContextualAction(style: style, title: title) { [weak self] _, _, completion in
            guard let self, let latestModel = self.rowModelsById[threadId] else {
                completion(false)
                return
            }
            let performed = self.callbacks?.onSwipeAction(swipeAction, latestModel) ?? false
            completion(performed)
        }
        action.backgroundColor = backgroundColor
        action.image = UIImage(systemName: symbolName)?.withTintColor(
            ThemePalette.UIKit.onSwipeAction,
            renderingMode: .alwaysOriginal
        )
        return action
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
    let swipeConfig: ThreadListSwipeConfig
    let footer: String?
    let callbacks: ThreadListCollectionCallbacks

    func makeUIViewController(context: Context) -> ThreadListCollectionViewController {
        ThreadListCollectionViewController()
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
            swipeConfig: swipeConfig,
            footer: footer,
            callbacks: callbacks
        )
    }
}
