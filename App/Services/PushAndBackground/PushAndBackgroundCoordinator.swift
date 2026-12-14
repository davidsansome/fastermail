import Foundation
import Storage
import SyncEngine

/// Stub coordinator for Push Notifications (APNs + Cloudflare Worker registration)
/// and `BGTaskScheduler` background sync lifecycle.
///
/// Owned by the Push & Background feature worker in Wave 4.
@MainActor
public final class PushAndBackgroundCoordinator {
    private weak var environment: AppEnvironment?
    private var scheduler: BackgroundSyncScheduler?
    private var didRegisterTasks = false

    public init() {}

    public func configure(environment: AppEnvironment) {
        self.environment = environment
        self.scheduler = BackgroundSyncScheduler { [weak environment] in
            await MainActor.run {
                environment?.syncEngine
            }
        }
    }

    public func registerBackgroundTasks() {
        guard !didRegisterTasks else { return }
        didRegisterTasks = true
        scheduler?.registerBackgroundTasks()
    }

    public func scheduleBackgroundWork() {
        try? scheduler?.scheduleAppRefresh()
        try? scheduler?.scheduleMaintenance()
    }
}
