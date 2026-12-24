import Foundation
import GRDB
import Storage

/// Whoever shows the user themselves how a send, an undo or a reschedule went makes one for that operation
/// and passes it along. While it exists, `unreportedFailures` leaves out the outcomes recorded under it. It
/// ends with the operation, however that ends, and what wasn't told by then is the banner's.
public final class OutcomeHold: Sendable {
    private let id = UUID()
    private let outbox: MutationOutbox
    private let onEnd: @Sendable () -> Void

    /// - Parameter onEnd: Called if there were outcomes, for the banner to ask what is left to tell.
    public init(on outbox: MutationOutbox, onEnd: @escaping @Sendable () -> Void = {}) {
        self.outbox = outbox
        self.onEnd = onEnd
    }

    deinit {
        if outbox.heldRows.withLock({ $0.removeValue(forKey: id) }) != nil { onEnd() }
    }

    var rowIds: Set<String> { outbox.heldRows.withLock { $0[id] ?? [] } }

    /// Call in the write that records the outcome, so that no report comes in between.
    func cover(_ rowId: String) {
        outbox.heldRows.withLock { _ = $0[id, default: []].insert(rowId) }
    }

    /// Whether the banner will tell it if the caller doesn't.
    public func isAnythingUntold() async throws -> Bool {
        try await outbox.isAnyUntold(rowIds)
    }

    /// The user has seen how it went.
    public func callerHasTold() async throws {
        try await outbox.acknowledgeFailures(ids: rowIds.sorted())
    }
}
