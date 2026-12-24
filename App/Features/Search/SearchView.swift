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
    @State private var search = SearchModel()
    @State private var attempt = 0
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

    private var shown: SearchModel.Shown {
        search.shown(for: trimmedQuery, accountId: environment.accountId)
    }

    private var results: SearchResults? {
        if case .results(let results) = shown { results } else { nil }
    }

    private var canAskServer: Bool {
        !environment.isOffline && environment.syncEngine != nil
    }

    private var isOfflineLocalMode: Bool {
        results?.isLocalOnly ?? !canAskServer
    }

    private var isRemotePending: Bool {
        results?.server == .pending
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
            .task(id: environment.accountId) {
                await followSavedSearches()
            }
            .task(id: SearchRequest(
                query: trimmedQuery, accountId: environment.accountId, canAskServer: canAskServer, attempt: attempt
            )) {
                await search.search(for: trimmedQuery, in: searchSource)
            }
            .onAppear {
                Task { @MainActor in
                    isSearchFieldFocused = true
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

                if let results {
                    Text(results.countSummary)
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
            if isRemotePending {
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
        if results?.hasLocalFailed == true {
            return "Server Only"
        }
        return "Local + Server"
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
        switch shown {
        case .landing:
            landingContent
        case .waiting:
            waitingState
        case .results(let results):
            switch results.content {
            case .rows:
                resultsList(results)
            case .waiting:
                waitingState
            case .noMatches:
                EmptyMailboxView.noSearchResults(
                    query: results.query,
                    accessibilityIdentifier: "search.emptyResults"
                ) {
                    query = ""
                    isSearchFieldFocused = true
                }
            case .failed:
                EmptyMailboxView(
                    systemImage: "exclamationmark.triangle",
                    title: "Search failed",
                    message: "The mail on this device couldn’t be searched.",
                    actionTitle: "Try Again",
                    accessibilityIdentifier: "search.failed"
                ) {
                    attempt += 1
                }
            }
        }
    }

    private var waitingState: some View {
        VStack(spacing: DesignMetrics.spacingMD) {
            if search.isSlow {
                ProgressView()
                    .controlSize(.regular)
                    .tint(ThemePalette.accent)
                Text(isRemotePending ? "Searching mail on server…" : "Searching…")
                    .font(Typography.previewSnippet)
                    .foregroundStyle(ThemePalette.textSecondary)
            }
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

    private func resultsList(_ results: SearchResults) -> some View {
        ScrollViewReader { proxy in
            List {
                if results.hasLocalFailed {
                    Label(
                        "The mail on this device couldn’t be searched. These are the server’s matches.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(Typography.previewSnippet)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .listRowBackground(ThemePalette.backgroundPrimary)
                    .accessibilityIdentifier("search.localFailure")
                }

                ForEach(results.items) { item in
                    Button {
                        selectResult(item)
                    } label: {
                        SearchResultRowView(
                            item: item,
                            localHighlightTerms: results.highlightTerms,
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

                if results.server == .pending {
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
            // The list outlives a query, and the next one's results are read from the top.
            .onChange(of: results.query) {
                if let first = results.items.first {
                    proxy.scrollTo(first.id, anchor: .top)
                }
            }
        }
    }

    // MARK: - Search Execution & Persistence

    private var searchSource: SearchSource {
        let accountId = environment.accountId
        let reader = environment.database.reader
        let limit = 50
        var source = SearchSource(accountId: accountId) { query in
            guard let accountId else { return [] }
            return try await reader.read { db in
                try HybridSearchCoordinator.localPass(
                    accountId: accountId, query: query, serverItems: [], storedIds: [], limit: limit, in: db
                ).items
            }
        }
        if canAskServer, let coordinator = environment.syncEngine?.searchCoordinator {
            source.server = { query, local in
                try await coordinator.searchHybrid(query: query, local: local, limit: limit)
            }
        }
        return source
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

    private func followSavedSearches() async {
        guard let accountId = environment.accountId else {
            savedSearches = []
            return
        }
        await follow(environment.database.reader) { db in
            try SavedSearchRecord.fetchAll(
                db,
                sql: "SELECT * FROM saved_searches WHERE accountId = ? ORDER BY sortOrder ASC, createdAt DESC",
                arguments: [accountId]
            )
        } onChange: { fetched in
            savedSearches = fetched
        }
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
            } catch {
                actionErrorMessage = "Couldn't delete saved search: \(error.localizedDescription)"
            }
        }
    }
}

/// A search starts over when one of these changes.
private struct SearchRequest: Equatable {
    let query: String
    let accountId: String?
    let canAskServer: Bool
    /// Counts the times the user asked to try again.
    let attempt: Int
}

// MARK: - Search Result Row

private struct SearchResultRowView: View {
    let item: HybridSearchItem
    let localHighlightTerms: [String]
    let isLoading: Bool

    private var email: SearchResultEmail { item.email }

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
            email.preview.isEmpty ? (email.textStart ?? "") : email.preview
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
