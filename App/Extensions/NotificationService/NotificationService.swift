import CryptoKit
import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import SyncEngine
@preconcurrency import UserNotifications

/// Production Notification Service Extension for Fastermail.
///
/// Note: All extension-side RFC 8291 decryption and payload formatting helpers live in this file
/// because `Fastermail.xcodeproj` excludes `Extensions/NotificationService/NotificationService.swift`
/// explicitly from the main `Fastermail` app target's `syncedFolder` membership.
///
/// Safety & Privacy Invariants:
/// 1. Enforces a **20-second hard internal deadline** (inside Apple's 30s NSE window) and handles
///    `serviceExtensionTimeWillExpire()` so GRDB is ALWAYS suspended before exiting (`0xdead10cc` safe).
/// 2. Verifies & decrypts RFC 8291 (`aes128gcm`) ciphertext from push `userInfo` using the shared
///    App Group Keychain private key + `auth` secret; downgrades cleanly to `.passive` on decryption
///    failure (forged push via leaked webhook URL).
/// 3. Delegates bounded JMAP fetch (`limit: 5`, `maxBodyValueBytes: 4096`) to `SyncEngine.NSESyncHelper`
///    using single-connection `AppGroupDatabase.openForExtension()` with ZERO migrations, writing
///    rows with `needsFtsIndex = true` without advancing `sync_states`, updating `lastSuccessfulNSEWriteAt`,
///    and posting `DarwinNotifier.postDatabaseDidChange()`.
/// 4. On `StorageError.schemaVersionMismatch`, skips DB writes while still performing a bounded
///    read-only JMAP fetch to display the rich notification.
/// 5. Handles non-Inbox/Spam deliveries cleanly: suppresses when Apple's filtering entitlement is
///    present, or downgrades to `.passive` with neutral text when absent.
public final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    /// Hard internal deadline (20s) leaving 10s of headroom inside Apple's 30s NSE budget.
    private static let hardDeadline: Duration = .seconds(20)

    private struct DeliveryState: @unchecked Sendable {
        var contentHandler: ((UNNotificationContent) -> Void)?
        var bestAttemptContent: UNMutableNotificationContent?
        var activeHelper: NSESyncHelper?
        var workTask: Task<Void, Never>?
        var deadlineTask: Task<Void, Never>?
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

        // Start 20-second hard internal deadline timer before doing any I/O or network work.
        let deadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.hardDeadline)
                self?.expireAndDeliver()
            } catch {
                // Cancelled on normal completion.
            }
        }
        state.withLock { $0.deadlineTask = deadlineTask }

        let keychain = Self.makeResilientKeychain()
        let keyPair = try? NSERFC8291Crypto.loadKeyPair(keychain: keychain)
        let verification = NSEPayloadProcessor.verifyAlertPayload(
            userInfo: request.content.userInfo,
            keyPair: keyPair
        )

        let hasFilteringEntitlement = NSEPayloadProcessor.detectFilteringEntitlement()

        switch verification {
        case .forgeryOrInvalid:
            // Possible forged push via leaked webhook URL: downgrade cleanly instead of alerting loudly.
            let downgraded = NSEPayloadProcessor.downgrade(
                bestAttempt,
                neutralBody: "You may have new mail"
            )
            deliver(downgraded)
            return

        case .pushVerification:
            // Verification challenge should never interrupt the user.
            let suppressedOrDowngraded = NSEPayloadProcessor.handleNoNewInboxEmail(
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement
            )
            deliver(suppressedOrDowngraded)
            return

        case .verifiedStateChange, .truncatedFallback:
            break
        }

        guard let token = try? keychain.string(forKey: "fastmail.apiToken"),
              !token.isEmpty,
              let accountId = try? keychain.string(forKey: "fastmail.accountId"),
              !accountId.isEmpty
        else {
            deliver(bestAttempt)
            return
        }

        // If StateChange explicitly lists account IDs and none match our active account, downgrade cleanly.
        if case .verifiedStateChange(let changedAccounts) = verification,
           !changedAccounts.isEmpty,
           !changedAccounts.contains(accountId)
        {
            let content = NSEPayloadProcessor.handleNoNewInboxEmail(
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement
            )
            deliver(content)
            return
        }

        let sessionURL = (try? keychain.string(forKey: "fastmail.sessionURL"))
            .flatMap(URL.init(string:))
            ?? JMAPClientConfiguration.defaultFastmailSessionURL

        let client = JMAPClient(sessionURL: sessionURL, bearerToken: token)
        let helper = NSESyncHelper(accountId: accountId, client: client)

        state.withLock { $0.activeHelper = helper }

        let workTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // Guarantee SQLite WAL/SHM locks are always released before extension exits.
                NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
            }

            let finalContent = await self.processVerifiedPush(
                accountId: accountId,
                client: client,
                helper: helper,
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement
            )
            self.deliver(finalContent)
        }
        state.withLock { $0.workTask = workTask }
    }

    public override func serviceExtensionTimeWillExpire() {
        expireAndDeliver()
    }

    // MARK: - Bounded Fetch & Formatting Pipeline

    private func processVerifiedPush(
        accountId: String,
        client: JMAPClient,
        helper: NSESyncHelper,
        bestAttempt: UNMutableNotificationContent,
        hasFilteringEntitlement: Bool
    ) async -> UNNotificationContent {
        var fetchedEmails: [EmailRecord] = []
        var unreadCount: Int?

        do {
            let result = try await helper.syncNewInboxMessages()
            try Task.checkCancellation()
            fetchedEmails = result.fetchedEmails
            unreadCount = Self.readInboxUnreadCountForExtension(accountId: accountId)
        } catch StorageError.schemaVersionMismatch,
                StorageError.appGroupContainerUnavailable,
                SyncEngineError.mailboxNotFound {
            // Schema version mismatch or unavailable extension DB: skip DB write while STILL
            // performing a bounded read-only JMAP fetch to display the rich notification!
            do {
                let fallback = try await NSEPayloadProcessor.fetchLatestInboxWithoutDatabase(
                    accountId: accountId,
                    client: client,
                    limit: helper.configuration.nseFetchLimit,
                    maxBodyValueBytes: helper.configuration.nseMaxBodyValueBytes
                )
                fetchedEmails = fallback.emails
                unreadCount = fallback.inboxUnreadCount
            } catch {
                return bestAttempt
            }
        } catch is CancellationError {
            return bestAttempt
        } catch {
            // Transient network/JMAP failure: fall back cleanly to best-attempt content.
            return bestAttempt
        }

        guard let latest = fetchedEmails.first else {
            // No new Inbox email arrived (e.g. Sieve rule routed email to Junk or another folder).
            return NSEPayloadProcessor.handleNoNewInboxEmail(
                bestAttempt: bestAttempt,
                hasFilteringEntitlement: hasFilteringEntitlement
            )
        }

        return NSEPayloadProcessor.populateEmailNotification(
            bestAttempt,
            email: latest,
            accountId: accountId,
            inboxUnreadCount: unreadCount
        )
    }

    // MARK: - Expiration & Delivery (0xdead10cc Safe)

    private func expireAndDeliver() {
        let (helper, fallback, workTask, deadlineTask) = state.withLock {
            s -> (NSESyncHelper?, UNMutableNotificationContent?, Task<Void, Never>?, Task<Void, Never>?) in
            let current = (s.activeHelper, s.bestAttemptContent, s.workTask, s.deadlineTask)
            s.activeHelper = nil
            s.workTask = nil
            s.deadlineTask = nil
            return current
        }
        deadlineTask?.cancel()
        workTask?.cancel()
        helper?.handleExpiration()
        // Always post suspendNotification on expiration so GRDB releases all WAL/SHM locks before exit.
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        if let fallback {
            deliver(fallback)
        }
    }

    private func deliver(_ content: UNNotificationContent) {
        let (handler, workTask, deadlineTask) = state.withLock {
            s -> (((UNNotificationContent) -> Void)?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !s.delivered else { return (nil, nil, nil) }
            s.delivered = true
            let h = s.contentHandler
            let w = s.workTask
            let d = s.deadlineTask
            s.contentHandler = nil
            s.activeHelper = nil
            s.workTask = nil
            s.deadlineTask = nil
            return (h, w, d)
        }
        deadlineTask?.cancel()
        workTask?.cancel()
        // Ensure GRDB connections are suspended before handing control back to the OS.
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        handler?(content)
    }

    // MARK: - Extension-Safe Helpers

    /// Reads the updated Inbox unread thread count inside a short extension-safe `withExtensionAccess` scope
    /// (which balances `Database.resumeNotification` and `Database.suspendNotification`) and closes immediately.
    private static func readInboxUnreadCountForExtension(accountId: String) -> Int? {
        guard let db = try? AppGroupDatabase.openForExtension() else {
            return nil
        }
        defer {
            db.suspend()
            try? db.close()
        }
        return try? db.withExtensionAccess(postDarwinNotificationOnSuccess: false) { writer in
            try writer.read { db -> Int? in
                guard let inbox = try MailboxRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                    arguments: [accountId, StorageConstants.MailboxRole.inbox]
                ) else {
                    return nil
                }
                let summaryUnread = try Int.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*)
                        FROM thread_mailbox_summaries
                        WHERE accountId = ? AND mailboxId = ? AND isUnread = 1
                    """,
                    arguments: [accountId, inbox.id]
                )
                return summaryUnread ?? inbox.unreadThreads
            }
        }
    }

    private static func makeResilientKeychain() -> any KeychainStoring {
        let shared = SharedKeychain()
        do {
            _ = try shared.data(forKey: "__probe__")
            return shared
        } catch StorageError.keychainError(status: -34018) {
            return SharedKeychain(accessGroup: nil)
        } catch {
            return shared
        }
    }
}

// MARK: - Pure-CryptoKit RFC 8291 Decryption (Mirrored from App/Services/PushAndBackground/RFC8291Crypto.swift)

private struct NSERFC8291KeyPair: Equatable, Sendable {
    let privateKeyData: Data
    let publicKeyData: Data
    let authSecret: Data

    init(privateKeyData: Data, authSecret: Data) throws {
        guard authSecret.count == 16 else { throw NSERFC8291Error.invalidAuthSecret }
        guard let privateKey = try? P256.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData) else {
            throw NSERFC8291Error.invalidPrivateKey
        }
        let pub = privateKey.publicKey.x963Representation
        guard pub.count == 65, pub.first == 0x04 else {
            throw NSERFC8291Error.invalidPublicKey
        }
        self.privateKeyData = privateKey.rawRepresentation
        self.publicKeyData = pub
        self.authSecret = authSecret
    }
}

private enum NSERFC8291Error: Error, Sendable {
    case invalidPrivateKey
    case invalidPublicKey
    case invalidAuthSecret
    case invalidBase64
    case payloadTooShort
    case invalidRecordSize
    case invalidKeyIDLength
    case decryptionFailed
    case invalidPaddingDelimiter
    case trailingRecordsAfterFinal
}

private enum NSERFC8291Crypto: Sendable {
    private static let privateKeyKeychainKey = "push.rfc8291.privateKey"
    private static let authSecretKeychainKey = "push.rfc8291.authSecret"

    private static let saltLength = 16
    private static let recordSizeOffset = 16
    private static let keyIDLengthOffset = 20
    private static let keyIDOffset = 21
    private static let uncompressedP256KeyLength = 65
    private static let gcmTagLength = 16
    private static let minimumRecordSize: UInt32 = 18

    private static let webPushInfoPrefix = Data("WebPush: info".utf8) + Data([0x00])
    private static let cekInfo = Data("Content-Encoding: aes128gcm".utf8) + Data([0x00])
    private static let nonceInfo = Data("Content-Encoding: nonce".utf8) + Data([0x00])

    static func loadKeyPair(keychain: any KeychainStoring) throws -> NSERFC8291KeyPair? {
        guard let privateKeyData = try keychain.data(forKey: privateKeyKeychainKey),
              let authSecret = try keychain.data(forKey: authSecretKeychainKey)
        else {
            return nil
        }
        return try NSERFC8291KeyPair(privateKeyData: privateKeyData, authSecret: authSecret)
    }

    static func decrypt(encodedPayload: String, keyPair: NSERFC8291KeyPair) throws -> Data {
        guard let rawPayload = decodeBase64Flexible(encodedPayload) else {
            throw NSERFC8291Error.invalidBase64
        }
        return try decrypt(
            payload: rawPayload,
            privateKeyData: keyPair.privateKeyData,
            authSecret: keyPair.authSecret
        )
    }

    static func decrypt(
        payload: Data,
        privateKeyData: Data,
        authSecret: Data
    ) throws -> Data {
        guard authSecret.count == 16 else { throw NSERFC8291Error.invalidAuthSecret }
        guard let uaPrivateKey = try? P256.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData) else {
            throw NSERFC8291Error.invalidPrivateKey
        }
        guard payload.count >= keyIDOffset else {
            throw NSERFC8291Error.payloadTooShort
        }

        let bytes = [UInt8](payload)
        let salt = Data(bytes[0..<saltLength])
        let recordSize: UInt32 =
            (UInt32(bytes[recordSizeOffset]) << 24) |
            (UInt32(bytes[recordSizeOffset + 1]) << 16) |
            (UInt32(bytes[recordSizeOffset + 2]) << 8) |
            UInt32(bytes[recordSizeOffset + 3])

        guard recordSize >= minimumRecordSize else {
            throw NSERFC8291Error.invalidRecordSize
        }

        let keyIDLength = Int(bytes[keyIDLengthOffset])
        guard keyIDLength == uncompressedP256KeyLength else {
            throw NSERFC8291Error.invalidKeyIDLength
        }

        let bodyOffset = keyIDOffset + keyIDLength
        guard bytes.count >= bodyOffset + gcmTagLength + 1 else {
            throw NSERFC8291Error.payloadTooShort
        }

        let asPublicData = Data(bytes[keyIDOffset..<bodyOffset])
        guard asPublicData.first == 0x04,
              let asPublicKey = try? P256.KeyAgreement.PublicKey(x963Representation: asPublicData)
        else {
            throw NSERFC8291Error.invalidPublicKey
        }

        let uaPublicData = uaPrivateKey.publicKey.x963Representation
        let sharedSecret: SharedSecret
        do {
            sharedSecret = try uaPrivateKey.sharedSecretFromKeyAgreement(with: asPublicKey)
        } catch {
            throw NSERFC8291Error.decryptionFailed
        }

        var keyInfo = Data()
        keyInfo.reserveCapacity(webPushInfoPrefix.count + uaPublicData.count + asPublicData.count)
        keyInfo.append(webPushInfoPrefix)
        keyInfo.append(uaPublicData)
        keyInfo.append(asPublicData)

        let ikm = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: authSecret,
            sharedInfo: keyInfo,
            outputByteCount: 32
        )
        let cek = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: cekInfo,
            outputByteCount: 16
        )
        let nonceKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: nonceInfo,
            outputByteCount: 12
        )
        let baseNonce = nonceKey.withUnsafeBytes { Data($0) }

        let recordSizeInt = Int(recordSize)
        var offset = bodyOffset
        var seqNo: UInt64 = 0
        var plaintext = Data()
        var sawFinalRecord = false

        while offset < bytes.count {
            if sawFinalRecord {
                throw NSERFC8291Error.trailingRecordsAfterFinal
            }
            let remaining = bytes.count - offset
            let chunkLen = min(recordSizeInt, remaining)
            guard chunkLen > gcmTagLength else {
                throw NSERFC8291Error.payloadTooShort
            }

            let ciphertextEnd = offset + chunkLen - gcmTagLength
            let ciphertext = Data(bytes[offset..<ciphertextEnd])
            let tag = Data(bytes[ciphertextEnd..<(offset + chunkLen)])
            let nonceData = xorNonce(baseNonce, sequenceNumber: seqNo)

            let decryptedRecord: Data
            do {
                let nonce = try AES.GCM.Nonce(data: nonceData)
                let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                decryptedRecord = try AES.GCM.open(sealedBox, using: cek)
            } catch {
                throw NSERFC8291Error.decryptionFailed
            }

            var end = decryptedRecord.count - 1
            while end >= 0 && decryptedRecord[end] == 0x00 {
                end -= 1
            }
            guard end >= 0 else {
                throw NSERFC8291Error.invalidPaddingDelimiter
            }
            let delimiter = decryptedRecord[end]
            let isLastSlice = (offset + chunkLen) == bytes.count

            if delimiter == 0x02 {
                guard isLastSlice else { throw NSERFC8291Error.trailingRecordsAfterFinal }
                sawFinalRecord = true
            } else if delimiter == 0x01 {
                guard !isLastSlice else { throw NSERFC8291Error.invalidPaddingDelimiter }
            } else {
                throw NSERFC8291Error.invalidPaddingDelimiter
            }

            if end > 0 {
                plaintext.append(decryptedRecord.subdata(in: 0..<end))
            }

            offset += chunkLen
            seqNo += 1
        }

        guard sawFinalRecord else {
            throw NSERFC8291Error.invalidPaddingDelimiter
        }
        return plaintext
    }

    private static func xorNonce(_ baseNonce: Data, sequenceNumber: UInt64) -> Data {
        guard sequenceNumber != 0 else { return baseNonce }
        var result = [UInt8](baseNonce)
        for i in 0..<8 {
            let shift = (7 - i) * 8
            result[4 + i] ^= UInt8((sequenceNumber >> shift) & 0xff)
        }
        return Data(result)
    }

    private static func decodeBase64Flexible(_ string: String) -> Data? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var normalized = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }
}

// MARK: - Payload Verification, DB-Free Fallback & Notification Formatting

private enum NSEVerificationOutcome: Equatable, Sendable {
    case verifiedStateChange(accountIds: Set<String>)
    case truncatedFallback
    case pushVerification
    case forgeryOrInvalid
}

private enum NSEPayloadProcessor: Sendable {
    static let emailCategoryIdentifier = "EMAIL_NOTIFICATION"

    static func verifyAlertPayload(
        userInfo: [AnyHashable: Any],
        keyPair: NSERFC8291KeyPair?
    ) -> NSEVerificationOutcome {
        let fm = userInfo["fm"] as? [AnyHashable: Any]

        if let truncated = fm?["truncated"] as? Bool, truncated {
            return .truncatedFallback
        }

        let ciphertext =
            (fm?["ciphertext"] as? String) ??
            (fm?["payload"] as? String) ??
            (userInfo["ciphertext"] as? String) ??
            (userInfo["payload"] as? String)

        guard let ciphertext, !ciphertext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let keyPair,
              let plaintext = try? NSERFC8291Crypto.decrypt(encodedPayload: ciphertext, keyPair: keyPair),
              let json = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let type = json["@type"] as? String
        else {
            return .forgeryOrInvalid
        }

        switch type {
        case "PushVerification":
            return .pushVerification
        case "StateChange":
            let changed = json["changed"] as? [String: Any] ?? [:]
            return .verifiedStateChange(accountIds: Set(changed.keys))
        default:
            return .forgeryOrInvalid
        }
    }

    static func downgrade(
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

    static func populateEmailNotification(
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
        if let plistFlag = bundle.object(forInfoDictionaryKey: "FMNotificationFilteringEnabled") as? Bool,
           plistFlag
        {
            return true
        }
        guard let profileURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profileURL),
              let raw = String(data: data, encoding: .isoLatin1),
              let startRange = raw.range(of: "<?xml"),
              let endRange = raw.range(of: "</plist>", range: startRange.lowerBound..<raw.endIndex),
              let plistData = raw[startRange.lowerBound..<endRange.upperBound].data(using: .utf8),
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

    static func fetchLatestInboxWithoutDatabase(
        accountId: String,
        client: JMAPClient,
        limit: Int = 5,
        maxBodyValueBytes: Int = 4096
    ) async throws -> (emails: [EmailRecord], inboxUnreadCount: Int?) {
        let mailboxResp = try await client.getMailboxes(
            accountId: accountId,
            properties: ["id", "role", "unreadThreads", "unreadEmails"]
        )
        guard let inbox = mailboxResp.list.first(where: { $0.role == .inbox }) else {
            return ([], nil)
        }

        try Task.checkCancellation()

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
