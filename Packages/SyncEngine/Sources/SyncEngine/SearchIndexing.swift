import Foundation
import GRDB
import Storage
import Synchronization

extension SyncEngine {
    // MARK: - Search Indexing

    /// Starts the one loop that indexes mail for search, or has it look again. It looks after every write
    /// that may have left something to index, whoever made it.
    func startSearchIndexing() {
        searchIndexingWake?.yield()
        guard searchIndexingToken == nil else { return }
        let token = UUID()
        searchIndexingToken = token
        // Holds one wake-up, so that mail marked while a pass is finishing gets another.
        let (woken, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        searchIndexingWake = wake
        let previous = searchIndexingLoop
        searchIndexingLoop = Task.detached(priority: .utility) { [weak self, database, accountId, configuration] in
            await previous?.value
            guard !Task.isCancelled else { return }
            // Reported before `start` returns, if it can't start.
            let failed = Mutex(false)
            let observation = DatabaseRegionObservation(
                tracking: SQLRequest<Row>(sql: "SELECT needsFtsIndex FROM emails")
            ).start(
                in: database.writer,
                onError: { _ in failed.withLock { $0 = true } },
                onChange: { _ in wake.yield() }
            )
            defer { observation.cancel() }
            if failed.withLock({ $0 }) {
                // Lets the next sync start it again.
                await self?.searchIndexingFailed(token)
                return
            }
            wake.yield()
            // Rows that failed, left until the next loop so that they are not retried without end.
            var unindexable: Set<Int64> = []
            for await _ in woken {
                // A wake-up still buffered is delivered even after cancellation.
                guard !Task.isCancelled else { return }
                let waiters = await self?.takeSearchIndexWaiters(for: token) ?? []
                // What isn't one row's fault (the database closing, a full disk) is retried at the next wake.
                _ = try? await FTS5Indexer().indexAllPending(
                    accountId: accountId,
                    batchSize: configuration.ftsBatchSize,
                    now: configuration.now,
                    unindexable: &unindexable,
                    in: database.writer
                )
                waiters.forEach { $0.finish() }
            }
        }
    }

    func stopSearchIndexing() {
        searchIndexingLoop?.cancel()
        searchIndexingToken = nil
        searchIndexingWake = nil
        searchIndexWaiters.forEach { $0.finish() }
        searchIndexWaiters = []
    }

    private func searchIndexingFailed(_ token: UUID) {
        guard searchIndexingToken == token else { return }
        stopSearchIndexing()
    }

    /// Nothing for a loop that has been replaced, as the waiters are its successor's.
    private func takeSearchIndexWaiters(for token: UUID) -> [AsyncStream<Never>.Continuation] {
        guard searchIndexingToken == token else { return [] }
        defer { searchIndexWaiters = [] }
        return searchIndexWaiters
    }

    /// Returns once what is waiting to be indexed for search has been, or the caller is cancelled, or the
    /// engine's background work is stopped (used during `BGProcessingTask` maintenance). Does nothing on a
    /// stopped engine: a sync or `startListening` has to resume it first.
    public func indexAllPendingSearchEntries() async {
        guard !isStopped, !Task.isCancelled else { return }
        let (indexed, finish) = AsyncStream.makeStream(of: Never.self)
        searchIndexWaiters.append(finish)
        startSearchIndexing()
        for await _ in indexed {}
    }
}
