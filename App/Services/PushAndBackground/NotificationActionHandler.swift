import Foundation
import SyncEngine
@preconcurrency import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Shared notification category and interactive action identifiers used across
/// the main app (`UNUserNotificationCenter`) and the Notification Service Extension.
public enum EmailNotificationCategory: Sendable {
    public static let categoryIdentifier = "EMAIL_NOTIFICATION"
    public static let archiveActionIdentifier = "EMAIL_ACTION_ARCHIVE"
    public static let markReadActionIdentifier = "EMAIL_ACTION_MARK_READ"
    public static let deleteActionIdentifier = "EMAIL_ACTION_DELETE"

    /// Constructs the `"EMAIL_NOTIFICATION"` category with:
    /// - `Archive` (background, no foreground launch)
    /// - `Mark Read` (background, no foreground launch)
    /// - `Delete` (`.destructive` + `.authenticationRequired` so locked screens cannot delete mail!)
    public static func makeEmailCategory() -> UNNotificationCategory {
        let archive = UNNotificationAction(
            identifier: archiveActionIdentifier,
            title: "Archive",
            options: [],
            icon: UNNotificationActionIcon(systemImageName: "archivebox")
        )
        let markRead = UNNotificationAction(
            identifier: markReadActionIdentifier,
            title: "Mark Read",
            options: [],
            icon: UNNotificationActionIcon(systemImageName: "envelope.open")
        )
        let delete = UNNotificationAction(
            identifier: deleteActionIdentifier,
            title: "Delete",
            options: [.destructive, .authenticationRequired],
            icon: UNNotificationActionIcon(systemImageName: "trash")
        )

        return UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [archive, markRead, delete],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
    }

    /// Registers Fastermail's notification categories on `center`.
    public static func registerCategories(on center: UNUserNotificationCenter = .current()) {
        center.setNotificationCategories([makeEmailCategory()])
    }
}

/// Parsed notification action request extracted from a `UNNotificationResponse` or `userInfo`.
public enum EmailNotificationActionKind: Equatable, Sendable {
    case openThread(threadId: String)
    case archive(emailId: String?, threadId: String?)
    case markRead(emailId: String?, threadId: String?)
    case delete(emailId: String?, threadId: String?)
    case dismissed
    case unknown
}

/// Executes interactive notification actions against `SyncEngine.outbox` inside a
/// `UIApplication.shared.beginBackgroundTask` assertion so mutations enqueue and flush
/// reliably even when the app was suspended or launched in the background.
@MainActor
public final class NotificationActionHandler {
    public init() {}

    /// Parses a notification action identifier and `userInfo` payload into a typed action.
    public static func parseAction(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) -> EmailNotificationActionKind {
        let emailId = (userInfo["emailId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let threadId = (userInfo["threadId"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            if let threadId {
                return .openThread(threadId: threadId)
            }
            return .unknown
        case UNNotificationDismissActionIdentifier:
            return .dismissed
        case EmailNotificationCategory.archiveActionIdentifier:
            return .archive(emailId: emailId, threadId: threadId)
        case EmailNotificationCategory.markReadActionIdentifier:
            return .markRead(emailId: emailId, threadId: threadId)
        case EmailNotificationCategory.deleteActionIdentifier:
            return .delete(emailId: emailId, threadId: threadId)
        default:
            return .unknown
        }
    }

    /// Handles a `UNNotificationResponse` end-to-end: validates `accountId` against the active
    /// account, opens the thread on tap, or enqueues Archive / Mark Read / Delete into
    /// `MutationOutbox` and flushes inside a background task with `0xdead10cc`-safe DB suspension.
    public func handle(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        environment: AppEnvironment
    ) async {
        let action = Self.parseAction(actionIdentifier: actionIdentifier, userInfo: userInfo)

        switch action {
        case .dismissed, .unknown:
            return
        case .openThread(let threadId):
            if let payloadAccountId = userInfo["accountId"] as? String, !payloadAccountId.isEmpty {
                environment.openThreadFromNotification(threadId: threadId, accountId: payloadAccountId)
            }
            return
        case .archive, .markRead, .delete:
            break
        }

        // Security check: require verified `accountId` in `userInfo` to match the currently signed-in account.
        guard let activeAccountId = environment.accountId,
              !activeAccountId.isEmpty,
              let payloadAccountId = userInfo["accountId"] as? String,
              !payloadAccountId.isEmpty,
              payloadAccountId == activeAccountId
        else {
            return
        }

        guard let engine = environment.syncEngine else { return }

        await runWithBackgroundTask(name: "FastermailNotificationAction") {
            #if canImport(UIKit)
            let startedInBackground = UIApplication.shared.applicationState == .background
            if startedInBackground {
                environment.database.resume()
            }
            defer {
                // Only suspend if still in background so foregrounding mid-action never leaves DB suspended.
                if UIApplication.shared.applicationState == .background {
                    environment.database.suspend()
                }
            }
            #else
            environment.database.resume()
            #endif

            do {
                try Task.checkCancellation()
                switch action {
                case .archive(let emailId, let threadId):
                    if let emailId {
                        _ = try await engine.outbox.archive(emailIds: [emailId])
                    } else if let threadId {
                        _ = try await engine.outbox.archiveThread(threadId: threadId)
                    }
                case .markRead(let emailId, let threadId):
                    if let emailId {
                        _ = try await engine.outbox.markRead(emailIds: [emailId], isRead: true)
                    } else if let threadId {
                        _ = try await engine.outbox.markThreadRead(threadId: threadId, isRead: true)
                    }
                case .delete(let emailId, let threadId):
                    if let emailId {
                        _ = try await engine.outbox.moveToTrash(emailIds: [emailId])
                    } else if let threadId {
                        _ = try await engine.outbox.moveThreadToTrash(threadId: threadId)
                    }
                case .openThread, .dismissed, .unknown:
                    break
                }

                try Task.checkCancellation()
                _ = try? await engine.flushOutbox()
                environment.refreshLocalMetrics()
            } catch {
                // Local optimistic enqueue failed or background task expired; ignore cleanly.
            }
        }
    }

    #if canImport(UIKit)
    @MainActor
    private final class BackgroundTaskHolder {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        var workTask: Task<Void, Never>?

        func endIfNeeded() {
            guard taskId != .invalid else { return }
            let idToEnd = taskId
            taskId = .invalid
            UIApplication.shared.endBackgroundTask(idToEnd)
        }
    }
    #endif

    private func runWithBackgroundTask(
        name: String,
        operation: @escaping @MainActor () async -> Void
    ) async {
        #if canImport(UIKit)
        let holder = BackgroundTaskHolder()
        holder.taskId = UIApplication.shared.beginBackgroundTask(withName: name) {
            Task { @MainActor in
                holder.workTask?.cancel()
                holder.endIfNeeded()
            }
        }

        let task = Task { @MainActor in
            await operation()
        }
        holder.workTask = task
        await task.value
        holder.endIfNeeded()
        #else
        await operation()
        #endif
    }
}
