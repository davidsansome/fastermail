import Foundation
import GRDB
import Storage
import SyncEngine

/// Makes the threads on screen in the list open instantly: downloads their missing bodies, then loads them
/// into `PreparedThreadCache` and renders them into `ThreadDocumentRenderCache` off the main thread.
///
/// Works in rounds. A round starts once the rows have been still for a moment, checks the stamps of all
/// threads in view in one read, and loads and renders only those that aren't ready as they are now.
@MainActor
final class VisibleThreadPreloader {
    typealias Download = @MainActor (AppEnvironment, _ threadIds: [String]) async -> Set<String>
    typealias Render = @Sendable (ThreadDocumentRenderInput) -> RenderedThreadDocument

    private struct Request {
        let accountId: String
        let threadIds: [String]
        let environment: AppEnvironment
        var isDarkMode: Bool
        var isCompactWidth: Bool
    }

    /// What was last done for a thread in view. The caches may have dropped it since to make room, and
    /// doing it again would only push out another thread in view, round after round.
    private struct Prepared {
        /// `nil` if nothing is stored of the thread.
        let stamp: ThreadStamp?
        /// `nil` if a body is missing.
        let documentKey: ThreadRenderState.CacheKey?
    }

    /// How long the rows must have been still. Also skips those that are only scrolling past.
    private static let stillness: Duration = .milliseconds(200)
    /// Rows that never stop changing, as in a long sync, don't keep a thread in view waiting longer.
    private static let longestWait: Duration = .seconds(1)
    /// While scrolling, bodies are asked for at most this often.
    private static let downloadInterval: Duration = .milliseconds(150)

    private let cache: PreparedThreadCache
    private let documents: ThreadDocumentRenderCache
    private let download: Download
    private let renderDocument: Render
    private let settingsCache = ThreadRenderSettingsCache()

    private var request: Request?
    private var lastUpdate = ContinuousClock.now
    private var inViewSince: [String: ContinuousClock.Instant] = [:]
    private var prepared: [String: Prepared] = [:]
    /// What `prepared` was made with: the settings, and the cache's `clearings`.
    private var preparedSettings: ThreadRenderState.CacheKey?
    private var preparedClearings = 0
    private var isRoundDue = false
    private var worker: Task<Void, Never>?
    /// Rounds in a row that couldn't read the database, since one was last asked for.
    private var failures = 0
    private var isWaitingToRetry = false

    /// Threads found to have all their bodies.
    private var complete: Set<String> = []
    /// Threads whose bodies were asked for since the last update.
    private var asked: Set<String> = []
    private var lastAsked: ContinuousClock.Instant?
    private var downloads: Task<Void, Never>?

    init(
        cache: PreparedThreadCache = .shared,
        documents: ThreadDocumentRenderCache = .shared,
        download: @escaping Download = { environment, threadIds in
            await environment.syncEngine?.prefetchBodiesForThreads(threadIds: threadIds) ?? []
        },
        render: @escaping Render = ThreadHTMLDocumentBuilder.render
    ) {
        self.cache = cache
        self.documents = documents
        self.download = download
        renderDocument = render
    }

    /// `threadIds` are in view, or about to be, and may have changed. Work under way for others stops.
    func update(threadIds: [String], environment: AppEnvironment, isDarkMode: Bool, isCompactWidth: Bool) {
        guard !threadIds.isEmpty else { return }
        if request?.accountId != environment.accountId {
            cancel()
        }
        guard let accountId = environment.accountId else { return }
        request = Request(
            accountId: accountId,
            threadIds: threadIds,
            environment: environment,
            isDarkMode: isDarkMode,
            isCompactWidth: isCompactWidth
        )
        let now = ContinuousClock.now
        lastUpdate = now
        let since = inViewSince
        inViewSince = Dictionary(threadIds.map { ($0, since[$0] ?? now) }, uniquingKeysWith: { first, _ in first })
        prepared = prepared.filter { inViewSince[$0.key] != nil }

        // Otherwise the next round asks, as it does for a thread that has become incomplete.
        asked = []
        if lastAsked.map({ now - $0 >= Self.downloadInterval }) ?? true {
            askForBodies()
        }
        requestRound()
    }

    /// For a setting that threads are rendered with having changed, or the app having become active: the
    /// rows are the same, but may have to be rendered otherwise, or couldn't be read before.
    func refresh(isDarkMode: Bool, isCompactWidth: Bool) {
        guard request != nil else { return }
        request?.isDarkMode = isDarkMode
        request?.isCompactWidth = isCompactWidth
        lastUpdate = .now
        settingsCache.retryIfProxyUnavailable()
        requestRound()
    }

    func cancel() {
        request = nil
        inViewSince = [:]
        prepared = [:]
        isRoundDue = false
        isWaitingToRetry = false
        worker?.cancel()
        worker = nil
        complete = []
        asked = []
        lastAsked = nil
        downloads?.cancel()
        downloads = nil
    }

    // MARK: - Bodies

    /// Asks for the bodies of the threads in view not known to have them all.
    private func askForBodies() {
        guard let request, !request.environment.isOffline else { return }
        let threadIds = request.threadIds.filter { !complete.contains($0) }
        guard !asked.isSuperset(of: threadIds) else { return }
        asked = Set(threadIds)
        lastAsked = .now
        // The engine keeps downloads that these rows still need, and cancels the others.
        downloads?.cancel()
        downloads = Task { [weak self, download] in
            let completed = await download(request.environment, threadIds)
            guard !Task.isCancelled, let self else { return }
            for threadId in completed.subtracting(complete) {
                prepared[threadId] = nil
            }
            complete.formUnion(completed)
            requestRound()
        }
    }

    // MARK: - Rounds

    private func requestRound() {
        isRoundDue = true
        failures = 0
        if isWaitingToRetry {
            isWaitingToRetry = false
            worker?.cancel()
            worker = nil
        }
        guard worker == nil else { return }
        worker = Task(priority: .utility) { [weak self] in
            while let wait = await self?.work() {
                try? await Task.sleep(for: wait)
            }
        }
    }

    /// Does what is due. Returns how long to wait before the next call, or `nil` when there is nothing left to do.
    private func work() async -> Duration? {
        guard !Task.isCancelled else { return nil }
        isWaitingToRetry = false
        guard isRoundDue, let request else {
            worker = nil
            return nil
        }
        let now = ContinuousClock.now
        let untilStill = lastUpdate + Self.stillness - now
        let threadIds: [String]
        if untilStill <= .zero {
            isRoundDue = false
            threadIds = request.threadIds
        } else {
            let waits = request.threadIds.filter { prepared[$0] == nil }
                .map { (id: $0, left: (inViewSince[$0] ?? now) + Self.longestWait - now) }
            threadIds = waits.filter { $0.left <= .zero }.map(\.id)
            if threadIds.isEmpty {
                return min(untilStill, waits.map(\.left).min() ?? untilStill)
            }
        }
        let succeeded = await prepare(threadIds, for: request)
        guard !Task.isCancelled else { return nil }
        guard !succeeded else {
            failures = 0
            return .zero
        }
        // The database is closed while the app is in the background, say. A round asked for meanwhile has
        // started the count again, so it is never the one given up on.
        guard failures < ThreadLoader.retryDelays.count else {
            isRoundDue = false
            return .zero
        }
        let delay = ThreadLoader.retryDelays[failures]
        failures += 1
        isRoundDue = true
        isWaitingToRetry = true
        return delay
    }

    /// Loads and renders those of `threadIds` that aren't ready. Returns whether the database could be read.
    private func prepare(_ threadIds: [String], for request: Request) async -> Bool {
        let environment = request.environment
        let accountId = request.accountId
        let reader = environment.database.reader
        // Signing out or switching account clears the caches; nothing of this account's may be put back.
        guard environment.accountId == accountId else { return true }

        let settings = settingsCache.settings(
            environment: environment, isDarkMode: request.isDarkMode, isCompactWidth: request.isCompactWidth
        )
        // The key of an empty thread has every setting in it.
        let settingsKey = ThreadRenderState(
            settings: settings, threadId: nil, emails: [], mailboxes: [], expandedIds: []
        ).cacheKey
        if preparedSettings != settingsKey || preparedClearings != cache.clearings {
            preparedSettings = settingsKey
            preparedClearings = cache.clearings
            prepared = [:]
        }

        guard let stamps = try? await Self.stamps(accountId: accountId, threadIds: threadIds, reader: reader)
        else { return false }
        guard !Task.isCancelled, environment.accountId == accountId else { return true }
        for threadId in threadIds {
            if let stamp = stamps[threadId], stamp.emails.allSatisfy(\.bodyFetched) {
                complete.insert(threadId)
            } else {
                complete.remove(threadId)
            }
        }
        askForBodies()

        for threadId in threadIds where isInView(threadId) {
            let last = prepared[threadId]
            guard let stamp = stamps[threadId] else {
                prepared[threadId] = Prepared(stamp: nil, documentKey: nil)
                continue
            }
            let thread: LoadedThread
            if let held = cache.held(accountId: accountId, threadId: threadId, stamp: stamp) {
                thread = held
            } else if last?.stamp == stamp {
                continue
            } else {
                guard let loaded = try? await ThreadLoader.read(
                    accountId: accountId, threadId: threadId, reader: reader
                ) else { return false }
                guard environment.accountId == accountId else { return true }
                cache.store(loaded, accountId: accountId, threadId: threadId)
                thread = loaded
            }

            // The very key that opening the thread looks up, so whatever changes that is noticed here.
            let render = await Self.renderState(of: thread, threadId: threadId, settings: settings)
            guard !Task.isCancelled else { return true }
            guard isInView(threadId) else { continue }
            if let (state, key) = render, key != last?.documentKey, documents.document(for: AnyHashable(key)) == nil {
                let document = await Self.document(for: state, render: renderDocument)
                guard environment.accountId == accountId else { return true }
                // Even if cancelled, as by a tap on this very thread.
                documents.store(document, for: AnyHashable(key))
                guard !Task.isCancelled else { return true }
            }
            if isInView(threadId) {
                prepared[threadId] = Prepared(stamp: thread.stamp, documentKey: render?.key)
            }
        }
        return true
    }

    private func isInView(_ threadId: String) -> Bool {
        inViewSince[threadId] != nil
    }

    @concurrent
    private nonisolated static func stamps(
        accountId: String, threadIds: [String], reader: any DatabaseReader
    ) async throws -> [String: ThreadStamp] {
        try await reader.read { db in
            try ThreadStamp.fetchAll(accountId: accountId, threadIds: threadIds, in: db)
        }
    }

    /// `nil` if a body is missing.
    @concurrent
    private nonisolated static func renderState(
        of thread: LoadedThread, threadId: String, settings: ThreadRenderSettings
    ) async -> (state: ThreadRenderState, key: ThreadRenderState.CacheKey)? {
        ThreadRenderState.initial(
            threadId: threadId, content: thread.content, settings: settings, digests: thread.digests
        ).map { ($0, $0.cacheKey) }
    }

    @concurrent
    private nonisolated static func document(
        for state: ThreadRenderState, render: Render
    ) async -> RenderedThreadDocument {
        render(state.renderInput())
    }
}
