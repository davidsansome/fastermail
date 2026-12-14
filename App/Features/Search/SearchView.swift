import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine

/// Hybrid local SQLite FTS5 + background JMAP server search sheet.
public struct SearchView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss

    @State private var query: String = ""
    @State private var items: [HybridSearchItem] = []
    @State private var isRemotePending: Bool = false
    @State private var hasCompletedInitialPass: Bool = false
    @State private var remoteError: String?
    @State private var savedSearches: [SavedSearchRecord] = []
    @State private var isSaveSheetPresented: Bool = false
    @State private var loadingResultEmailId: String?
    @State private var openResultTask: Task<Void, Never>?
    @State private var actionErrorMessage: String?
    @FocusState private var isSearchFieldFocused: Bool

    private let historyStore = SearchHistoryStore.shared

    public init() {}

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedQuery: ParsedSearchQuery {
        SearchQueryParser.parse(trimmedQuery)
    }

    private var hasExecutableQuery: Bool {
        !parsedQuery.isEmpty
    }

    private var isOfflineLocalMode: Bool {
        environment.isOffline || environment.syncEngine == nil || remoteError != nil
    }

    private var highlightTerms: [String] {
        SearchHighlightFormatter.highlightTerms(from: trimmedQuery)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchHeaderBar
                operatorChipsStrip

                Rectangle()
                    .fill(ThemePalette.separator)
                    .frame(height: DesignMetrics.hairlineWidth)

                contentArea
            }
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ThemePalette.accent)
                        .accessibilityIdentifier("search.doneButton")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isSaveSheetPresented = true
                    } label: {
                        Label("Save Search", systemImage: "bookmark")
                            .labelStyle(.titleAndIcon)
                            .font(Typography.buttonLabel)
                    }
                    .foregroundStyle(hasExecutableQuery ? ThemePalette.accent : ThemePalette.textTertiary)
                    .disabled(!hasExecutableQuery)
                    .accessibilityIdentifier("search.saveButton")
                }
            }
            .sheet(isPresented: $isSaveSheetPresented) {
                SaveSearchSheet(
                    query: trimmedQuery
                ) { record, symbol in
                    Task {
                        await loadSavedSearches()
                    }
                    router.showUndoBanner(
                        message: "Saved “\(record.name)”",
                        systemImage: symbol,
                        duration: 3.0
                    )
                }
            }
            .alert(
                "Search Error",
                isPresented: Binding(
                    get: { actionErrorMessage != nil },
                    set: { if !$0 { actionErrorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { actionErrorMessage = nil }
            } message: {
                Text(actionErrorMessage ?? "")
            }
            .task(id: environment.dbChangeRevision) {
                await loadSavedSearches()
            }
            .task(id: query) {
                await executeSearch(for: query)
            }
            .onAppear {
                Task { @MainActor in
                    isSearchFieldFocused = true
                    await loadSavedSearches()
                }
            }
            .onDisappear {
                openResultTask?.cancel()
                openResultTask = nil
                loadingResultEmailId = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("search.root")
    }

    // MARK: - Search Header & Source Badge

    private var searchHeaderBar: some View {
        VStack(spacing: DesignMetrics.spacingSM) {
            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ThemePalette.textTertiary)
                    .accessibilityHidden(true)

                TextField("Search mail, senders, operators…", text: $query)
                    .font(.body)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.search)
                    .focused($isSearchFieldFocused)
                    .onSubmit {
                        if hasExecutableQuery {
                            historyStore.record(query: trimmedQuery)
                        }
                    }
                    .accessibilityIdentifier("search.queryField")

                if !query.isEmpty {
                    Button {
                        query = ""
                        isSearchFieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.textTertiary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("search.clearButton")
                }
            }
            .padding(.horizontal, DesignMetrics.spacingMD)
            .frame(minHeight: DesignMetrics.minimumTapTarget)
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .fill(ThemePalette.backgroundSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .strokeBorder(
                        isSearchFieldFocused ? ThemePalette.accent.opacity(0.6) : ThemePalette.borderSubtle,
                        lineWidth: DesignMetrics.hairlineWidth
                    )
            )

            HStack(spacing: DesignMetrics.spacingSM) {
                sourceStatusBadge

                Spacer(minLength: 0)

                if hasExecutableQuery && hasCompletedInitialPass {
                    Text(resultCountSummary)
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.textTertiary)
                        .accessibilityIdentifier("search.resultCount")
                }
            }
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.top, DesignMetrics.spacingSM)
        .padding(.bottom, DesignMetrics.spacingSM)
        .background(ThemePalette.backgroundPrimary)
    }

    private var sourceStatusBadge: some View {
        HStack(spacing: DesignMetrics.spacingXS) {
            if isRemotePending && !isOfflineLocalMode {
                ProgressView()
                    .controlSize(.mini)
                    .tint(ThemePalette.accent)
            } else {
                Image(systemName: isOfflineLocalMode ? "internaldrive" : "bolt.horizontal.fill")
                    .font(Typography.labelPill)
            }

            Text(sourceBadgeTitle)
                .font(Typography.labelPill)
        }
        .foregroundStyle(isOfflineLocalMode ? ThemePalette.offlineBannerText : ThemePalette.accent)
        .padding(.horizontal, DesignMetrics.spacingSM)
        .padding(.vertical, DesignMetrics.spacingXXS + 1)
        .background(
            Capsule(style: .continuous)
                .fill(isOfflineLocalMode ? ThemePalette.offlineBannerBackground : ThemePalette.accentSubtle)
        )
        .accessibilityIdentifier("search.sourceBadge")
    }

    private var sourceBadgeTitle: String {
        if isOfflineLocalMode {
            return "Offline Local"
        }
        if isRemotePending {
            return "Local + Server…"
        }
        return "Local + Server"
    }

    private var resultCountSummary: String {
        if items.isEmpty && isRemotePending {
            return "Searching server…"
        }
        switch items.count {
        case 0: return "No matches"
        case 1: return "1 match"
        default: return "\(items.count) matches"
        }
    }

    // MARK: - Operator Chips Strip

    private var operatorChipsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignMetrics.spacingSM) {
                ForEach(SearchOperatorChip.allCases) { chip in
                    let active = chip.isActive(in: query)
                    Button {
                        query = chip.apply(to: query)
                        isSearchFieldFocused = true
                    } label: {
                        HStack(spacing: DesignMetrics.spacingXS) {
                            Image(systemName: chip.systemImage)
                                .font(Typography.labelPill)
                            Text(chip.displayLabel)
                                .font(Typography.labelPill)
                        }
                        .foregroundStyle(active ? ThemePalette.onAccent : ThemePalette.textPrimary)
                        .padding(.horizontal, DesignMetrics.spacingMD)
                        .padding(.vertical, DesignMetrics.spacingXS + 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(active ? ThemePalette.accent : ThemePalette.backgroundSecondary)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    active ? ThemePalette.accent : ThemePalette.borderSubtle,
                                    lineWidth: DesignMetrics.hairlineWidth
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Filter \(chip.displayLabel)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier(chip.accessibilityID)
                }
            }
            .padding(.horizontal, DesignMetrics.spacingLG)
            .padding(.vertical, DesignMetrics.spacingSM)
        }
        .background(ThemePalette.backgroundPrimary)
        .accessibilityIdentifier("search.operatorChips")
    }

    // MARK: - Main Content Area

    @ViewBuilder
    private var contentArea: some View {
        if !hasExecutableQuery {
            landingContent
        } else if items.isEmpty && (isRemotePending || !hasCompletedInitialPass) {
            searchingLoadingState
        } else if items.isEmpty && hasCompletedInitialPass && !isRemotePending {
            EmptyMailboxView.noSearchResults(
                query: trimmedQuery,
                accessibilityIdentifier: "search.emptyResults"
            ) {
                query = ""
                isSearchFieldFocused = true
            }
        } else {
            resultsList
        }
    }

    private var searchingLoadingState: some View {
        VStack(spacing: DesignMetrics.spacingMD) {
            ProgressView()
                .controlSize(.regular)
                .tint(ThemePalette.accent)
            Text(isRemotePending ? "Searching mail on server…" : "Searching…")
                .font(Typography.previewSnippet)
                .foregroundStyle(ThemePalette.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.backgroundPrimary)
        .accessibilityIdentifier("search.loadingState")
    }

    private var landingContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingXL) {
                if !trimmedQuery.isEmpty && !hasExecutableQuery {
                    incompleteOperatorHint
                }

                if !savedSearches.isEmpty {
                    savedSearchesSection
                }

                if !historyStore.recentQueries.isEmpty {
                    recentSearchesSection
                }

                if savedSearches.isEmpty && historyStore.recentQueries.isEmpty {
                    searchTipsCard
                }
            }
            .padding(DesignMetrics.spacingLG)
        }
        .background(ThemePalette.backgroundPrimary)
    }

    private var incompleteOperatorHint: some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "text.cursor")
                .font(.subheadline)
                .foregroundStyle(ThemePalette.accent)
            Text("Type a value after \(trimmedQuery) to filter messages.")
                .font(Typography.previewSnippet)
                .foregroundStyle(ThemePalette.textSecondary)
        }
        .padding(DesignMetrics.spacingMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .fill(ThemePalette.accentSubtle)
        )
    }

    private var savedSearchesSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            Text("SAVED SEARCHES")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)

            VStack(spacing: 0) {
                ForEach(Array(savedSearches.enumerated()), id: \.element.id) { index, saved in
                    HStack(spacing: DesignMetrics.spacingMD) {
                        Button {
                            query = saved.query
                            historyStore.record(query: saved.query)
                        } label: {
                            HStack(spacing: DesignMetrics.spacingMD) {
                                Image(systemName: saved.symbolName ?? historyStore.icon(for: saved.id))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(ThemePalette.accent)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                                    Text(saved.name)
                                        .font(Typography.subjectUnread)
                                        .foregroundStyle(ThemePalette.textPrimary)
                                        .lineLimit(1)
                                    Text(saved.query)
                                        .font(Typography.monoCaption)
                                        .foregroundStyle(ThemePalette.textSecondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: DesignMetrics.minimumTapTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("search.saved.\(saved.id)")

                        Button {
                            deleteSavedSearch(saved)
                        } label: {
                            Image(systemName: "trash")
                                .font(.footnote)
                                .foregroundStyle(ThemePalette.textTertiary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete saved search \(saved.name)")
                    }
                    .padding(.horizontal, DesignMetrics.spacingMD)

                    if index < savedSearches.count - 1 {
                        Rectangle()
                            .fill(ThemePalette.separator)
                            .frame(height: DesignMetrics.hairlineWidth)
                            .padding(.leading, DesignMetrics.spacingMD + 24 + DesignMetrics.spacingMD)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .fill(ThemePalette.backgroundSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
            )
        }
    }

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            HStack {
                Text("RECENT SEARCHES")
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.textTertiary)
                Spacer()
                Button("Clear") {
                    historyStore.clearRecent()
                }
                .font(Typography.labelPill)
                .foregroundStyle(ThemePalette.accent)
                .accessibilityIdentifier("search.clearRecentButton")
            }

            VStack(spacing: 0) {
                ForEach(Array(historyStore.recentQueries.enumerated()), id: \.element) { index, recent in
                    HStack(spacing: DesignMetrics.spacingMD) {
                        Button {
                            query = recent
                        } label: {
                            HStack(spacing: DesignMetrics.spacingMD) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.subheadline)
                                    .foregroundStyle(ThemePalette.textTertiary)
                                    .frame(width: 24)

                                Text(recent)
                                    .font(Typography.subjectRead)
                                    .foregroundStyle(ThemePalette.textPrimary)
                                    .lineLimit(1)

                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: DesignMetrics.minimumTapTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("search.recent.\(index)")

                        Button {
                            historyStore.remove(query: recent)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(ThemePalette.textTertiary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(recent)")
                    }
                    .padding(.horizontal, DesignMetrics.spacingMD)

                    if index < historyStore.recentQueries.count - 1 {
                        Rectangle()
                            .fill(ThemePalette.separator)
                            .frame(height: DesignMetrics.hairlineWidth)
                            .padding(.leading, DesignMetrics.spacingMD + 24 + DesignMetrics.spacingMD)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .fill(ThemePalette.backgroundSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
            )
        }
    }

    private var searchTipsCard: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ThemePalette.accent)
                Text("Instant Hybrid Search")
                    .font(Typography.messageHeaderTitle)
                    .foregroundStyle(ThemePalette.textPrimary)
            }

            Text("Results stream instantly from your local SQLite index and merge automatically with full-history server search.")
                .font(Typography.previewSnippet)
                .foregroundStyle(ThemePalette.textSecondary)

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
                tipRow(example: "from:alice", detail: "Messages from a sender")
                tipRow(example: "has:attachment", detail: "Emails with files attached")
                tipRow(example: "is:unread is:pinned", detail: "Pinned unread conversations")
            }
        }
        .padding(DesignMetrics.spacingLG)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .fill(ThemePalette.backgroundSecondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
    }

    private func tipRow(example: String, detail: String) -> some View {
        Button {
            query = example
            isSearchFieldFocused = true
        } label: {
            HStack(spacing: DesignMetrics.spacingSM) {
                Text(example)
                    .font(Typography.monoCaption)
                    .foregroundStyle(ThemePalette.accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, DesignMetrics.spacingSM)
                    .padding(.vertical, DesignMetrics.spacingXXS + 1)
                    .background(
                        RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                            .fill(ThemePalette.accentSubtle)
                    )
                Text(detail)
                    .font(Typography.previewSnippet)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, DesignMetrics.spacingXXS)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Results List

    private var resultsList: some View {
        List {
            ForEach(items) { item in
                Button {
                    selectResult(item)
                } label: {
                    SearchResultRowView(
                        item: item,
                        localHighlightTerms: highlightTerms,
                        isLoading: loadingResultEmailId == item.email.id
                    )
                }
                .buttonStyle(.plain)
                .disabled(loadingResultEmailId == item.email.id)
                .listRowBackground(ThemePalette.backgroundPrimary)
                .listRowInsets(EdgeInsets(
                    top: DesignMetrics.spacingSM + 2,
                    leading: DesignMetrics.spacingLG,
                    bottom: DesignMetrics.spacingSM + 2,
                    trailing: DesignMetrics.spacingLG
                ))
                .listRowSeparatorTint(ThemePalette.separator)
                .accessibilityIdentifier("search.result.\(item.email.id)")
            }

            if isRemotePending && !items.isEmpty {
                HStack(spacing: DesignMetrics.spacingSM) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ThemePalette.accent)
                    Text("Checking older mail on server…")
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, DesignMetrics.spacingSM)
                .listRowBackground(ThemePalette.backgroundPrimary)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ThemePalette.backgroundPrimary)
        .accessibilityIdentifier("search.resultsList")
    }

    // MARK: - Search Execution & Persistence

    private func executeSearch(for rawQuery: String) async {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = SearchQueryParser.parse(trimmed)

        // Reset stale results immediately so prior query rows are never painted with new highlight terms.
        items = []
        hasCompletedInitialPass = false
        remoteError = nil

        guard !parsed.isEmpty else {
            isRemotePending = false
            return
        }

        guard let engine = environment.syncEngine else {
            isRemotePending = false
            // Fallback: local-only FTS5 when engine isn't active yet.
            if let accountId = environment.accountId {
                let hits = (try? await environment.database.reader.read { db in
                    try FTS5Indexer().search(
                        accountId: accountId,
                        parsedQuery: parsed,
                        limit: 50,
                        sort: .dateDescending,
                        includeTrashAndJunk: false,
                        in: db
                    )
                }) ?? []
                guard !Task.isCancelled else { return }
                items = hits.map {
                    HybridSearchItem(email: $0.email, source: .local, rank: $0.rank)
                }
            }
            guard !Task.isCancelled else { return }
            hasCompletedInitialPass = true
            return
        }

        // 1. Instant local FTS5 pass (zero debounce so local matches appear immediately).
        let localItems: [HybridSearchItem]
        do {
            localItems = try await engine.searchCoordinator.searchLocal(
                query: trimmed,
                limit: 50,
                collapseByThread: false
            )
        } catch is CancellationError {
            return
        } catch {
            localItems = []
        }

        guard !Task.isCancelled else { return }

        items = localItems
        hasCompletedInitialPass = true

        if environment.isOffline {
            isRemotePending = false
            return
        }

        // 2. Debounce remote JMAP search (~250ms) so rapid keystrokes cancel before hitting the server.
        isRemotePending = true
        do {
            try await Task.sleep(for: .milliseconds(250))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }

        do {
            let snapshot = try await engine.searchCoordinator.searchHybrid(
                query: trimmed,
                limit: 50,
                collapseByThread: false
            )
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.16)) {
                items = snapshot.items
                isRemotePending = false
                remoteError = snapshot.remoteError
                hasCompletedInitialPass = true
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            isRemotePending = false
            remoteError = error.localizedDescription
        }
    }

    private func selectResult(_ item: HybridSearchItem) {
        historyStore.record(query: trimmedQuery)

        openResultTask?.cancel()
        openResultTask = Task { @MainActor in
            let threadId = item.email.threadId
            let emailId = item.email.id
            let accountId = environment.accountId

            let isCachedLocally: Bool
            if item.source == .remote {
                isCachedLocally = false
            } else if let accountId {
                isCachedLocally = (try? await environment.database.reader.read { db in
                    try Int.fetchOne(
                        db,
                        sql: "SELECT 1 FROM emails WHERE accountId = ? AND id = ? LIMIT 1",
                        arguments: [accountId, emailId]
                    ) != nil
                }) ?? false
            } else {
                isCachedLocally = true
            }

            guard !Task.isCancelled else { return }

            if !isCachedLocally {
                guard let engine = environment.syncEngine, !environment.isOffline else {
                    actionErrorMessage = "Connect to the internet to open this older server conversation."
                    return
                }

                loadingResultEmailId = emailId
                defer {
                    if loadingResultEmailId == emailId {
                        loadingResultEmailId = nil
                    }
                }

                do {
                    try await engine.fetchAndCacheThread(threadId: threadId)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    actionErrorMessage = "Couldn't load conversation: \(error.localizedDescription)"
                    return
                }

                guard !Task.isCancelled else { return }
            }

            router.selectedThreadID = threadId
            dismiss()
        }
    }

    private func loadSavedSearches() async {
        guard let accountId = environment.accountId else {
            savedSearches = []
            return
        }
        let database = environment.database
        let fetched = (try? await database.reader.read { db in
            try SavedSearchRecord.fetchAll(
                db,
                sql: "SELECT * FROM saved_searches WHERE accountId = ? ORDER BY sortOrder ASC, createdAt DESC",
                arguments: [accountId]
            )
        }) ?? []
        guard !Task.isCancelled else { return }
        savedSearches = fetched
    }

    private func deleteSavedSearch(_ saved: SavedSearchRecord) {
        let database = environment.database
        Task { @MainActor in
            do {
                try await database.writer.write { db in
                    try db.execute(
                        sql: "DELETE FROM saved_searches WHERE accountId = ? AND id = ?",
                        arguments: [saved.accountId, saved.id]
                    )
                }
                historyStore.removeIcon(for: saved.id)
                DarwinNotifier.shared.postDatabaseDidChange()
                await loadSavedSearches()
            } catch {
                actionErrorMessage = "Couldn't delete saved search: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Search Result Row

private struct SearchResultRowView: View {
    let item: HybridSearchItem
    let localHighlightTerms: [String]
    let isLoading: Bool

    private var email: EmailRecord { item.email }

    private var senderTitle: String {
        if let first = email.parsedFrom.first {
            return first.displayName
        }
        return "Unknown Sender"
    }

    private var subjectText: AttributedString {
        let fallback = email.subject.isEmpty ? "(No Subject)" : email.subject
        return SearchHighlightFormatter.attributedText(
            serverSnippet: item.highlightedSubject,
            fallbackText: fallback,
            localTerms: localHighlightTerms,
            baseFont: Typography.subject(isUnread: email.isUnread),
            baseColor: ThemePalette.textPrimary
        )
    }

    private var previewText: AttributedString {
        let rawServer = item.highlightedPreview.map(Self.normalizeWhitespace)
        let rawFallback = Self.normalizeWhitespace(
            email.preview.isEmpty ? (email.plainTextExtracted ?? "") : email.preview
        )
        return SearchHighlightFormatter.attributedText(
            serverSnippet: rawServer,
            fallbackText: rawFallback,
            localTerms: localHighlightTerms,
            baseFont: Typography.previewSnippet,
            baseColor: ThemePalette.textSecondary
        )
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var formattedTimestamp: String {
        let date = Date(timeIntervalSince1970: email.receivedAt)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            return Self.monthDayFormatter.string(from: date)
        }
        return Self.shortDateFormatter.string(from: date)
    }

    var body: some View {
        HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
            UnreadDotView(isUnread: email.isUnread)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS + 1) {
                HStack(alignment: .firstTextBaseline, spacing: DesignMetrics.spacingXS) {
                    Text(senderTitle)
                        .font(Typography.sender(isUnread: email.isUnread))
                        .foregroundStyle(ThemePalette.textPrimary)
                        .lineLimit(1)

                    if email.isPinned {
                        PinBadgeView(style: .iconOnly)
                    }

                    if email.hasAttachment {
                        Image(systemName: "paperclip")
                            .font(Typography.labelPill)
                            .foregroundStyle(ThemePalette.textTertiary)
                            .accessibilityLabel("Has attachment")
                    }

                    Spacer(minLength: DesignMetrics.spacingXS)

                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(ThemePalette.accent)
                            .accessibilityIdentifier("search.result.loading.\(item.email.id)")
                    } else if item.source == .remote {
                        Label("Server", systemImage: "cloud")
                            .font(Typography.labelPill)
                            .foregroundStyle(ThemePalette.accent)
                            .padding(.horizontal, DesignMetrics.spacingXS + 2)
                            .padding(.vertical, DesignMetrics.spacingXXS)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(ThemePalette.accentSubtle)
                            )
                    }

                    Text(formattedTimestamp)
                        .font(Typography.timestamp)
                        .foregroundStyle(ThemePalette.textTertiary)
                }

                Text(subjectText)
                    .lineLimit(1)

                if !previewText.characters.isEmpty {
                    Text(previewText)
                        .lineLimit(2)
                }
            }
        }
        .contentShape(Rectangle())
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let monthDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()
}
