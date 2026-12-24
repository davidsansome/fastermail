import Foundation
import GRDB
import Storage

extension SyncEngine {
    // MARK: - Body Backfill

    /// Downloads every missing body in the rolling window: Inbox newest first, then everything else newest
    /// first, skipping Trash and Spam. Cellular is limited to recent Inbox mail, and Low Power / Low Data Mode
    /// stops it. Progress is saved after each batch of 20, so an interrupted run continues where it left off.
    ///
    /// Concurrent callers share one run, which looks again for those who joined it, and is cancelled once all
    /// of them have been. Returns early if a more urgent fetch pauses it; it then resumes by itself, unless
    /// everyone who wanted it had a limit. Does nothing on a stopped engine: a sync has to resume it first.
    /// - Parameter maxDuration: Stops starting new batches after this long.
    public func backfillBodies(maxDuration: Duration? = nil) async {
        let deadline = maxDuration.map { ContinuousClock.now + $0 }
        guard let backfill = requestBodyBackfill(isLimited: deadline != nil) else { return }
        let caller = UUID()
        let (ended, end) = AsyncStream.makeStream(of: Never.self)
        backfill.callers[caller] = (deadline, end)
        // Ends with the run, at the first batch after the deadline, or when the caller is cancelled.
        for await _ in ended {}
        backfill.callers[caller] = nil
        if backfill.callers.isEmpty, !backfill.isScheduled, activeBodyBackfill === backfill {
            endBodyBackfill()
            cancelBodyFetches { $1.priority == .backfill }
        }
    }

    /// Returns once the backfill that a sync scheduled is over, for tests.
    func waitForScheduledBackfill() async {
        await scheduledBodyBackfillTask?.value
        await bodyBackfillTask?.value
    }

    /// The backfill in progress, starting one if there is none. `nil` if it has to wait, or may not start: the
    /// engine may have been stopped, or the caller cancelled, on the way here.
    private func requestBodyBackfill(isLimited: Bool) -> BodyBackfill? {
        guard !isStopped, !isShutDown, !Task.isCancelled else { return nil }
        guard higherPriorityBodyFetchCount == 0 else {
            if !isLimited {
                isBodyBackfillPaused = true
            }
            return nil
        }
        isBodyBackfillPaused = false
        if let running = activeBodyBackfill {
            running.isRequestedAgain = true
            return running
        }
        let backfill = BodyBackfill()
        let id = backfill.id
        let previous = bodyBackfillTask
        bodyBackfillTask = Task(priority: .utility) { [weak self] in
            await previous?.value
            await self?.runBodyBackfill(id: id)
            return
        }
        activeBodyBackfill = backfill
        return backfill
    }

    func scheduleBodyBackfill() {
        guard !isStopped else { return }
        scheduledBodyBackfillTask?.cancel()
        scheduledBodyBackfillTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            await self?.startScheduledBodyBackfill()
        }
    }

    private func startScheduledBodyBackfill() {
        requestBodyBackfill(isLimited: false)?.isScheduled = true
    }

    func pauseBodyBackfill() {
        guard let backfill = activeBodyBackfill else { return }
        // Nobody with a limit wants it beyond that.
        if backfill.isScheduled || backfill.callers.values.contains(where: { $0.deadline == nil }) {
            isBodyBackfillPaused = true
        }
        endBodyBackfill()
    }

    func stopBodyBackfill() {
        scheduledBodyBackfillTask?.cancel()
        scheduledBodyBackfillTask = nil
        endBodyBackfill()
        isBodyBackfillPaused = false
        cancelAbandonedBodyFetches()
    }

    /// Lets everyone waiting for the backfill go, and makes room for another.
    private func endBodyBackfill() {
        guard let backfill = activeBodyBackfill else { return }
        activeBodyBackfill = nil
        bodyBackfillTask?.cancel()
        backfill.callers.values.forEach { $0.end.finish() }
    }

    /// What may be backfilled right now, or `nil` for nothing.
    private func currentBackfillScope() -> BodyCacheQueries.BackfillScope? {
        let environment = currentPrefetchEnvironment()
        guard !environment.shouldSkipPrefetch else { return nil }
        let window = environment.isExpensive
            ? min(configuration.rollingWindowSeconds, Self.cellularBackfillWindowSeconds)
            : configuration.rollingWindowSeconds
        return BodyCacheQueries.BackfillScope(
            receivedAfter: configuration.now().addingTimeInterval(-window).timeIntervalSince1970,
            inboxOnly: environment.isExpensive,
            maxBodyBytes: prefetchMaxBodyBytes
        )
    }

    private static let cellularBackfillWindowSeconds: TimeInterval = 14 * 24 * 60 * 60

    private func runBodyBackfill(id: UUID) async {
        guard let backfill = activeBodyBackfill, backfill.id == id else { return }
        defer {
            if activeBodyBackfill === backfill {
                endBodyBackfill()
            }
        }
        // Emails that didn't end up cached this time (deleted on the server, or failed). Retried when next asked for.
        var skippedIds = Set<String>()
        var consecutiveFailures = 0

        while !Task.isCancelled {
            for (caller, wait) in backfill.callers where wait.deadline.map({ $0 <= .now }) ?? false {
                wait.end.finish()
                backfill.callers[caller] = nil
            }
            guard backfill.isScheduled || !backfill.callers.isEmpty else { return }
            // Checked before every batch, so leaving Wi-Fi or entering Low Power Mode takes effect at once.
            guard let scope = currentBackfillScope() else { return }
            let excludedIds = skippedIds
            let batch = consecutiveFailures >= 2 ? [] : (try? await database.reader.read { db in
                try BodyCacheQueries.nextBackfillBatch(
                    accountId: accountId,
                    scope: scope,
                    excluding: excludedIds,
                    limit: 20,
                    in: db
                )
            }) ?? []
            guard !Task.isCancelled else { return }
            if batch.isEmpty {
                // Nothing may be awaited between this and the end.
                guard backfill.isRequestedAgain else { return }
                backfill.isRequestedAgain = false
                skippedIds = []
                consecutiveFailures = 0
                continue
            }

            do {
                _ = try await fetchEmailBodiesInternal(
                    emailIds: batch,
                    maxBodyValueBytes: scope.maxBodyBytes,
                    priority: .backfill
                )
                consecutiveFailures = 0
            } catch {
                consecutiveFailures += 1
            }
            guard !Task.isCancelled else { return }
            let stillUncached = try? await database.reader.read { db in
                try BodyCacheQueries.uncachedIds(accountId: accountId, among: batch, in: db)
            }
            skippedIds.formUnion(stillUncached ?? Set(batch))
        }
    }

    /// Drops cached bodies of mail that left the rolling window and was downloaded over 30 days ago.
    /// Such mail is downloaded again when it is next scrolled to or opened.
    public func evictOldBodies() async {
        guard !isShutDown else { return }
        let now = configuration.now()
        let receivedBefore = now.addingTimeInterval(-configuration.rollingWindowSeconds).timeIntervalSince1970
        let fetchedBefore = now.addingTimeInterval(-30 * 24 * 60 * 60).timeIntervalSince1970
        _ = try? await database.writer.write { db in
            try BodyCacheQueries.evictBodies(
                accountId: accountId,
                receivedBefore: receivedBefore,
                fetchedBefore: fetchedBefore,
                in: db
            )
        }
    }

    func currentPrefetchEnvironment() -> PrefetchEnvironmentSnapshot {
        prefetchEnvironmentOverride ?? networkMonitor.currentSnapshot()
    }

    func setPrefetchEnvironmentOverride(_ override: PrefetchEnvironmentSnapshot?) {
        prefetchEnvironmentOverride = override
    }
}
