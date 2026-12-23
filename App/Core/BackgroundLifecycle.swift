import Foundation

/// Decides when the app may hold the database open in the background, and winds it down when it may not:
/// syncing stops, unsent changes get a chance to reach the server, and the database is closed.
///
/// The database closes only while the app is away with no background work open and no wind-down running,
/// or at once when time runs out.
@MainActor
final class BackgroundLifecycle {
    /// What this needs of the app, so that tests can stand in for it.
    struct Host {
        var isAppInBackground: @MainActor () -> Bool
        var timeRemaining: @MainActor () -> TimeInterval
        /// Asks to keep running, and returns what gives that up again. Calling it twice does no harm.
        var beginAssertion: @MainActor (_ name: String, _ onExpiry: @escaping @MainActor () -> Void) -> @MainActor () -> Void
        /// Stops syncing, sending what it can within the budget. Returns whether changes are unsent.
        var stopSyncing: @MainActor (_ budget: Duration) async -> Bool
        /// Stops sending at once, and returns what is cancelling the rest. That task does nothing once
        /// cancelled or after `resumeSending`.
        var abandonSyncing: @MainActor () -> Task<Void, Never>?
        /// Lifts what `abandonSyncing` or a wind-down out of time put a stop to.
        var resumeSending: @MainActor () -> Void
        var openDatabase: @MainActor () -> Void
        /// Has what is on screen read again, as the extension may have written while the app was away.
        var readDatabaseAgain: @MainActor () -> Void
        var closeDatabase: @MainActor () -> Void
        var scheduleBackgroundWork: @MainActor (_ hasUnsentChanges: Bool) -> Void
    }

    /// A push, notification action, background task or sign-out under way. It ends once, by
    /// `endWork` or `expire`.
    struct Work: Hashable, Sendable {
        private let id = UUID()
    }

    /// Longest the app stays up to send changes; iOS allows about 30 seconds.
    static let drainBudget: TimeInterval = 22
    /// Kept back from what iOS allows, to close the database in good time.
    static let expiryMargin: TimeInterval = 5

    private let host: Host
    private(set) var isSceneAway = false
    private var isDatabaseOpen = true
    private var openWork: Set<Work> = []
    /// Over, but still waiting for the wind-down that followed: it can still run out of time.
    private var endingWork: Set<Work> = []
    private var assertions: [Work: @MainActor () -> Void] = [:]
    private var windDown: (id: UUID, task: Task<Void, Never>)?
    /// The latest one started, which may still be finishing after being cancelled.
    private var lastWindDown: Task<Void, Never>?
    private var abandoning: Task<Void, Never>?
    /// Time ran out: nothing starts again until the app returns or new work arrives.
    private var isExpired = false

    init(host: Host) {
        self.host = host
    }

    private var isAway: Bool {
        isSceneAway || host.isAppInBackground()
    }

    /// Reported once by each window, and again after `appIsReturning` if the app never got to the front.
    func sceneDidEnterBackground() {
        isSceneAway = true
        if isDatabaseOpen {
            windDownIfIdle()
        }
    }

    func sceneDidBecomeActive() {
        appIsReturning()
    }

    /// Also for a sign that the app is about to be in front, before its scene says so.
    func appIsReturning() {
        let wasAway = isSceneAway || !isDatabaseOpen
        isSceneAway = false
        resume()
        if wasAway {
            host.readDatabaseAgain()
        }
    }

    /// Opens the database and keeps it open until the work ends. `onExpiry` cancels the caller's own task.
    ///
    /// - Parameter holdsAssertion: `false` for a `BGTask`, which iOS times itself: it calls `expire`, and
    ///   an assertion running out long before would cut it short.
    func beginWork(
        _ name: String,
        holdsAssertion: Bool = true,
        onExpiry: (@MainActor () -> Void)? = nil
    ) -> Work {
        resume()
        let work = Work()
        openWork.insert(work)
        if holdsAssertion {
            assertions[work] = host.beginAssertion(name) { [weak self] in
                onExpiry?()
                self?.expire(work)
            }
        }
        return work
    }

    /// Returns once the wind-down that the end of the last work starts is over.
    func endWork(_ work: Work) async {
        guard openWork.remove(work) != nil else { return }
        endingWork.insert(work)
        await windDownIfIdle()?.value
        endingWork.remove(work)
        releaseAssertion(of: work)
    }

    /// Ends work that iOS has cut short, even during the wind-down after it. Returns what is stopping the
    /// syncing, if anything.
    @discardableResult
    func expire(_ work: Work) -> Task<Void, Never>? {
        let wasOpen = openWork.remove(work) != nil
        let wasEnding = endingWork.remove(work) != nil
        guard wasOpen || wasEnding else { return nil }
        let stopping = expireNow()
        releaseAssertion(of: work)
        return stopping
    }

    /// Cancels any wind-down, waits for it, and keeps the database open until `endWork`.
    func beginTeardown() async -> Work {
        let work = beginWork("FastermailSignOut")
        await lastWindDown?.value
        return work
    }

    private func resume() {
        isExpired = false
        cancelWindDown()
        abandoning?.cancel()
        abandoning = nil
        host.resumeSending()
        isDatabaseOpen = true
        host.openDatabase()
    }

    private func close() {
        isDatabaseOpen = false
        host.closeDatabase()
    }

    private func releaseAssertion(of work: Work) {
        assertions.removeValue(forKey: work)?()
    }

    @discardableResult
    private func windDownIfIdle() -> Task<Void, Never>? {
        guard isAway, !isExpired, openWork.isEmpty else { return nil }
        if let windDown { return windDown.task }

        let id = UUID()
        let endAssertion = host.beginAssertion("FastermailWindDown") { [weak self] in
            guard self?.windDown?.id == id else { return }
            self?.expireNow()
        }
        let task = Task { [weak self] in
            defer {
                endAssertion()
                if self?.windDown?.id == id {
                    self?.windDown = nil
                }
            }
            guard let self, !Task.isCancelled else { return }
            let allowed = host.timeRemaining() - Self.expiryMargin
            let budget = max(0, min(Self.drainBudget, allowed))
            let hasUnsent = await host.stopSyncing(.seconds(budget))
            guard !Task.isCancelled, isAway else { return }
            host.scheduleBackgroundWork(hasUnsent)
            close()
        }
        windDown = (id, task)
        lastWindDown = task
        return task
    }

    private func cancelWindDown() {
        windDown?.task.cancel()
        windDown = nil
    }

    /// iOS is about to suspend the app, and kills it if it then holds a database lock. Whatever is still
    /// writing fails, and a change cut off part way is reconciled on the next flush.
    @discardableResult
    private func expireNow() -> Task<Void, Never>? {
        guard isAway else { return nil }
        isExpired = true
        cancelWindDown()
        close()
        host.scheduleBackgroundWork(true)
        abandoning = host.abandonSyncing()
        return abandoning
    }
}
