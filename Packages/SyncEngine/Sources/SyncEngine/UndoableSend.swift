import Foundation
import Synchronization

/// Lets a send be undone at any moment, including while `ComposeSubmissionManager.send` is still running.
/// Pass one to `send`, and to `undoSend` when the user taps Undo. Everything else about the send is read
/// from its outbox row.
public final class UndoableSend: Sendable {
    private let state = Mutex<(mutationId: String?, isUndone: Bool)>((nil, false))
    /// Told when the undo window ends, as soon as that is known.
    let onUndoWindow: @Sendable (Date) -> Void

    public init(onUndoWindow: @escaping @Sendable (Date) -> Void = { _ in }) {
        self.onUndoWindow = onUndoWindow
    }

    var isUndone: Bool { state.withLock { $0.isUndone } }

    /// Records the wish, and returns the ID of the send's row, if there is one yet.
    func undo() -> String? {
        state.withLock {
            $0.isUndone = true
            return $0.mutationId
        }
    }

    /// Notes the send's outbox row. False if it has been undone, and the row must not be kept.
    func record(mutationId: String) -> Bool {
        state.withLock {
            guard !$0.isUndone else { return false }
            $0.mutationId = mutationId
            return true
        }
    }
}

/// Thrown by `send` when it was undone before anything was sent.
public struct SendUndoneError: Error {}
