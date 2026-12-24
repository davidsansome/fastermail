import Foundation
import Synchronization

extension SyncEngine {
    /// Stops the engine for good, for sign-out: whatever still holds it can't make it sync, send or
    /// download again. Returns once what it was doing has stopped.
    public func shutDown() async {
        isShutDown = true
        outbox.haltFlush()
        await client.shutDown()
        // Downloads on demand are not among what `stopListening` waits for.
        let bodies = bodyFetches.values.map(\.task)
        let attachments = inFlightAttachmentDownloads.values.map(\.task)
        bodies.forEach { $0.cancel() }
        attachments.forEach { $0.cancel() }
        await stopListening()
        for task in bodies { _ = await task.result }
        for task in attachments { _ = await task.result }
        await draftSync.stopAttachmentUploads()
        // A flush or a send started by someone else (a notification action, Compose) still has its
        // result to store; with its request cancelled, that is soon.
        await outbox.waitForFlush()
        await submissionManager.waitForSends()
    }

    /// Stops listening, syncing and downloading for the background, but first lets what the user did reach
    /// the server: sends and draft syncs under way finish, and the outbox sends whatever falls due within
    /// `budget`, a send held for undo included. Returns once none of that touches the database any more,
    /// or when the budget runs out. From that point, or from the return if sooner, no change is taken up and
    /// nothing is written unasked, until `resumeSending`. On returning to the foreground, cancel the calling
    /// task and then call that; `startListening`, which includes it, may be called at any time.
    /// - Returns: whether changes are still waiting to be sent.
    @discardableResult
    public func stopForBackground(within budget: Duration) async -> Bool {
        let started = ContinuousClock.now
        let deadline = started + budget
        // Not if already back in the foreground. The outbox keeps to the deadline by itself.
        guard !isShutDown, let resumption = outbox.resumeFlushing(until: deadline) else { return false }
        // An earlier call's drain is superseded by this one.
        let superseded = Array(backgroundDrains.values)
        superseded.forEach { $0.cancel() }
        // Everything is cancelled before the first suspension, so a later `startListening` stands.
        let syncing = cancelSyncing() + superseded
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        let work = Task {
            // The cancelled reads end while the changes go out.
            async let reads: Void = Self.wait(for: syncing)
            await self.drainOutbox(until: deadline)
            await reads
            // Nothing more can go out in time, but something may have been taken up since.
            if outbox.haltFlush(ifStill: resumption) {
                await outbox.waitForFlush()
                await submissionManager.waitForSends()
            }
            self.backgroundDrains[id] = nil
            finish.yield()
            finish.finish()
        }
        backgroundDrains[id] = work
        let timer = Task { [draftSync] in
            guard (try? await Task.sleep(until: deadline)) != nil else { return }
            work.cancel()
            await draftSync.cutOffPausedUploads()
            // Even out of time, the cancelled reads are given a moment to let go of the database.
            try? await Task.sleep(until: max(deadline, started + .seconds(1)))
            finish.finish()
        }
        for await _ in finished {}
        timer.cancel()
        // Also when the caller was cancelled. Requests already out run in tasks of their own.
        outbox.haltFlush(ifStill: resumption)
        work.cancel()
        let hasLeftovers = await draftSync.hasLeftoverAttachments()
        // None may write once the database is closed.
        await draftSync.cutOffPausedUploads()
        await draftSync.waitForUploadsToPause(until: .now + .seconds(1))
        return await outbox.hasUnsentChanges() || hasLeftovers
    }

    /// Lifts the halt that `stopForBackground` or `abandonForExpiry` put on sending. Call it on returning to
    /// the app and when new background work starts.
    public nonisolated func resumeSending() {
        outbox.resumeFlushing()
    }

    /// For when there is no time left: stops the outbox taking changes at once, then cancels listening,
    /// syncing, downloads and the retry timer in the task returned, unless it is cancelled or
    /// `resumeSending` comes first.
    public nonisolated func abandonForExpiry() -> Task<Void, Never> {
        let resumption = outbox.haltFlush()
        // The app may be suspended before the task runs, and resume sending before it does.
        eventStreamHeardAt.withLock { $0 = nil }
        return Task { await abandon(since: resumption) }
    }

    private func abandon(since resumption: Int) async {
        guard !Task.isCancelled, resumption == outbox.resumption else { return }
        _ = cancelSyncing()
        backgroundDrains.values.forEach { $0.cancel() }
        await draftSync.cutOffPausedUploads()
    }

    private static func wait(for tasks: [Task<Void, Never>]) async {
        for task in tasks {
            await task.value
        }
    }

    private func drainOutbox(until deadline: ContinuousClock.Instant) async {
        // Sends and draft syncs don't go through the outbox unless they fail, and nothing waits for them.
        async let others: Void = finishWorkOutsideOutbox(until: deadline)
        await sendDueChanges(until: deadline)
        await others
        // What failed there has been queued.
        await sendDueChanges(until: deadline)
    }

    private func finishWorkOutsideOutbox(until deadline: ContinuousClock.Instant) async {
        await draftSync.finishPendingSyncs(until: deadline)
        await submissionManager.waitForSends()
        await draftSync.waitForAttachmentUploads(until: deadline)
    }

    private func sendDueChanges(until deadline: ContinuousClock.Instant) async {
        while !Task.isCancelled, isNetworkAvailable, ContinuousClock.now < deadline {
            await flushApart()
            // It may have joined a flush already running.
            await outbox.waitForFlush()
            guard let wait = try? await outbox.delayUntilNextAttempt() else { return }
            // Something due already gets a gap, so that this can't spin.
            let pause = wait > 0 ? wait : configuration.outboxBaseRetryDelay
            guard ContinuousClock.now + .seconds(pause) < deadline,
                  (try? await Task.sleep(for: .seconds(pause))) != nil
            else { return }
        }
        await outbox.waitForFlush()
    }

    /// Cancels listening, syncing and downloads at once, and returns the tasks to wait for.
    func cancelSyncing() -> [Task<Void, Never>] {
        isListening = false
        let initial = initialSync?.task
        let sync = activeSync?.task
        var tasks = [liveSyncLoop, sseTask].compactMap { $0 }
        liveSyncLoop?.cancel()
        initial?.cancel()
        sync?.cancel()
        stopEventStream()
        tasks += cancelBackgroundFetches()
        if let initial {
            tasks.append(Task { _ = await initial.result })
        }
        if let sync {
            tasks.append(Task { _ = await sync.result })
        }
        return tasks
    }

    /// Cancels the work that runs on after a sync (older mail, thread completion, bodies, search indexing,
    /// outbox retries) and returns once it has finished with the database, so it can be suspended. What it hadn't got to
    /// stays queued, and the next `syncNow` starts it again. A change being sent is left to finish.
    public func stopBackgroundFetches() async {
        for task in cancelBackgroundFetches() {
            await task.value
        }
    }

    private func cancelBackgroundFetches() -> [Task<Void, Never>] {
        isStopped = true
        outboxLoop?.cancel()
        isOutboxLoopActive = false
        hasScheduledOutboxRetry = false
        olderMailTask?.cancel()
        olderMailToken = nil
        stopBodyBackfill()
        stopSearchIndexing()
        return [olderMailTask, bodyBackfillTask, outboxLoop, searchIndexingLoop].compactMap { $0 }
            + bodyFetches.values.map(\.task).filter(\.isCancelled).map { fetch in Task { _ = await fetch.result } }
    }
}
