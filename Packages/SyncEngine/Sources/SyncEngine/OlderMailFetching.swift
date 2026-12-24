import Foundation

extension SyncEngine {
    // MARK: - Older Mail

    /// Checks mail a resync didn't fetch, then fetches the older mail that should be on the phone, then the
    /// rest of stored threads, and on the way clears out what is no longer needed. In its own task, so that
    /// neither the first screen nor new mail waits for old mail.
    func scheduleOlderMailFetch() {
        guard !isStopped else { return }
        isOlderMailFetchRequested = true
        guard olderMailToken == nil else { return }
        let token = UUID()
        olderMailToken = token
        let previous = olderMailTask
        olderMailTask = Task(priority: .utility) { [weak self, deltaSync] in
            await previous?.value
            while await self?.takeOlderMailRequest(token: token) == true {
                // A failure is retried after the next sync.
                // Most urgent first: mail on show that a resync didn't fetch, older mail the phone should
                // have, and threads that changed. Then, when there is power and data to spare, the rest of
                // what the resync didn't fetch, and the sweep of stored threads.
                let maySpare: @Sendable () async -> Bool = { [weak self] in await self?.waitToSweepThreads() ?? false }
                try? await deltaSync.refreshStaleEmails { false }
                try? await deltaSync.fetchOlderEmailsIfNeeded()
                try? await deltaSync.completePendingThreads { false }
                try? await deltaSync.removeLeftovers()
                try? await deltaSync.refreshStaleEmails(mayCheckRest: maySpare)
                try? await deltaSync.completePendingThreads(maySweep: maySpare)
            }
        }
    }

    /// Whether to do a pass; a sync that finished during the last one asks for another.
    private func takeOlderMailRequest(token: UUID) -> Bool {
        // A cancelled task must not take the request, or the place, of its successor.
        guard !Task.isCancelled, olderMailToken == token else { return false }
        guard isOlderMailFetchRequested else {
            olderMailToken = nil
            return false
        }
        isOlderMailFetchRequested = false
        return true
    }

    /// Work on old mail (checking it after a resync, the sweep of threads) gives way to what the user is
    /// looking at, and stops as body backfill does in Low Power and Low Data Mode.
    private func waitToSweepThreads() async -> Bool {
        while higherPriorityBodyFetchCount > 0 {
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return false }
        }
        return !currentPrefetchEnvironment().shouldSkipPrefetch
    }

    func waitForOlderMail() async {
        await olderMailTask?.value
    }
}
