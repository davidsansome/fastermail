import Foundation
import JMAPClient
import Storage
import SyncEngine
@preconcurrency import UserNotifications

/// Outcome of verifying an incoming APNs alert push payload's RFC 8291 ciphertext.
public enum NSEPushVerificationResult: Equatable, Sendable {
    /// Decrypted and authenticated a valid JMAP `StateChange` payload with non-empty `changed` map.
    case verifiedStateChange(accountIds: Set<String>)
    /// Payload carried `fm.truncated == true` without authenticated ciphertext; MUST NOT bypass forgery checks.
    case unauthenticatedTruncated
    /// Decrypted a JMAP `PushVerification` payload (not a user-facing email alert).
    case pushVerification
    /// Ciphertext was missing, corrupted, wrong key, tampered tag, or invalid JSON (possible forged push).
    case forgeryOrInvalid(reason: String)
}

/// Pure, testable NSE push verification, DB-free fallback fetch, and notification content formatting
/// helpers mirrored between `App/Services/PushAndBackground/` and `App/Extensions/NotificationService/`.
public enum NSEPushContentFormatter: Sendable {
    public static let emailCategoryIdentifier = "EMAIL_NOTIFICATION"

    /// Verifies and decrypts RFC 8291 ciphertext from an APNs `userInfo` dictionary.
    ///
    /// Supports both the Worker's nested `fm.ciphertext` / `fm.payload` / `fm.truncated` wire format
    /// (`cloud/fastermail-worker/src/apnsSender.ts`) and top-level `ciphertext` / `payload` keys.
    public static func verifyAlertPayload(
        userInfo: [AnyHashable: Any],
        keyPair: RFC8291KeyPair?
    ) -> NSEPushVerificationResult {
        let fm = userInfo["fm"] as? [AnyHashable: Any]

        if let truncated = fm?["truncated"] as? Bool, truncated {
            return .unauthenticatedTruncated
        }

        let ciphertext =
            (fm?["ciphertext"] as? String) ??
            (fm?["payload"] as? String) ??
            (userInfo["ciphertext"] as? String) ??
            (userInfo["payload"] as? String)

        guard let ciphertext, !ciphertext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .forgeryOrInvalid(reason: "Missing encrypted RFC 8291 payload")
        }

        guard let keyPair else {
            return .forgeryOrInvalid(reason: "Missing RFC 8291 decryption keypair in Keychain")
        }

        let plaintext: Data
        do {
            plaintext = try RFC8291Crypto.decrypt(encodedPayload: ciphertext, keyPair: keyPair)
        } catch {
            return .forgeryOrInvalid(reason: error.localizedDescription)
        }

        guard let json = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let type = json["@type"] as? String
        else {
            return .forgeryOrInvalid(reason: "Decrypted payload is not valid JMAP JSON")
        }

        switch type {
        case "PushVerification":
            return .pushVerification
        case "StateChange":
            guard let changed = json["changed"] as? [String: Any], !changed.isEmpty else {
                return .forgeryOrInvalid(reason: "StateChange payload has empty changed map")
            }
            return .verifiedStateChange(accountIds: Set(changed.keys))
        default:
            return .forgeryOrInvalid(reason: "Unexpected JMAP push @type '\(type)'")
        }
    }

    /// Downgrades a notification cleanly on a fresh mutable copy when decryption fails
    /// (possible forged push via leaked URL) or when a non-Inbox/Spam delivery occurs without
    /// Apple's notification filtering entitlement. Strips all untrusted `userInfo` keys.
    public static func downgrade(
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

    /// Populates rich email notification fields on a fresh mutable copy from the newest fetched
    /// Inbox `EmailRecord`, stripping untrusted APNs `userInfo` keys before writing verified IDs.
    public static func populateEmailNotification(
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
        copy.categoryIdentifier = emailCategoryIdentifier
        copy.interruptionLevel = .active
        if let inboxUnreadCount {
            copy.badge = NSNumber(value: max(0, inboxUnreadCount))
        }

        var updatedUserInfo = sanitizedBaseUserInfo(from: copy.userInfo)
        updatedUserInfo["threadId"] = email.threadId
        updatedUserInfo["emailId"] = email.id
        updatedUserInfo["accountId"] = accountId
        copy.userInfo = updatedUserInfo
        return copy
    }

    private static func sanitizedBaseUserInfo(from userInfo: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var clean: [AnyHashable: Any] = [:]
        if let aps = userInfo["aps"] {
            clean["aps"] = aps
        }
        return clean
    }

    /// Handles the non-Inbox / Spam case (zero new Inbox messages fetched):
    /// - If Apple's `com.apple.developer.usernotifications.filtering` entitlement is present,
    ///   returns an empty `UNNotificationContent()` to suppress the alert completely.
    /// - Otherwise, downgrades to passive/neutral so it does not interrupt the user loudly.
    public static func handleNoNewInboxEmail(
        bestAttempt: UNMutableNotificationContent,
        hasFilteringEntitlement: Bool
    ) -> UNNotificationContent {
        if hasFilteringEntitlement {
            return UNNotificationContent()
        }
        return downgrade(bestAttempt, neutralBody: "Mailbox updated")
    }

    /// Detects whether the current bundle carries `com.apple.developer.usernotifications.filtering`
    /// via the `FMNotificationFilteringEnabled` Info.plist flag (preferred for TestFlight/App Store
    /// builds where `embedded.mobileprovision` is stripped) or embedded provisioning profile fallback.
    public static func detectFilteringEntitlement(bundle: Bundle = .main) -> Bool {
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
              let data = try? Data(contentsOf: profileURL)
        else {
            return false
        }
        return parseFilteringEntitlement(fromProvisioningProfileData: data)
    }

    /// Parses `com.apple.developer.usernotifications.filtering` from raw `.mobileprovision` data.
    public static func parseFilteringEntitlement(fromProvisioningProfileData data: Data) -> Bool {
        guard let raw = String(data: data, encoding: .isoLatin1),
              let startRange = raw.range(of: "<?xml"),
              let endRange = raw.range(of: "</plist>", range: startRange.lowerBound..<raw.endIndex)
        else {
            return false
        }
        let xmlSubstring = raw[startRange.lowerBound..<endRange.upperBound]
        guard let plistData = xmlSubstring.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let enabled = entitlements["com.apple.developer.usernotifications.filtering"] as? Bool
        else {
            return false
        }
        return enabled
    }

    /// DB-free bounded JMAP fallback used when `AppGroupDatabase.openForExtension()` fails on an
    /// authenticated push (so the NSE skips DB writes while STILL displaying genuinely new unseen
    /// Inbox mail). Strictly bounded with `after: now - 300s` and `notKeyword: "$seen"` so old
    /// Inbox emails are never loudly re-announced on Junk or non-Inbox deliveries.
    public static func fetchLatestInboxWithoutDatabase(
        accountId: String,
        client: JMAPClient,
        limit: Int = 5,
        maxBodyValueBytes: Int = 4096,
        now: Date = Date()
    ) async throws -> (emails: [EmailRecord], inboxUnreadCount: Int?) {
        // Step 1: Discover Inbox mailbox id and unread count.
        let mailboxResp = try await client.getMailboxes(
            accountId: accountId,
            properties: ["id", "role", "unreadThreads", "unreadEmails"]
        )
        guard let inbox = mailboxResp.list.first(where: {
            $0.role == .inbox
        }) else {
            return ([], nil)
        }

        try Task.checkCancellation()

        // Step 2: Single batched bounded Email/query (recent + unseen only) -> Email/get(maxBodyValueBytes:)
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
            // Defense-in-depth: never announce already-read or stale Inbox mail on fallback.
            guard record.isUnread, record.receivedAt >= cutoffEpoch else {
                return nil
            }
            return record
        }
        return (records, inbox.unreadThreads ?? inbox.unreadEmails)
    }
}
