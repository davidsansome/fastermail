import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import SyncEngine
@preconcurrency import UserNotifications

/// Production Notification Service Extension for Fastermail.
///
/// Note: The app target does not contain this file. What both need, such as RFC 8291 decryption and Keychain
/// keys, is in `SyncEngine` and `Storage`, which the extension links anyway.
///
/// Safety & Privacy Invariants:
/// 1. Enforces a **20-second hard internal deadline** (inside Apple's 30s NSE window) and handles
///    `serviceExtensionTimeWillExpire()` so GRDB is ALWAYS suspended before exiting (`0xdead10cc` safe).
/// 2. Verifies & decrypts RFC 8291 (`aes128gcm`) ciphertext from push `userInfo` using the shared
///    App Group Keychain private key + `auth` secret; downgrades cleanly to `.passive` on decryption
///    failure (forged push via leaked webhook URL).
/// 3. Delegates bounded JMAP fetch (`limit: 30`, `maxBodyValueBytes: 4096`) to `SyncEngine.NSESyncHelper`
///    using single-connection `AppGroupDatabase.openForExtension()` with ZERO migrations, writing
///    rows with `needsFtsIndex = true` without advancing `sync_states`, updating `lastSuccessfulNSEWriteAt`,
///    and posting `DarwinNotifier.postDatabaseDidChange()`.
/// 4. On `StorageError.schemaVersionMismatch`, skips DB writes while still performing a bounded
///    read-only JMAP fetch to display the rich notification.
/// 5. Handles non-Inbox/Spam deliveries cleanly: suppresses when Apple's filtering entitlement is
///    present, or downgrades to `.passive` with neutral text when absent.
/// 6. Announces every new email: the newest as the push's own notification, the others added here, with
///    `NotificationLedger` keeping any from being announced twice or forgotten.
public final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    /// Hard internal deadline (20s) leaving 10s of headroom inside Apple's 30s NSE budget.
    private static let hardDeadline: Duration = .seconds(20)
    /// Maximum time to wait for an in-flight DB/network task to quiesce after expiration before invoking `contentHandler`.
    private static let expirationQuiesceTimeout: Duration = .milliseconds(1500)

    private struct DeliveryState: Sendable {
        var delivery: NotificationDelivery<UNNotificationContent>?
        var workTask: Task<Void, Never>?
        var deadlineTask: Task<Void, Never>?
    }

    private let state = Mutex(DeliveryState())

    private enum KeyPairLoadOutcome {
        case loaded(RFC8291KeyPair)
        case missing
        case keychainError(Error)
    }

    public override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // Keep `bestAttempt` immutable in `DeliveryState`; all formatting mutates a fresh `mutableCopy()`.
        let bestAttempt = (request.content.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()

        nonisolated(unsafe) let handler = contentHandler
        let delivery = NotificationDelivery<UNNotificationContent>(content: bestAttempt) { handler($0) }
        state.withLock { $0.delivery = delivery }

        // Start 20-second hard internal deadline timer before doing any I/O or network work.
        let deadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.hardDeadline)
                await self?.expireAndDeliverAsync()
            } catch {
                // Cancelled on normal completion.
            }
        }
        state.withLock { $0.deadlineTask = deadlineTask }

        let keychain = SharedKeychain.forThisBuild()
        let keyPairLoad: KeyPairLoadOutcome
        do {
            if let loaded = try RFC8291Crypto.loadKeyPair(keychain: keychain) {
                keyPairLoad = .loaded(loaded)
            } else {
                keyPairLoad = .missing
            }
        } catch let storageError as StorageError {
            // Distinguish transient Keychain lock/availability errors (e.g. errSecInteractionNotAllowed)
            // from a genuinely missing keypair.
            if case .keychainError = storageError {
                keyPairLoad = .keychainError(storageError)
            } else {
                keyPairLoad = .missing
            }
        } catch {
            keyPairLoad = .missing
        }

        let hasFilteringEntitlement = NSEPayloadProcessor.detectFilteringEntitlement()
        let isAuthenticatedPush: Bool
        var verifiedAccountIds: Set<String>?

        switch keyPairLoad {
        case .keychainError:
            // Keychain temporarily inaccessible (e.g. device locked before first unlock):
            // do NOT classify as forgery; require strict DB-verified unseen Inbox mail if credentials allow.
            isAuthenticatedPush = false

        case .loaded(let keyPair):
            let verification = NSEPayloadProcessor.verifyAlertPayload(
                userInfo: request.content.userInfo,
                keyPair: keyPair
            )
            switch verification {
            case .forgeryOrInvalid:
                let downgraded = NSEPayloadProcessor.downgrade(
                    bestAttempt,
                    neutralBody: "You may have new mail"
                )
                deliver(downgraded)
                return

            case .pushVerification:
                let suppressedOrDowngraded = NSEPayloadProcessor.handleNoNewInboxEmail(
                    bestAttempt: bestAttempt,
                    hasFilteringEntitlement: hasFilteringEntitlement
                )
                deliver(suppressedOrDowngraded)
                return

            case .unauthenticatedTruncated:
                // NEVER skip forgery checks on `fm.truncated == true`; downgrade unless DB fetch
                // confirms genuinely new unseen Inbox mail.
                isAuthenticatedPush = false

            case .verifiedStateChange(let accounts):
                isAuthenticatedPush = true
                verifiedAccountIds = accounts
            }

        case .missing:
            let verification = NSEPayloadProcessor.verifyAlertPayload(
                userInfo: request.content.userInfo,
                keyPair: nil
            )
            switch verification {
            case .unauthenticatedTruncated:
                isAuthenticatedPush = false
            case .forgeryOrInvalid, .pushVerification, .verifiedStateChange:
                let downgraded = NSEPayloadProcessor.downgrade(
                    bestAttempt,
                    neutralBody: "You may have new mail"
                )
                deliver(downgraded)
                return
            }
        }

        guard let token = try? keychain.string(forKey: CredentialKey.apiToken),
              !token.isEmpty,
              let accountId = try? keychain.string(forKey: CredentialKey.accountId),
              !accountId.isEmpty
        else {
            if isAuthenticatedPush {
                deliver(bestAttempt)
            } else {
                deliver(NSEPayloadProcessor.downgrade(bestAttempt, neutralBody: "You may have new mail"))
            }
            return
        }

        // For authenticated StateChange pushes, require our active accountId to be in `changed`.
        if let verifiedAccountIds, !verifiedAccountIds.contains(accountId) {
            let content = NSEPayloadProcessor.handleNoNewInboxEmail(
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement
            )
            deliver(content)
            return
        }

        let sessionURL = (try? keychain.string(forKey: CredentialKey.sessionURL))
            .flatMap(URL.init(string:))
            ?? JMAPClientConfiguration.defaultFastmailSessionURL

        let client = JMAPClient(sessionURL: sessionURL, bearerToken: token)
        let helper = NSESyncHelper(accountId: accountId, client: client)

        delivery.setDatabaseGate { helper.handleExpiration() }

        let workTask = Task { [weak self] in
            guard let self else { return }
            let finalContent = await self.processPush(
                accountId: accountId,
                client: client,
                helper: helper,
                delivery: delivery,
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement,
                isAuthenticatedPush: isAuthenticatedPush
            )
            self.deliver(finalContent)
        }
        state.withLock { $0.workTask = workTask }
    }

    public override func serviceExtensionTimeWillExpire() {
        // Cancel work & interrupt SQLite synchronously so quiesce begins immediately,
        // then await brief quiesce before invoking `contentHandler`.
        let workTask = cancelAndInterruptForExpiration()
        Task { [weak self] in
            await self?.waitForQuiesceAndDeliver(workTask: workTask)
        }
    }

    // MARK: - Bounded Fetch & Formatting Pipeline

    private func processPush(
        accountId: String,
        client: JMAPClient,
        helper: NSESyncHelper,
        delivery: NotificationDelivery<UNNotificationContent>,
        bestAttempt: UNMutableNotificationContent,
        hasFilteringEntitlement: Bool,
        isAuthenticatedPush: Bool
    ) async -> UNNotificationContent {
        var plan = NotificationPlan(candidates: [])
        var unreadCount: Int?
        let shown = ShownNotifications(
            userInfos: await UNUserNotificationCenter.current().deliveredNotifications()
                .map(\.request.content.userInfo),
            accountId: accountId
        )

        do {
            // Not abandoned if cancelled from here on: what it claimed can still be delivered.
            let result = try await helper.syncNewInboxMessages(shown: shown)
            plan = result.plan
            unreadCount = result.inboxUnreadCount
        } catch is CancellationError {
            return bestAttempt
        } catch StorageError.databaseTerminallyExpired {
            return bestAttempt
        } catch {
            // Unauthenticated pushes (e.g. `fm.truncated == true` or Keychain unavailable) MUST NOT
            // bypass DB confirmation; downgrade cleanly instead of announcing potentially stale mail.
            guard isAuthenticatedPush else {
                return NSEPayloadProcessor.downgrade(bestAttempt, neutralBody: "You may have new mail")
            }

            // Network / JMAP errors won't be helped by retrying JMAP without DB.
            if error is URLError || error is JMAPError {
                return bestAttempt
            }

            // Any non-cancellation DB-open error (schema mismatch, missing container, SQLite busy/locked,
            // corruption, mailboxNotFound): attempt a strictly bounded read-only JMAP fallback.
            do {
                let fallback = try await NSEPayloadProcessor.fetchLatestInboxWithoutDatabase(
                    accountId: accountId,
                    client: client,
                    limit: helper.configuration.nseFetchLimit,
                    maxBodyValueBytes: helper.configuration.nseMaxBodyValueBytes
                )
                plan = NotificationPlan.withoutLedger(
                    fallback.emails,
                    isTruncated: fallback.emails.count >= helper.configuration.nseFetchLimit,
                    shown: shown
                )
                unreadCount = fallback.inboxUnreadCount
            } catch {
                return bestAttempt
            }
        }

        // Signed out, or in to another account, during the fetch: say nothing about that account's mail.
        // An unreadable Keychain says neither.
        do {
            if try SharedKeychain.forThisBuild().string(forKey: CredentialKey.accountId) != accountId {
                return NSEPayloadProcessor.downgrade(bestAttempt, neutralBody: "You may have new mail")
            }
        } catch {}

        // Only unread mail confirmed by the server, and by the database where there is one, is in the plan.
        guard let latest = plan.individual.first else {
            if !isAuthenticatedPush {
                return NSEPayloadProcessor.downgrade(bestAttempt, neutralBody: "You may have new mail")
            }
            // No new Inbox email arrived (e.g. Sieve rule routed email to Junk or another folder).
            return NSEPayloadProcessor.handleNoNewInboxEmail(
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement
            )
        }

        let content = NSEPayloadProcessor.populateEmailNotification(
            bestAttempt,
            email: latest,
            accountId: accountId,
            inboxUnreadCount: unreadCount
        )
        // From now on running out of time delivers the newest email, not the placeholder. If it is too
        // late for that, the claims lapse by themselves.
        guard delivery.improve(to: content, record: { helper.finish(announcing: latest) }) else {
            return content
        }

        // Posted by a run that died before recording it: the push's own notification takes its place.
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: [NotificationPlan.identifier(emailId: latest.id, accountId: accountId)]
        )

        // The others are added here, before delivery lets iOS suspend the extension.
        await plan.postEarlier(
            post: { announcement in
                try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                    identifier: NotificationPlan.identifier(of: announcement, accountId: accountId),
                    content: NSEPayloadProcessor.addedNotification(
                        announcement, accountId: accountId, inboxUnreadCount: unreadCount
                    ),
                    trigger: nil
                ))
            },
            confirm: { helper.confirm($0) }
        )
        return content
    }

    // MARK: - Expiration & Delivery (0xdead10cc Safe & Overlap Safe)

    private func cancelAndInterruptForExpiration() -> Task<Void, Never>? {
        let (delivery, workTask, deadlineTask) = state.withLock { s in
            let current = (s.delivery, s.workTask, s.deadlineTask)
            s.workTask = nil
            s.deadlineTask = nil
            return current
        }
        deadlineTask?.cancel()
        workTask?.cancel()
        delivery?.timeIsUp()
        return workTask
    }

    private func expireAndDeliverAsync() async {
        await waitForQuiesceAndDeliver(workTask: cancelAndInterruptForExpiration())
    }

    private func waitForQuiesceAndDeliver(workTask: Task<Void, Never>?) async {
        if let workTask {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await workTask.value
                }
                group.addTask {
                    try? await Task.sleep(for: Self.expirationQuiesceTimeout)
                }
                _ = await group.next()
                group.cancelAll()
            }
        }
        deliver(nil)
    }

    /// `nil` delivers the best there is, which the work may have improved while quiescing.
    private func deliver(_ content: UNNotificationContent?) {
        // NOTE: Never post raw unconditional `Database.suspendNotification` here;
        // `AppGroupDatabase.withExtensionAccess` manages process-wide ref-counted suspend/resume
        // safely across overlapping `didReceive` invocations, and `helper.handleExpiration()`
        // handles terminal expiration.
        let (delivery, workTask, deadlineTask) = state.withLock { s in
            (s.delivery, s.workTask, s.deadlineTask)
        }
        deadlineTask?.cancel()
        workTask?.cancel()
        delivery?.deliver(content)
    }
}

// MARK: - Payload Verification, DB-Free Fallback & Notification Formatting

enum NSEVerificationOutcome: Equatable, Sendable {
    case verifiedStateChange(accountIds: Set<String>)
    case unauthenticatedTruncated
    case pushVerification
    case forgeryOrInvalid
}

enum NSEPayloadProcessor: Sendable {
    static func verifyAlertPayload(
        userInfo: [AnyHashable: Any],
        keyPair: RFC8291KeyPair?
    ) -> NSEVerificationOutcome {
        let fm = userInfo["fm"] as? [AnyHashable: Any]

        if let truncated = fm?["truncated"] as? Bool, truncated {
            return .unauthenticatedTruncated
        }

        let ciphertext =
            (fm?["ciphertext"] as? String) ??
            (fm?["payload"] as? String) ??
            (userInfo["ciphertext"] as? String) ??
            (userInfo["payload"] as? String)

        guard let ciphertext, !ciphertext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let keyPair,
              let plaintext = try? RFC8291Crypto.decrypt(encodedPayload: ciphertext, keyPair: keyPair),
              let json = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let type = json["@type"] as? String
        else {
            return .forgeryOrInvalid
        }

        switch type {
        case "PushVerification":
            return .pushVerification
        case "StateChange":
            guard let changed = json["changed"] as? [String: Any], !changed.isEmpty else {
                return .forgeryOrInvalid
            }
            return .verifiedStateChange(accountIds: Set(changed.keys))
        default:
            return .forgeryOrInvalid
        }
    }

    static func downgrade(
        _ content: UNMutableNotificationContent,
        neutralBody: String
    ) -> UNMutableNotificationContent {
        let copy = (content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        copy.title = "Fastermail"
        copy.subtitle = ""
        copy.body = neutralBody
        copy.sound = nil
        copy.categoryIdentifier = ""
        copy.interruptionLevel = .passive
        copy.relevanceScore = 0
        copy.userInfo = sanitizedBaseUserInfo(from: copy.userInfo)
        return copy
    }

    static func populateEmailNotification(
        _ content: UNMutableNotificationContent,
        email: EmailRecord,
        accountId: String,
        inboxUnreadCount: Int?
    ) -> UNMutableNotificationContent {
        let copy = (content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        let sender = email.parsedFrom.first?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.title = (sender?.isEmpty == false) ? sender! : "New Message"

        let trimmedSubject = email.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.subtitle = trimmedSubject.isEmpty ? "(No Subject)" : trimmedSubject

        let preview = email.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preview.isEmpty {
            copy.body = preview
        } else if let text = email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            copy.body = String(text.prefix(200))
        } else {
            copy.body = "New message"
        }

        copy.threadIdentifier = email.threadId
        copy.categoryIdentifier = NotificationPlan.emailCategory
        copy.interruptionLevel = .active
        if let inboxUnreadCount {
            copy.badge = NSNumber(value: max(0, inboxUnreadCount))
        }

        var updatedUserInfo = sanitizedBaseUserInfo(from: copy.userInfo)
        updatedUserInfo[NotificationKey.threadId] = email.threadId
        updatedUserInfo[NotificationKey.emailId] = email.id
        updatedUserInfo[NotificationKey.accountId] = accountId
        copy.userInfo = updatedUserInfo
        return copy
    }

    /// A notification the extension adds itself. No sound, and no banner of its own in the foreground
    /// (`NotificationKey.quiet`): the push's notification alerts for the batch.
    static func addedNotification(
        _ announcement: NotificationPlan.Announcement,
        accountId: String,
        inboxUnreadCount: Int?
    ) -> UNMutableNotificationContent {
        let content: UNMutableNotificationContent
        switch announcement {
        case .email(let email):
            content = populateEmailNotification(
                UNMutableNotificationContent(), email: email, accountId: accountId,
                inboxUnreadCount: inboxUnreadCount
            )
        case .more(let count, _, let newest):
            content = UNMutableNotificationContent()
            content.title = "Fastermail"
            content.body = switch count {
            case 1: "1 more new message"
            case let count?: "\(count) more new messages"
            case nil: "More new messages"
            }
            content.userInfo = [
                NotificationKey.accountId: accountId, NotificationKey.openInbox: "1",
                NotificationKey.cutoff: newest.receivedAt,
            ]
            content.badge = inboxUnreadCount.map { NSNumber(value: max(0, $0)) }
        }
        content.userInfo[NotificationKey.quiet] = "1"
        return content
    }

    private static func sanitizedBaseUserInfo(from userInfo: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var clean: [AnyHashable: Any] = [:]
        if let aps = userInfo["aps"] {
            clean["aps"] = aps
        }
        return clean
    }

    static func handleNoNewInboxEmail(
        bestAttempt: UNMutableNotificationContent,
        hasFilteringEntitlement: Bool
    ) -> UNNotificationContent {
        if hasFilteringEntitlement {
            return UNNotificationContent()
        }
        return downgrade(bestAttempt, neutralBody: "Mailbox updated")
    }

    static func detectFilteringEntitlement(bundle: Bundle = .main) -> Bool {
        if let rawFlag = bundle.object(forInfoDictionaryKey: "FMNotificationFilteringEnabled") {
            if let boolFlag = rawFlag as? Bool {
                return boolFlag
            }
            if let stringFlag = rawFlag as? String {
                let normalized = stringFlag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalized == "yes" || normalized == "true" || normalized == "1" {
                    return true
                }
                if normalized == "no" || normalized == "false" || normalized == "0" {
                    return false
                }
            }
        }
        guard let profileURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profileURL),
              let entitlements = ProvisioningProfile.entitlements(in: data),
              let enabled = entitlements["com.apple.developer.usernotifications.filtering"] as? Bool
        else {
            return false
        }
        return enabled
    }

    static func fetchLatestInboxWithoutDatabase(
        accountId: String,
        client: JMAPClient,
        limit: Int = 5,
        maxBodyValueBytes: Int = 4096,
        now: Date = Date()
    ) async throws -> (emails: [EmailRecord], inboxUnreadCount: Int?) {
        let mailboxResp = try await client.getMailboxes(
            accountId: accountId,
            properties: ["id", "role", "unreadThreads", "unreadEmails"]
        )
        guard let inbox = mailboxResp.list.first(where: { $0.role == .inbox }) else {
            return ([], nil)
        }

        try Task.checkCancellation()

        let recentCutoff = now.addingTimeInterval(-300)
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let queryReq = EmailQueryRequest(
            accountId: accountId,
            filter: .condition(
                EmailFilterCondition(
                    inMailbox: inbox.id,
                    after: recentCutoff,
                    notKeyword: "$seen"
                )
            ),
            sort: [Comparator(property: "receivedAt", isAscending: false)],
            position: 0,
            limit: max(1, limit)
        )
        let queryCallId = try builder.add(method: "Email/query", arguments: queryReq)
        let idsRef = ResultReference(resultOf: queryCallId, name: "Email/query", path: "/ids")
        let getArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "properties": .array(SyncEmailProperties.nse.map { .string($0) }),
            "fetchTextBodyValues": .bool(true),
            "maxBodyValueBytes": .int(Int64(maxBodyValueBytes)),
        ]
        let getCallId = builder.addRaw(
            method: "Email/get",
            arguments: getArgs,
            references: ["ids": idsRef]
        )

        let response = try await client.execute(builder.build())
        try Task.checkCancellation()

        let getResp: GetResponse<Email> = try response.decodeResponse(
            GetResponse<Email>.self,
            forCallId: getCallId,
            expectedMethod: "Email/get"
        )

        let cutoffEpoch = recentCutoff.timeIntervalSince1970
        let records = getResp.list.compactMap { email -> EmailRecord? in
            var record = SyncRecordMapper.emailRecord(from: email, accountId: accountId, bodyFetched: false)
            record.bodyFetched = false
            record.needsFtsIndex = true
            guard record.isUnread, record.receivedAt >= cutoffEpoch else {
                return nil
            }
            return record
        }
        return (records, inbox.unreadThreads ?? inbox.unreadEmails)
    }
}
