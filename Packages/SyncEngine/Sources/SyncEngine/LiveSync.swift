import Foundation
import GRDB
import JMAPClient
import Synchronization

extension SyncEngine {
    // MARK: - Keeping Synced & Listening

    /// Keeps the mail synced and listens for changes until `stopListening`: syncs now, opens the JMAP
    /// `EventSource`, syncs on every (re)connection and advertised change, and retries what fails with
    /// backoff. Only a rejected token ends the retries. Call it again on returning to the app: that catches up
    /// at once if a sync failed or the stream may have missed something, and otherwise asks for nothing.
    public func startListening() {
        guard !isShutDown else { return }
        resumeSending()
        isStopped = false
        // Here as well as on a sync, which there is none of while offline.
        startSearchIndexing()
        Task { [draftSync] in
            await draftSync.rearmTimers()
            await draftSync.tendAttachments()
        }
        if isListening {
            if syncFailures > 0 || isEventStreamConnected == false || isEventStreamSilent {
                catchUpAndListen()
            }
            return
        }
        isListening = true
        catchUpAndListen()
        let previous = liveSyncLoop
        liveSyncLoop = Task { [weak self] in
            await previous?.value
            while !Task.isCancelled {
                guard let (woken, timer) = await self?.syncWhileDue() else { return }
                // Ends when the timer fires, something changes, or the loop is cancelled.
                for await _ in woken {}
                timer?.cancel()
            }
        }
    }

    /// Stops listening, syncing and any background downloads, and returns once all of them have finished
    /// with the database. A running sync is cancelled; each page of it is stored whole or not at all.
    /// A change being sent by it is cut off and reconciled later: use `stopForBackground` to let it finish.
    public func stopListening() async {
        let syncing = cancelSyncing()
        let drains = Array(backgroundDrains.values)
        drains.forEach { $0.cancel() }
        let flushes = Array(ownFlushes.values)
        flushes.forEach { $0.cancel() }
        await draftSync.cancelAllPendingTimers()
        for task in syncing + drains + flushes {
            await task.value
        }
    }

    /// Syncs at once, and replaces the event stream so that nothing waits out an old backoff.
    func catchUpAndListen() {
        syncFailures = 0
        nextSyncAt = nil
        isSyncOwed = true
        stopEventStream()
        startEventStream()
        liveSyncWake?.finish()
    }

    /// Syncs while one is owed, then says what to wait for before looking again.
    private func syncWhileDue() async -> (AsyncStream<Never>, Task<Void, Never>?)? {
        var isOwed: Bool { isNetworkAvailable && isSyncOwed }
        while !Task.isCancelled, isOwed, nextSyncAt.map({ $0 <= .now }) ?? true {
            let failuresBefore = syncFailures
            do {
                _ = try await bootstrap(quietly: true)
            } catch is CancellationError {
                // Someone else's cancellation; the sync is still owed.
                await Task.yield()
            } catch {
                // Not every error gets as far as a sync that records it.
                if syncFailures == failuresBefore, !Task.isCancelled {
                    syncDidFail(error)
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        let (woken, wake) = AsyncStream.makeStream(of: Never.self)
        liveSyncWake = wake
        let timer = (isOwed ? nextSyncAt : nil).map { due in
            Task {
                try? await Task.sleep(until: due)
                wake.finish()
            }
        }
        return (woken, timer)
    }

    /// Whether a ping is overdue, so that the connection may have died without a word, e.g. while the app was
    /// suspended. Left alone, that is noticed only at `JMAPEventSource.silenceTimeout`.
    private var isEventStreamSilent: Bool {
        guard eventStreamToken != nil else { return false }
        guard let heardAt = eventStreamHeardAt.withLock({ $0 }) else { return true }
        return .now - heardAt > .seconds(Double(configuration.livePingSeconds) * 1.25)
    }

    var restingStatus: SyncStatus {
        isEventStreamConnected == true ? .listening : .idle
    }

    var isShowingFailure: Bool {
        if case .failed = status { return true }
        return false
    }

    func syncDidSucceed(quietly: Bool) {
        // A stream that is backing off is tried again after a recovery, or a sync someone asked for.
        // Not after the syncs its own connections ask for, which would undo its backoff.
        let isWorthReconnecting = isEventStreamConnected == false && (!quietly || syncFailures > 0)
        syncFailures = 0
        nextSyncAt = nil
        Task { [draftSync] in await draftSync.tendAttachments() }
        if isListening, eventStreamToken == nil || isWorthReconnecting {
            stopEventStream()
            startEventStream()
        }
        liveSyncWake?.finish()
    }

    func syncDidFail(_ error: Error) {
        // Stopping is not a failure.
        guard !Task.isCancelled else {
            isSyncOwed = true
            if case .failed = status {} else { updateStatus(restingStatus) }
            // The live loop may have looked while this sync seemed to cover what was owed.
            liveSyncWake?.finish()
            return
        }
        // Nor is running into the database closing for the background.
        guard !Self.isDatabaseClosed(error) else {
            isSyncOwed = true
            nextSyncAt = .now + .seconds(configuration.liveRetryPolicy.delay(forAttempt: 1))
            if case .failed = status {} else { updateStatus(restingStatus) }
            liveSyncWake?.finish()
            return
        }
        syncFailures += 1
        var delay = configuration.liveRetryPolicy.delay(forAttempt: syncFailures)
        if case JMAPError.rateLimited(let retryAfter?) = error {
            delay = max(delay, retryAfter)
        }
        nextSyncAt = .now + .seconds(delay)
        isSyncOwed = true
        if Self.isUnauthorized(error) {
            // A rejected token is not tried again until the next start, reconnect or successful sync.
            isSyncOwed = false
            stopEventStream()
        }
        updateStatus(.failed(error.localizedDescription))
        liveSyncWake?.finish()
    }

    /// Fetches the identities now, for a sender that isn't among those stored.
    public nonisolated func refreshIdentities() async throws {
        try await SenderIdentity.refresh(
            accountId: accountId, client: client, database: database, now: configuration.now()
        )
    }

    /// What a suspended database answers a write with.
    static func isDatabaseClosed(_ error: Error) -> Bool {
        guard let code = (error as? DatabaseError)?.resultCode else { return false }
        return code == .SQLITE_ABORT || code == .SQLITE_INTERRUPT
    }

    private static func isUnauthorized(_ error: Error) -> Bool {
        switch error {
        case JMAPError.unauthorized, SyncEngineError.jmapError(.unauthorized):
            return true
        default:
            return false
        }
    }

    private func startEventStream() {
        guard isListening, isNetworkAvailable else { return }
        let token = UUID()
        eventStreamToken = token
        eventStreamHeardAt.withLock { $0 = .now }
        let previous = sseTask
        let policy = configuration.liveRetryPolicy
        let pingInterval = configuration.livePingSeconds
        sseTask = Task { [weak self, client] in
            await previous?.value
            var failures = 0
            // `stateChanges` reconnects by itself; this opens a new one if it gives up.
            while !Task.isCancelled {
                do {
                    let eventSource = try await client.eventSource(
                        types: ["Mailbox", "Thread", "Email", "EmailSubmission", "Identity"],
                        pingInterval: pingInterval,
                        reconnectPolicy: policy
                    )
                    let changes = eventSource.stateChanges(
                        onConnectionChange: { [weak self] isConnected in
                            await self?.eventStreamConnectionChanged(isConnected, token: token)
                        },
                        onActivity: { [weak self] in self?.eventStreamHeardAt.withLock { if $0 != nil { $0 = .now } } }
                    )
                    for try await stateChange in changes {
                        guard !Task.isCancelled else { return }
                        await self?.handleStateChange(stateChange)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.eventStreamFailed(error, token: token)
                }
                failures += 1
                guard (try? await Task.sleep(for: .seconds(policy.delay(forAttempt: failures)))) != nil else { return }
            }
        }
    }

    func stopEventStream() {
        sseTask?.cancel()
        eventStreamToken = nil
        isEventStreamConnected = nil
        if status == .listening {
            updateStatus(.idle)
        }
    }

    private func eventStreamConnectionChanged(_ isConnected: Bool, token: UUID) {
        guard eventStreamToken == token else { return }
        isEventStreamConnected = isConnected
        if isConnected {
            // Changes made before now were not announced. A sync yet to start reading covers them.
            isSyncOwed = true
            liveSyncWake?.finish()
        }
        // A sync or a failure on show stays until a sync says otherwise.
        if status == .idle || status == .listening {
            updateStatus(restingStatus)
        }
    }

    private func eventStreamFailed(_ error: Error, token: UUID) {
        guard eventStreamToken == token else { return }
        eventStreamConnectionChanged(false, token: token)
        // A sync settles whether the token is rejected, which ends the retries.
        if Self.isUnauthorized(error) {
            isSyncOwed = true
            liveSyncWake?.finish()
        }
    }

    private func handleStateChange(_ stateChange: StateChange) async {
        let changed = stateChange.changedTypes(for: accountId)
        guard !changed.isEmpty else { return }

        // Check whether any advertised state differs from local `sync_states`.
        let needsSync = (try? await database.reader.read { db -> Bool in
            for (typeName, newState) in changed {
                let localState = try String.fetchOne(
                    db,
                    sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = ?",
                    arguments: [accountId, typeName]
                )
                if localState != newState {
                    return true
                }
            }
            return false
        }) ?? true

        if needsSync {
            isSyncOwed = true
            liveSyncWake?.finish()
        }
    }
}
