import Foundation
import SyncEngine

/// What a message shows for its body.
enum MessageBodyStatus: Hashable, Sendable {
    case complete
    /// Nothing is known to have gone wrong, so the body is on its way.
    case loading
    /// Asked for again after a failure. What was shown stays until the outcome.
    case retrying
    case failed
    /// It failed, and is asked for again on reconnecting.
    case offline
    case notFound

    /// What tells the user that the message isn't all there, or `nil` if there is nothing to say.
    func note(hasPreview: Bool) -> String? {
        switch self {
        case .complete, .loading:
            nil
        case .retrying:
            hasPreview ? "This is only a preview. Loading the rest…" : "Loading this message…"
        case .failed:
            hasPreview
                ? "This is only a preview. The rest of the message couldn’t be loaded."
                : "This message couldn’t be loaded."
        case .offline:
            hasPreview
                ? "This is only a preview. The rest will load when you’re back online."
                : "This message will load when you’re back online."
        case .notFound:
            hasPreview
                ? "This is only a preview. The message is no longer on the server."
                : "This message is no longer on the server."
        }
    }

    var offersRetry: Bool { self == .failed }
}

/// The open thread's downloads of bodies, and how the last ones went.
struct MessageBodyFetches: Equatable, Sendable {
    enum Kind: Sendable {
        /// Expanded, so the user is waiting for them.
        case shown
        case collapsed
    }

    private var fetching: [Kind: Set<String>] = [:]
    private var missing: [String: MissingBodyReason] = [:]
    /// Under way when the connection came back, so perhaps doomed: if they fail, they are asked for again.
    private var startedBeforeReconnect: Set<String> = []

    var isIdle: Bool { fetching.values.allSatisfy(\.isEmpty) }
    var hasMissing: Bool { !missing.isEmpty }

    private func isFetching(_ id: String, _ kind: Kind) -> Bool {
        fetching[kind, default: []].contains(id)
    }

    func status(id: String, bodyFetched: Bool, isOffline: Bool) -> MessageBodyStatus {
        if bodyFetched { return .complete }
        switch missing[id] {
        case nil: return .loading
        case .notFound: return .notFound
        case .failed: return isFetching(id, .shown) ? .retrying : (isOffline ? .offline : .failed)
        }
    }

    /// - Parameter retryingFailed: for the events that call for another try. What the server doesn't have
    ///   is never asked for again.
    func shouldAsk(for id: String, _ kind: Kind, retryingFailed: Bool) -> Bool {
        // An expanded message is waited for by itself, not with all the collapsed ones.
        guard !isFetching(id, .shown), kind == .shown || !isFetching(id, .collapsed) else { return false }
        switch missing[id] {
        case nil: return true
        case .failed: return retryingFailed
        case .notFound: return false
        }
    }

    mutating func begin(_ ids: [String], _ kind: Kind) {
        fetching[kind, default: []].formUnion(ids)
    }

    /// Records the outcome, and returns the emails to ask for once more.
    mutating func finish(_ ids: [String], _ kind: Kind, missing outcome: [String: MissingBodyReason]) -> Set<String> {
        fetching[kind, default: []].subtract(ids)
        let again = startedBeforeReconnect.intersection(ids).filter { outcome[$0] == .failed }
        startedBeforeReconnect.subtract(ids)
        // One that has since been asked for by itself has its own outcome coming.
        for id in ids where !isFetching(id, .shown) && missing[id] != .notFound {
            missing[id] = outcome[id]
        }
        return again
    }

    mutating func reconnected() {
        startedBeforeReconnect = fetching.values.reduce(into: []) { $0.formUnion($1) }
    }

    /// The body is there, however it came.
    mutating func arrived(_ id: String) {
        missing[id] = nil
    }

    /// Opening a message that failed starts afresh.
    mutating func forgetFailure(of id: String) {
        if missing[id] == .failed {
            missing[id] = nil
        }
    }

    /// What is known on coming back to the thread: nothing is under way any more.
    var outcomesOnly: MessageBodyFetches {
        var copy = MessageBodyFetches()
        copy.missing = missing
        return copy
    }
}

/// One stay in one thread. Downloads report to the visit that started them, so one that finishes after it
/// ended changes nothing of the next.
@MainActor
final class MessageBodyVisit {
    var fetches: MessageBodyFetches
    /// Messages the user asked to load again, and is to be told about.
    var announcedRetryIds: Set<String> = []
    private var tasks: [Task<Void, Never>] = []
    private var hasEnded = false

    init(continuing fetches: MessageBodyFetches = MessageBodyFetches()) {
        self.fetches = fetches.outcomesOnly
    }

    /// Runs `load`, and then `finish` if the visit still goes on.
    func run<Outcome: Sendable>(
        priority: TaskPriority,
        _ load: @escaping @Sendable () async -> Outcome,
        finish: @escaping @MainActor (Outcome) -> Void
    ) {
        guard !hasEnded else { return }
        tasks.append(Task(priority: priority) { [weak self] in
            let outcome = await load()
            guard let self, !self.hasEnded else { return }
            finish(outcome)
        })
    }

    func end() {
        hasEnded = true
        tasks.forEach { $0.cancel() }
        tasks = []
    }
}
