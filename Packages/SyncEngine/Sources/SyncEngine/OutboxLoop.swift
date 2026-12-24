import Foundation
import GRDB
import Synchronization

extension SyncEngine {
    // MARK: - Outbox Retries

    /// The app's view of the network. Nothing is retried while there is none; on reconnecting, a
    /// listening engine reconnects and syncs at once.
    public func setNetworkAvailable(_ isAvailable: Bool) async {
        guard isAvailable != isNetworkAvailable else { return }
        isNetworkAvailable = isAvailable
        if isAvailable {
            await outbox.resetRetryPacing()
            if isListening, isNetworkAvailable {
                // The app has been showing "offline": say where things stand now. A failure from before
                // the network returned says nothing about it.
                updateStatus(isShowingFailure ? restingStatus : status)
                catchUpAndListen()
            }
        } else {
            hasScheduledOutboxRetry = false
            stopEventStream()
            liveSyncWake?.finish()
        }
        outboxWake?.finish()
    }

    func startOutboxRetries() {
        guard !isOutboxLoopActive else { return }
        isOutboxLoopActive = true
        let previous = outboxLoop
        outboxLoop = Task { [weak self, outbox, database, configuration] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await outbox.resetRetryPacing()
            guard !Task.isCancelled else { return }

            // Rows also change without a flush, e.g. a send whose response was lost. This reports
            // writes without reading anything itself.
            let failed = Mutex(false)
            let observation = DatabaseRegionObservation(tracking: Table("pending_mutations")).start(
                in: database.writer,
                onError: { _ in failed.withLock { $0 = true } },
                onChange: { [weak self] _ in Task { await self?.wakeOutboxLoop() } }
            )
            defer { observation.cancel() }
            // Drafts are saved, sent and discarded in many places; their attached files follow from here.
            let drafts = DatabaseRegionObservation(tracking: Table("local_drafts")).start(
                in: database.writer,
                onError: { _ in },
                onChange: { [weak self] _ in Task { await self?.draftSync.tendAttachments() } }
            )
            defer { drafts.cancel() }
            if failed.withLock({ $0 }) {
                await self?.outboxLoopFailed()
                return
            }

            // Never sooner than this after a change or a flush, so that nothing can make it spin, and
            // so that whoever made a change gets to flush it first.
            var minimum = configuration.outboxBaseRetryDelay
            while !Task.isCancelled {
                guard let (woken, wake, wait) = await self?.prepareOutboxWait(atLeast: minimum) else { return }
                if let wait, wait <= 0 {
                    await self?.flushApart()
                    minimum = configuration.outboxBaseRetryDelay
                    continue
                }
                let timer = wait.map { wait in
                    Task {
                        guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return false }
                        wake.finish()
                        return true
                    }
                }
                // Ends when the timer fires, something changes, or the loop is cancelled.
                for await _ in woken {}
                timer?.cancel()
                // Asked again after a full sleep: a flush may have failed, or the clock moved.
                minimum = await timer?.value == true ? 0 : configuration.outboxBaseRetryDelay
            }
        }
    }

    /// How long to wait before looking again (`nil`: until something changes), and the stream that ends
    /// when something does. The stream is set up first, so that no change is missed while reading.
    private func prepareOutboxWait(
        atLeast minimum: TimeInterval
    ) async -> (AsyncStream<Never>, AsyncStream<Never>.Continuation, TimeInterval?) {
        let (woken, wake) = AsyncStream.makeStream(of: Never.self)
        outboxWake = wake
        var wait: TimeInterval?
        if isNetworkAvailable, !Task.isCancelled {
            wait = (try? await outbox.delayUntilNextAttempt()).map { max($0, minimum) }
        }
        // The network may have gone, or the loop been stopped, while the outbox was read.
        if !isNetworkAvailable || Task.isCancelled {
            wait = nil
        }
        if !Task.isCancelled {
            hasScheduledOutboxRetry = wait != nil
        }
        return (woken, wake, wait)
    }

    private func wakeOutboxLoop() {
        outboxWake?.finish()
    }

    /// Lets the next sync start it again.
    private func outboxLoopFailed() {
        if !Task.isCancelled {
            isOutboxLoopActive = false
        }
    }

    /// Outbox failures to tell the user about, until `acknowledgeFailures` is called.
    public func unreportedFailures() async throws -> [OutboxFailure] {
        let failures = try await outbox.unreportedFailures()
        // Sending retired the draft; let auto-save work again if the user reopens it.
        for draftId in failures.compactMap(\.draftId) {
            await draftSync.unretireDraft(clientId: draftId)
        }
        return failures
    }

    public func acknowledgeFailures(ids: [String]) async throws {
        try await outbox.acknowledgeFailures(ids: ids)
    }
}
