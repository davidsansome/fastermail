import Observation
import Storage
import SwiftUI
import SyncEngine

/// What a search has found so far, kept with its account and query, so that the rows, their highlights, the count and
/// the badge are always of one search.
struct SearchResults: Equatable {
    enum Server: Equatable {
        /// Offline, or no engine yet.
        case notAsked
        case pending
        case answered
        /// The rows are the stored mail alone.
        case failed
    }

    enum Content: Equatable {
        case rows
        /// Nothing stored matches, and the server hasn't answered.
        case waiting
        case noMatches
        /// Nothing to show, but the stored mail couldn't be read, so there may be matches.
        case failed
    }

    let accountId: String
    let query: String
    let items: [HybridSearchItem]
    let server: Server
    /// The stored mail couldn't be read. The rows are the server's alone.
    let hasLocalFailed: Bool
    let highlightTerms: [String]

    init(accountId: String, query: String, items: [HybridSearchItem], server: Server, hasLocalFailed: Bool) {
        self.accountId = accountId
        self.query = query
        self.items = items
        self.server = server
        self.hasLocalFailed = hasLocalFailed
        highlightTerms = SearchHighlightFormatter.highlightTerms(from: query)
    }

    var content: Content {
        if !items.isEmpty { return .rows }
        if server == .pending { return .waiting }
        return hasLocalFailed ? .failed : .noMatches
    }

    var isLocalOnly: Bool {
        server == .notAsked || server == .failed
    }

    var countSummary: String {
        switch content {
        case .waiting: "Searching server…"
        case .noMatches: "No matches"
        case .failed: "Search failed"
        case .rows: items.count == 1 ? "1 match" : "\(items.count) matches"
        }
    }
}

/// Where a search looks.
struct SearchSource {
    let accountId: String?
    let local: @MainActor (_ query: String) async throws -> [HybridSearchItem]
    /// Adds the server's matches to those stored. Not there while the server can't be asked.
    var server: (@MainActor (_ query: String, _ local: [HybridSearchItem]) async throws -> HybridSearchSnapshot)?
}

/// Searches as the user types. The last results stay until the next query's stored matches replace them in one step.
@MainActor
@Observable
final class SearchModel {
    enum Shown: Equatable {
        /// Nothing to search for, or no account to search.
        case landing
        /// Nothing is known yet.
        case waiting
        case results(SearchResults)
    }

    /// `nil` until the first search has found something out, and while there is nothing to search for.
    private(set) var results: SearchResults?
    /// The search has taken long enough for a spinner, if there is nothing else to show. Once there, that stays
    /// from one letter to the next.
    private(set) var isSlow = false
    /// What replaces a message that nothing was found, should the server take long to answer.
    private var held: SearchResults?
    /// Tells the latest search from those before it.
    private var generation = 0
    private let serverDelay: Duration
    private let slowDelay: Duration

    /// - Parameter serverDelay: How long typing must pause before the server is asked.
    /// - Parameter slowDelay: Longer than that pause and the server's usual answer take together.
    init(serverDelay: Duration = .milliseconds(250), slowDelay: Duration = .seconds(1)) {
        self.serverDelay = serverDelay
        self.slowDelay = slowDelay
    }

    /// What to show for what is typed now, which the search may not have caught up with.
    func shown(for query: String, accountId: String?) -> Shown {
        guard let accountId, !SearchQueryParser.parse(query).isEmpty else { return .landing }
        guard let results, results.accountId == accountId else { return .waiting }
        return .results(results)
    }

    /// Also to be called when the server can be asked again, or no longer: it is asked if it hasn't answered yet.
    func search(for query: String, in source: SearchSource) async {
        // One canceled before it began may begin after the search that replaced it.
        guard !Task.isCancelled else { return }
        generation += 1
        let mine = generation
        held = nil
        guard let accountId = source.accountId, !SearchQueryParser.parse(query).isEmpty else {
            show(nil)
            return
        }
        if let results {
            if results.accountId != accountId {
                show(nil)
            } else if results.query == query, results.server == .answered,
                      // Searching again for the stored mail that couldn't be read would lose the server's rows.
                      !results.hasLocalFailed || (source.server == nil && !results.items.isEmpty) {
                return
            }
        }

        let slow = Task {
            try? await Task.sleep(for: slowDelay)
            guard mine == generation, !Task.isCancelled else { return }
            isSlow = true
            if let held {
                results = held
            }
        }
        defer { slow.cancel() }

        let local = try? await source.local(query)
        guard mine == generation, !Task.isCancelled else { return }
        func found(_ items: [HybridSearchItem], _ server: SearchResults.Server) -> SearchResults {
            SearchResults(
                accountId: accountId, query: query, items: items, server: server, hasLocalFailed: local == nil
            )
        }
        let stored = found(local ?? [], source.server == nil ? .notAsked : .pending)
        if stored.content == .waiting, let content = results?.content, content == .noMatches || content == .failed {
            // The message would vanish and come back at every letter.
            if isSlow {
                show(stored)
            } else {
                held = stored
            }
        } else {
            show(stored)
        }

        guard let askServer = source.server else { return }
        try? await Task.sleep(for: serverDelay)
        guard mine == generation, !Task.isCancelled else { return }
        let answer = try? await askServer(query, local ?? [])
        guard mine == generation, !Task.isCancelled else { return }
        let hasFailed = answer == nil || answer?.remoteError != nil
        withAnimation(.easeInOut(duration: 0.16)) {
            show(found(answer?.items ?? local ?? [], hasFailed ? .failed : .answered))
        }
    }

    private func show(_ new: SearchResults?) {
        results = new
        held = nil
        if new?.content != .waiting {
            isSlow = false
        }
    }
}
