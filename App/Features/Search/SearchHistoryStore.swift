import Foundation
import Observation
import Storage

/// Persists recent search queries and SF Symbol icon choices for saved searches in App Group `UserDefaults`.
@Observable
@MainActor
final class SearchHistoryStore {
    /// Shared instance so SwiftUI parent re-initializations never re-read `UserDefaults` repeatedly.
    static let shared = SearchHistoryStore()

    private enum Keys {
        static let recentQueries = "search.recentQueries"
        static let savedSearchIcons = "savedSearch.icons"
    }

    private let defaults: UserDefaults
    private let maxRecentCount = 10

    private(set) var recentQueries: [String] = []
    private(set) var savedSearchIcons: [String: String] = [:]

    init(defaults: UserDefaults? = nil) {
        let resolved = defaults
            ?? UserDefaults(suiteName: StorageConstants.appGroupIdentifier)
            ?? .standard
        self.defaults = resolved
        self.recentQueries = resolved.stringArray(forKey: Keys.recentQueries) ?? []
        self.savedSearchIcons = resolved.dictionary(forKey: Keys.savedSearchIcons) as? [String: String] ?? [:]
    }

    func record(query rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var updated = recentQueries.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        updated.insert(trimmed, at: 0)
        if updated.count > maxRecentCount {
            updated = Array(updated.prefix(maxRecentCount))
        }
        recentQueries = updated
        defaults.set(updated, forKey: Keys.recentQueries)
    }

    func remove(query: String) {
        recentQueries.removeAll { $0 == query }
        defaults.set(recentQueries, forKey: Keys.recentQueries)
    }

    func clearRecent() {
        recentQueries = []
        defaults.removeObject(forKey: Keys.recentQueries)
    }

    /// Forgets the account's searches (sign-out).
    func removeAll() {
        clearRecent()
        savedSearchIcons = [:]
        defaults.removeObject(forKey: Keys.savedSearchIcons)
    }

    func icon(for savedSearchId: String) -> String {
        savedSearchIcons[savedSearchId] ?? "magnifyingglass"
    }

    func setIcon(_ symbolName: String, for savedSearchId: String) {
        savedSearchIcons[savedSearchId] = symbolName
        defaults.set(savedSearchIcons, forKey: Keys.savedSearchIcons)
    }

    func removeIcon(for savedSearchId: String) {
        savedSearchIcons.removeValue(forKey: savedSearchId)
        defaults.set(savedSearchIcons, forKey: Keys.savedSearchIcons)
    }
}
