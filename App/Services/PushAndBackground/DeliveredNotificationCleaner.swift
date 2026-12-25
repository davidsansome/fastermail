import Foundation
import GRDB
import Storage
@preconcurrency import UserNotifications

/// Removes notifications from Notification Center once their email has been read, whether that
/// happened in this app or on another device.
@MainActor
final class DeliveredNotificationCleaner {
    /// A notification currently shown in Notification Center that is about a specific email.
    struct DeliveredEmail: Equatable, Sendable {
        let requestIdentifier: String
        let accountId: String
        let emailId: String
    }

    private let fetchDelivered: @Sendable () async -> [DeliveredEmail]
    private let removeDelivered: @Sendable ([String]) -> Void
    private var runningTask: Task<Void, Never>?
    private var needsAnotherPass = false

    init(
        fetchDelivered: @escaping @Sendable () async -> [DeliveredEmail] = DeliveredNotificationCleaner.fetchFromSystem,
        removeDelivered: @escaping @Sendable ([String]) -> Void = {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
        }
    ) {
        self.fetchDelivered = fetchDelivered
        self.removeDelivered = removeDelivered
    }

    /// Returns once every email read before the call has been dealt with. Calls made during a pass
    /// share one more pass, as the database changes in bursts while syncing.
    func removeNotificationsForReadMail(in reader: any DatabaseReader) async {
        if let runningTask {
            needsAnotherPass = true
            await runningTask.value
            return
        }
        let task = Task {
            repeat {
                needsAnotherPass = false
                await runPass(in: reader)
            } while needsAnotherPass
            runningTask = nil
        }
        runningTask = task
        await task.value
    }

    private func runPass(in reader: any DatabaseReader) async {
        let delivered = await fetchDelivered()
        guard !delivered.isEmpty else { return }
        let read = try? await reader.read { db in
            // An email that isn't stored yet may well be unread, so its notification stays.
            try delivered.filter { item in
                try EmailRecord.fetchOne(accountId: item.accountId, id: item.emailId, in: db)?.isUnread == false
            }
        }
        guard let read, !read.isEmpty else { return }
        removeDelivered(read.map(\.requestIdentifier))
        // Removal is asynchronous. Asking for the list again waits for it, so that iOS can't
        // suspend the app first after a background push.
        _ = await fetchDelivered()
    }

    private nonisolated static func fetchFromSystem() async -> [DeliveredEmail] {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications.compactMap { notification in
                    let userInfo = notification.request.content.userInfo
                    guard let accountId = userInfo["accountId"] as? String,
                          let emailId = userInfo["emailId"] as? String
                    else { return nil }
                    return DeliveredEmail(
                        requestIdentifier: notification.request.identifier,
                        accountId: accountId,
                        emailId: emailId
                    )
                })
            }
        }
    }
}
