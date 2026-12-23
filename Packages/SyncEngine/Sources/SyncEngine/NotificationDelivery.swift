import Foundation
import Synchronization

/// Hands a push's notification to iOS exactly once: records what it announces while that can still be
/// interrupted, closes the database, then calls the content handler.
public final class NotificationDelivery<Content>: Sendable {
    private struct State: @unchecked Sendable {
        var content: Content
        var handler: ((Content) -> Void)?
        /// Records what `content` announces.
        var record: (() -> Void)?
        var closeDatabase: (() -> Void)?
        var isTimeUp = false
    }

    private let state: Mutex<State>

    public init(content: Content, handler: @escaping (Content) -> Void) {
        state = Mutex(State(content: content, handler: handler))
    }

    /// `close` must stop all database use, interrupting what is in flight.
    public func setDatabaseGate(_ close: @escaping @Sendable () -> Void) {
        let isTimeUp = state.withLock { state -> Bool in
            state.closeDatabase = close
            return state.isTimeUp
        }
        if isTimeUp { close() }
    }

    /// Replaces what is delivered if time runs out from here on. `false` if it is too late.
    public func improve(to content: Content, record: @escaping @Sendable () -> Void) -> Bool {
        nonisolated(unsafe) let content = content
        return state.withLock { state in
            guard state.handler != nil else { return false }
            state.content = content
            state.record = record
            return true
        }
    }

    /// iOS, or our own deadline, has said time is up.
    public func timeIsUp() {
        let close = state.withLock { state -> Gate in
            state.isTimeUp = true
            return Gate(close: state.closeDatabase)
        }
        close.close?()
    }

    /// Delivers `content`, or the best there is. Only the first call does anything.
    public func deliver(_ content: Content? = nil) {
        nonisolated(unsafe) let replacement = content
        let taken = state.withLock { state -> Handover? in
            guard let handler = state.handler else { return nil }
            state.handler = nil
            return Handover(
                content: replacement ?? state.content, handler: handler,
                record: state.record, close: state.closeDatabase
            )
        }
        guard let taken else { return }
        taken.record?()
        // Before the handler: afterwards iOS may suspend the extension, which must hold no locks then.
        taken.close?()
        taken.handler(taken.content)
    }

    private struct Gate: @unchecked Sendable {
        let close: (() -> Void)?
    }

    private struct Handover: @unchecked Sendable {
        let content: Content
        let handler: (Content) -> Void
        let record: (() -> Void)?
        let close: (() -> Void)?
    }
}
