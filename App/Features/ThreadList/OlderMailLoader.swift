import Observation
import Storage
import SyncEngine

/// Decides when the open thread list asks the server for older mail, and when such a load is over.
@MainActor
@Observable
final class OlderMailLoader {
    enum State: Equatable {
        case idle
        /// Asked for while the first sync was still running.
        case waitingForBootstrap
        case loading
        /// Until something shows the server can be reached again, the list shows all stored mail, gaps or not.
        case failed
        /// All of the mailbox is stored.
        case complete
    }

    private(set) var state: State = .idle
    private var destinationKey: String?
    private var task: Task<Void, Never>?
    /// Tells the running load from one that has since been canceled.
    private var generation = 0

    /// A list is on screen. The same one as before (back from a conversation) keeps what is known about it.
    func open(_ key: String) {
        guard key != destinationKey else { return }
        destinationKey = key
        cancel()
        state = .idle
    }

    /// The list left the screen. A load cut short is asked for again by the reload that follows its return.
    func leave() {
        cancel()
        if state == .loading || state == .waitingForBootstrap {
            state = .idle
        }
    }

    func retryAfterFailure() {
        if state == .failed {
            state = .idle
        }
    }

    /// What the stored history of the listed mailbox says, `nil` if nothing yet.
    func historyIs(_ reach: MailboxHistory.Reach?) {
        // A running load finds out for itself.
        guard state != .loading else { return }
        switch reach {
        case .everything:
            state = .complete
        case .since:
            // A resync or a bulk change can take back an end already reached.
            if state == .complete {
                state = .idle
            }
        case nil:
            break
        }
    }

    func waitForBootstrap() {
        if state == .idle {
            state = .waitingForBootstrap
        }
    }

    /// Returns whether a load was waiting, and is now to be asked for.
    func bootstrapEnded(succeeded: Bool) -> Bool {
        guard state == .waitingForBootstrap else { return false }
        state = succeeded ? .idle : .failed
        return succeeded
    }

    /// Loads pages until the list has a new row or the server has no more.
    ///
    /// - Parameter show: Reloads the list. It must not return before the rows include what was loaded, as
    ///   the next load is judged by them.
    @discardableResult
    func load(
        page: @escaping @MainActor () async throws -> PaginationResult,
        addedRow: @escaping @MainActor () async throws -> Bool,
        show: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        guard state == .idle else { return nil }
        state = .loading
        generation += 1
        let mine = generation
        task = Task {
            do {
                var complete = false
                while true {
                    let result = try await page()
                    guard mine == generation else { return }
                    if !result.hasMore {
                        complete = true
                        break
                    }
                    // Asking again at once for a page that brought nothing could go on for ever.
                    if result.fetchedCount == 0 {
                        state = .failed
                        return
                    }
                    // A page can add no row (more messages of conversations already listed), and then
                    // no scrolling would ask for the next one.
                    let added = try await addedRow()
                    guard mine == generation else { return }
                    if added { break }
                }
                await show()
                guard mine == generation else { return }
                state = complete ? .complete : .idle
            } catch {
                guard mine == generation else { return }
                state = .failed
            }
        }
        return task
    }

    private func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }
}

/// Which of several overlapping reloads of the list may still show its rows: any that started after the
/// ones already shown. So when `reload` returns, rows at least as new as it asked for are on screen, however
/// many later ones have started meanwhile.
struct ReloadOrder {
    private(set) var latest = 0
    private var shown = 0
    /// How many rows each reload fetches. Asking for a page raises it, so whichever reload shows has the page.
    var pageLimit = 50

    mutating func askForPage(after shownCount: Int, size: Int) {
        pageLimit = max(pageLimit, shownCount + size)
    }

    mutating func begin() -> Int {
        latest += 1
        return latest
    }

    func isSuperseded(_ reload: Int) -> Bool {
        reload < shown
    }

    mutating func show(_ reload: Int) {
        shown = reload
    }

    /// Nothing begun so far may show, as it is of another list.
    mutating func invalidate() {
        latest += 1
        shown = latest
    }
}
