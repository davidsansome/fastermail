import Foundation
import JMAPClient
import Storage
import Synchronization
import SyncEngine
@preconcurrency import UserNotifications

/// Notification Service Extension skeleton for Fastermail.
///
/// Owned by the Push & Background feature worker in Wave 4 for RFC 8291 push payload
/// decryption and rich notification formatting. Currently wires `NSESyncHelper` lifecycle
/// and guarantees `serviceExtensionTimeWillExpire()` calls `handleExpiration()` so SQLite
/// locks are always released before extension suspension (`0xdead10cc` prevention).
public final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private struct DeliveryState: @unchecked Sendable {
        var contentHandler: ((UNNotificationContent) -> Void)?
        var bestAttemptContent: UNMutableNotificationContent?
        var activeHelper: NSESyncHelper?
        var delivered: Bool = false
    }

    private let state = Mutex(DeliveryState())

    public override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let bestAttempt = (request.content.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()

        state.withLock { s in
            s.contentHandler = contentHandler
            s.bestAttemptContent = bestAttempt
            s.delivered = false
        }

        let keychain = SharedKeychain()
        guard let token = try? keychain.string(forKey: "fastmail.apiToken"),
              !token.isEmpty,
              let accountId = try? keychain.string(forKey: "fastmail.accountId"),
              !accountId.isEmpty
        else {
            deliver(bestAttempt)
            return
        }

        let sessionURL = (try? keychain.string(forKey: "fastmail.sessionURL"))
            .flatMap(URL.init(string:))
            ?? JMAPClientConfiguration.defaultFastmailSessionURL

        let client = JMAPClient(sessionURL: sessionURL, bearerToken: token)
        let helper = NSESyncHelper(accountId: accountId, client: client)

        state.withLock { $0.activeHelper = helper }

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await helper.syncNewInboxMessages()
                if let latest = result.fetchedEmails.first {
                    let sender = latest.parsedFrom.first?.displayName ?? "New Message"
                    bestAttempt.title = sender
                    bestAttempt.subtitle = latest.subject
                    if !latest.preview.isEmpty {
                        bestAttempt.body = latest.preview
                    }
                }
            } catch {
                // Fall back to best-attempt content on schema mismatch or transient network failure.
            }
            self.deliver(bestAttempt)
        }
    }

    public override func serviceExtensionTimeWillExpire() {
        let (helper, fallback) = state.withLock { s -> (NSESyncHelper?, UNMutableNotificationContent?) in
            (s.activeHelper, s.bestAttemptContent)
        }
        helper?.handleExpiration()
        if let fallback {
            deliver(fallback)
        }
    }

    private func deliver(_ content: UNNotificationContent) {
        let handler: ((UNNotificationContent) -> Void)? = state.withLock { s in
            guard !s.delivered else { return nil }
            s.delivered = true
            s.activeHelper = nil
            let h = s.contentHandler
            s.contentHandler = nil
            return h
        }
        handler?(content)
    }
}
