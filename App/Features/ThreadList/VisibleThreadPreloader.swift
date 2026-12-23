import Foundation
import Storage
import SwiftUI
import SyncEngine

/// Makes the threads on screen in the list open instantly: downloads their missing bodies, then loads them
/// into `PreparedThreadCache` and renders them into `ThreadDocumentRenderCache` off the main thread.
@MainActor
final class VisibleThreadPreloader {
    private struct Request {
        let threadIds: [String]
        let environment: AppEnvironment
        let isDarkMode: Bool
        let isCompactWidth: Bool
    }

    private var pendingRequest: Request?
    private var throttleTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?

    /// Preloads `threadIds` at once if idle. While scrolling, starts at most every 150 ms with the latest rows.
    func update(threadIds: [String], environment: AppEnvironment, isDarkMode: Bool, isCompactWidth: Bool) {
        guard !threadIds.isEmpty else { return }
        pendingRequest = Request(
            threadIds: threadIds,
            environment: environment,
            isDarkMode: isDarkMode,
            isCompactWidth: isCompactWidth
        )
        guard throttleTask == nil else { return }
        startPendingRequest()
        throttleTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                guard pendingRequest != nil else {
                    throttleTask = nil
                    return
                }
                startPendingRequest()
            }
        }
    }

    func cancel() {
        pendingRequest = nil
        throttleTask?.cancel()
        throttleTask = nil
        loadTask?.cancel()
        loadTask = nil
    }

    private func startPendingRequest() {
        guard let request = pendingRequest else { return }
        pendingRequest = nil
        // The engine keeps downloads that the new rows still need, and cancels the others.
        loadTask?.cancel()
        loadTask = Task { await Self.load(request) }
    }

    private static func load(_ request: Request) async {
        let environment = request.environment
        // Render cached threads without waiting for downloads, then the ones that needed downloading.
        async let renderCached: Void = {
            // Skip rows that are only scrolling past.
            try? await Task.sleep(for: .milliseconds(200))
            await render(request)
        }()
        if !environment.isOffline, let engine = environment.syncEngine {
            await engine.prefetchBodiesForThreads(threadIds: request.threadIds)
        }
        await renderCached
        await render(request)
    }

    /// Renders each fully downloaded thread that isn't in the render cache yet.
    private static func render(_ request: Request) async {
        guard !Task.isCancelled, let accountId = request.environment.accountId else { return }
        let settings = ThreadRenderSettings(
            environment: request.environment,
            isDarkMode: request.isDarkMode,
            isCompactWidth: request.isCompactWidth
        )
        let reader = request.environment.database.reader

        for threadId in request.threadIds {
            guard !Task.isCancelled else { return }
            let prepared = await Task.detached(priority: .utility) {
                () -> (LoadedThread, (ThreadRenderState, ThreadRenderState.CacheKey)?)? in
                guard let (content, stamp) = try? await reader.read({ db in
                    (
                        try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db),
                        try ThreadStamp(accountId: accountId, threadId: threadId, in: db)
                    )
                }) else { return nil }
                let thread = LoadedThread(content, stamp: stamp)
                let state = ThreadRenderState.initial(
                    threadId: threadId, content: content, settings: settings, digests: thread.digests
                )
                return (thread, state.map { ($0, $0.cacheKey) })
            }.value
            // Signing out or switching account clears the caches; don't put this account's mail back.
            guard request.environment.accountId == accountId else { return }
            guard let (thread, render) = prepared else { continue }
            PreparedThreadCache.shared.store(thread, accountId: accountId, threadId: threadId)
            guard let (state, key) = render,
                  ThreadDocumentRenderCache.shared.document(for: AnyHashable(key)) == nil
            else { continue }
            guard !Task.isCancelled else { return }
            let document = await Task.detached(priority: .utility) {
                ThreadHTMLDocumentBuilder.render(state.renderInput())
            }.value
            // Signing out or switching account clears the cache; don't put this account's mail back.
            guard request.environment.accountId == accountId else { return }
            ThreadDocumentRenderCache.shared.store(document, for: AnyHashable(key))
        }
    }
}
