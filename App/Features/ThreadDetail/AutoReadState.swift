import Storage

/// Whether the open thread may be marked read without the user asking. A reference, so that a write
/// in progress is seen by the loads it causes.
@MainActor
final class AutoReadState {
    enum State: Equatable {
        case none
        /// Marked automatically, so messages of it that turn up later are too.
        case marked(threadId: String)
        /// The user marked it unread.
        case suppressed(threadId: String)
    }

    private(set) var state = State.none

    func reset() {
        state = .none
    }

    /// True if the thread is now to be marked read: at most once, and never after it was marked unread.
    func claim(threadId: String) -> Bool {
        guard state != .marked(threadId: threadId), state != .suppressed(threadId: threadId) else { return false }
        state = .marked(threadId: threadId)
        return true
    }

    /// The automatic write failed, so the next load tries again.
    func release(threadId: String) {
        if state == .marked(threadId: threadId) {
            state = .none
        }
    }

    /// Runs the write that marks a thread unread, holding off automatic reading if that thread is the
    /// one on show. A write that fails or records nothing changes nothing here either.
    func suppressing(
        threadId: String,
        showing: String?,
        write: @MainActor () async throws -> PendingMutationRecord?
    ) async throws -> PendingMutationRecord? {
        guard showing == threadId else { return try await write() }
        let previous = state
        state = .suppressed(threadId: threadId)
        var recorded: PendingMutationRecord?
        // Unless the view has moved to another thread since.
        defer {
            if recorded == nil, state == .suppressed(threadId: threadId) {
                state = previous
            }
        }
        recorded = try await write()
        return recorded
    }
}
