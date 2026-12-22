import Foundation
import Storage

/// Background task identifiers registered by Fastermail's iOS app (`BGTaskSchedulerPermittedIdentifiers`).
public enum BackgroundSyncTaskIdentifier: Sendable {
    /// Periodic incremental sync (`BGAppRefreshTask`).
    public static let refresh = "com.davidsansome.fastermail.sync.refresh"
    /// Longer maintenance pass: delta sync, FTS5 indexing, attachment cache LRU eviction (`BGProcessingTask`).
    public static let maintenance = "com.davidsansome.fastermail.sync.maintenance"
    /// iOS 26 continued processing task prefix for initial 90-day mailbox bootstrap (`BGContinuedProcessingTask`).
    public static let bootstrapPrefix = "com.davidsansome.fastermail.sync.bootstrap"

    /// Wildcard identifier to register in `Info.plist` (`BGTaskSchedulerPermittedIdentifiers`).
    public static let bootstrapWildcard = "\(bootstrapPrefix).*"

    /// Builds a per-account continued processing task identifier conforming to iOS 26 wildcard rules.
    public static func bootstrapIdentifier(for accountId: String) -> String {
        let sanitized = accountId
            .map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return "\(bootstrapPrefix).\(String(sanitized))"
    }
}

#if canImport(BackgroundTasks) && os(iOS)
@preconcurrency import BackgroundTasks
import Synchronization
import UIKit

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Ensures `BGTask.setTaskCompleted(success:)` is invoked at most once even if expiration races with completion.
private final class TaskCompletionGuard: Sendable {
    private let completed = Mutex(false)
    private let taskBox: UncheckedSendableBox<BGTask>

    init(_ task: BGTask) {
        self.taskBox = UncheckedSendableBox(value: task)
    }

    func finish(success: Bool) {
        let shouldFinish = completed.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        if shouldFinish {
            taskBox.value.setTaskCompleted(success: success)
        }
    }
}

/// Registers and schedules iOS `BGAppRefreshTask`, `BGProcessingTask`, and iOS 26
/// `BGContinuedProcessingTask` handlers backed by `SyncEngine`.
public final class BackgroundSyncScheduler: Sendable {
    /// Tracks already-registered `BGTaskScheduler` identifiers across the process so
    /// repeated registration calls never crash `BGTaskScheduler.shared.register(...)`.
    private static let registeredIdentifiers = Mutex<Set<String>>([])

    private let engineProvider: @Sendable () async -> SyncEngine?

    public init(engineProvider: @escaping @Sendable () async -> SyncEngine?) {
        self.engineProvider = engineProvider
    }

    /// Registers `identifier` with `BGTaskScheduler.shared` at most once per process.
    private static func registerOnce(
        identifier: String,
        launchHandler: @escaping (BGTask) -> Void
    ) {
        let shouldRegister = registeredIdentifiers.withLock { set -> Bool in
            set.insert(identifier).inserted
        }
        guard shouldRegister else { return }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil,
            launchHandler: launchHandler
        )
    }

    // MARK: - Registration (Call Before App Finishes Launching)

    /// Registers `refresh` (`BGAppRefreshTask`) and `maintenance` (`BGProcessingTask`) handlers.
    public func registerBackgroundTasks() {
        Self.registerOnce(identifier: BackgroundSyncTaskIdentifier.refresh) { [weak self] task in
            guard let self, let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleAppRefresh(refreshTask)
        }

        Self.registerOnce(identifier: BackgroundSyncTaskIdentifier.maintenance) { [weak self] task in
            guard let self, let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleMaintenance(processingTask)
        }
    }

    /// Registers and submits an iOS 26 `BGContinuedProcessingTask` for initial 90-day bootstrap sync.
    /// Reports live progress via `BGContinuedProcessingTask.progress` and `updateTitle(_:subtitle:)`.
    @available(iOS 26.0, *)
    public func registerAndSubmitInitialBootstrap(
        accountId: String,
        title: String = "Syncing Mail",
        subtitle: String = "Downloading your recent 90 days of mail..."
    ) throws {
        let identifier = BackgroundSyncTaskIdentifier.bootstrapIdentifier(for: accountId)

        Self.registerOnce(identifier: identifier) { [weak self] task in
            guard let self, let continuedTask = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleInitialBootstrap(continuedTask)
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: title,
            subtitle: subtitle
        )
        request.strategy = .queue
        try BGTaskScheduler.shared.submit(request)
    }

    // MARK: - Scheduling

    /// Schedules the next `BGAppRefreshTask` (default earliest begin: 15 minutes from now).
    public func scheduleAppRefresh(earliestBeginDelay: TimeInterval = 15 * 60) throws {
        let request = BGAppRefreshTaskRequest(identifier: BackgroundSyncTaskIdentifier.refresh)
        request.earliestBeginDate = Date(timeIntervalSinceNow: max(60, earliestBeginDelay))
        try BGTaskScheduler.shared.submit(request)
    }

    /// Schedules a `BGProcessingTask` for FTS5 indexing and attachment cache maintenance.
    public func scheduleMaintenance(
        earliestBeginDelay: TimeInterval = 60 * 60,
        requiresExternalPower: Bool = true
    ) throws {
        let request = BGProcessingTaskRequest(identifier: BackgroundSyncTaskIdentifier.maintenance)
        request.earliestBeginDate = Date(timeIntervalSinceNow: max(60, earliestBeginDelay))
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = requiresExternalPower
        try BGTaskScheduler.shared.submit(request)
    }

    // MARK: - Task Execution Handlers

    /// iOS suspends the app once a task completes, so downloads its sync started must not be left
    /// running. With the app in front they are the user's, and carry on.
    private static func stopFetchesIfInBackground(_ engine: SyncEngine) async {
        guard await MainActor.run(body: { UIApplication.shared.applicationState == .background }) else { return }
        await engine.stopBackgroundFetches()
    }

    private func handleAppRefresh(_ task: BGAppRefreshTask) {
        try? scheduleAppRefresh()
        let completion = TaskCompletionGuard(task)

        let work = Task { [engineProvider] in
            guard let engine = await engineProvider() else {
                completion.finish(success: false)
                return
            }
            do {
                _ = try await engine.flushOutbox()
                _ = try await engine.syncNow()
                // App refresh gets about 30 seconds in total.
                await engine.backfillBodies(maxDuration: .seconds(12))
                await Self.stopFetchesIfInBackground(engine)
                completion.finish(success: true)
            } catch {
                await Self.stopFetchesIfInBackground(engine)
                completion.finish(success: false)
            }
        }

        task.expirationHandler = {
            work.cancel()
            completion.finish(success: false)
        }
    }

    private func handleMaintenance(_ task: BGProcessingTask) {
        try? scheduleMaintenance()
        let completion = TaskCompletionGuard(task)

        let work = Task { [engineProvider] in
            guard let engine = await engineProvider() else {
                completion.finish(success: false)
                return
            }
            do {
                _ = try await engine.flushOutbox()
                _ = try await engine.syncNow()
                await engine.backfillBodies(maxDuration: .seconds(120))
                _ = try await engine.indexAllPendingSearchEntries()
                await engine.evictOldBodies()
                await engine.evictAttachmentCacheIfNeeded()
                await Self.stopFetchesIfInBackground(engine)
                completion.finish(success: true)
            } catch {
                await Self.stopFetchesIfInBackground(engine)
                completion.finish(success: false)
            }
        }

        task.expirationHandler = {
            work.cancel()
            completion.finish(success: false)
        }
    }

    @available(iOS 26.0, *)
    private func handleInitialBootstrap(_ task: BGContinuedProcessingTask) {
        let completion = TaskCompletionGuard(task)
        let taskBox = UncheckedSendableBox(value: task)
        let progressBox = UncheckedSendableBox(value: task.progress)
        progressBox.value.totalUnitCount = 100
        progressBox.value.completedUnitCount = 0

        let work = Task { [engineProvider] in
            guard let engine = await engineProvider() else {
                completion.finish(success: false)
                return
            }
            do {
                _ = try await engine.bootstrap { completed, total in
                    let totalUnits = Int64(max(1, total))
                    progressBox.value.totalUnitCount = totalUnits
                    progressBox.value.completedUnitCount = min(Int64(completed), totalUnits)
                    taskBox.value.updateTitle(
                        "Syncing Mail",
                        subtitle: total > 0 ? "Synced \(completed) of \(total) messages" : "Syncing mailboxes..."
                    )
                }
                progressBox.value.completedUnitCount = progressBox.value.totalUnitCount
                await Self.stopFetchesIfInBackground(engine)
                completion.finish(success: true)
            } catch {
                await Self.stopFetchesIfInBackground(engine)
                completion.finish(success: false)
            }
        }

        task.expirationHandler = {
            work.cancel()
            completion.finish(success: false)
        }
    }
}
#endif
