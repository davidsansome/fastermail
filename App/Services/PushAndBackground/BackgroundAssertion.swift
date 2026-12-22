#if canImport(UIKit)
import UIKit

/// A `beginBackgroundTask` assertion that is always ended, once.
@MainActor
final class BackgroundAssertion {
    private var taskId: UIBackgroundTaskIdentifier = .invalid

    /// - Parameter onExpiry: run when the time is up, before the assertion ends.
    init(name: String, onExpiry: @escaping @MainActor () -> Void) {
        taskId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // Called on the main thread, and must act before returning.
            MainActor.assumeIsolated {
                onExpiry()
                self?.end()
            }
        }
    }

    func end() {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
    }
}
#endif
