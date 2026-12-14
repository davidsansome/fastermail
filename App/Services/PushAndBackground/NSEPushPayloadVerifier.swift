import Foundation
import JMAPClient
import Storage
import SyncEngine
@preconcurrency import UserNotifications

/// Outcome of verifying an incoming APNs alert push payload's RFC 8291 ciphertext.
public enum NSEPushVerificationResult: Equatable, Sendable {
    /// Decrypted and authenticated a valid JMAP `StateChange` payload.
    case verifiedStateChange(accountIds: Set<String>)
    /// Worker truncated >4KB ciphertext (`fm.truncated == true`); verify via bounded JMAP fetch.
    case truncatedFallback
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
            return .truncatedFallback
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
            let changed = json["changed"] as? [String: Any] ?? [:]
            return .verifiedStateChange(accountIds: Set(changed.keys))
        default:
            return .forgeryOrInvalid(reason: "Unexpected JMAP push @type '\(type)'")
        }
    }

    /// Downgrades a notification cleanly when decryption fails (possible forged push via leaked URL)
    /// or when a non-Inbox/Spam delivery occurs without Apple's notification filtering entitlement.
    public static func downgrade(
        _ content: UNMutableNotificationContent,
        neutralBody: String
    ) -> UNMutableNotificationContent {
        content.title = "Fastermail"
        content.subtitle = ""
        content.body = neutralBody
        content.sound = nil
        content.categoryIdentifier = ""
        content.interruptionLevel = .passive
        content.relevanceScore = 0
        return content
    }

    /// Populates rich email notification fields from the newest fetched Inbox `EmailRecord`.
    public static func populateEmailNotification(
        _ content: UNMutableNotificationContent,
        email: EmailRecord,
        accountId: String,
        inboxUnreadCount: Int?
    ) -> UNMutableNotificationContent {
        let sender = email.parsedFrom.first?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        content.title = (sender?.isEmpty == false) ? sender! : "New Message"

        let trimmedSubject = email.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        content.subtitle = trimmedSubject.isEmpty ? "(No Subject)" : trimmedSubject

        let preview = email.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preview.isEmpty {
            content.body = preview
        } else if let text = email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            content.body = String(text.prefix(200))
        } else {
            content.body = "New message"
        }

        content.threadIdentifier = email.threadId
        content.categoryIdentifier = emailCategoryIdentifier
        content.interruptionLevel = .active
        if let inboxUnreadCount {
            content.badge = NSNumber(value: max(0, inboxUnreadCount))
        }

        var updatedUserInfo = content.userInfo
        updatedUserInfo["threadId"] = email.threadId
        updatedUserInfo["emailId"] = email.id
        updatedUserInfo["accountId"] = accountId
        content.userInfo = updatedUserInfo
        return content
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
    /// in its embedded provisioning profile or Info.plist flag.
    public static func detectFilteringEntitlement(bundle: Bundle = .main) -> Bool {
        if let plistFlag = bundle.object(forInfoDictionaryKey: "FMNotificationFilteringEnabled") as? Bool,
           plistFlag
        {
            return true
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

    /// DB-free bounded JMAP fallback used when `AppGroupDatabase.openForExtension()` fails with
    /// `StorageError.schemaVersionMismatch` (so the NSE skips DB writes while STILL displaying the
    /// fetched notification with sender, subject, preview, and unread badge!).
    public static func fetchLatestInboxWithoutDatabase(
        accountId: String,
        client: JMAPClient,
        limit: Int = 5,
        maxBodyValueBytes: Int = 4096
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

        // Step 2: Single batched bounded Email/query -> Email/get(maxBodyValueBytes:)
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])
        let queryReq = EmailQueryRequest(
            accountId: accountId,
            filter: .condition(EmailFilterCondition(inMailbox: inbox.id)),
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

        let records = getResp.list.map { email in
            var record = SyncRecordMapper.emailRecord(from: email, accountId: accountId, bodyFetched: false)
            record.bodyFetched = false
            record.needsFtsIndex = true
            return record
        }
        return (records, inbox.unreadThreads ?? inbox.unreadEmails)
    }
}
