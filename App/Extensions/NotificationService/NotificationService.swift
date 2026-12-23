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
        case loaded(NSERFC8291KeyPair)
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

        let keychain = Self.makeResilientKeychain()
        let keyPairLoad: KeyPairLoadOutcome
        do {
            if let loaded = try NSERFC8291Crypto.loadKeyPair(keychain: keychain) {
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

        guard let token = try? keychain.string(forKey: "fastmail.apiToken"),
              !token.isEmpty,
              let accountId = try? keychain.string(forKey: "fastmail.accountId"),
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

        let sessionURL = (try? keychain.string(forKey: "fastmail.sessionURL"))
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
            if try Self.makeResilientKeychain().string(forKey: "fastmail.accountId") != accountId {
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

    // MARK: - Extension-Safe Helpers

    private static func makeResilientKeychain() -> any KeychainStoring {
        let shared = SharedKeychain()
        #if DEBUG
        do {
            _ = try shared.data(forKey: "__probe__")
            return shared
        } catch StorageError.keychainError(status: -34018) {
            return SharedKeychain(accessGroup: nil)
        } catch {
            return shared
        }
        #else
        return shared
        #endif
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
    case payloadTooLarge
    case invalidRecordSize
    case invalidKeyIDLength
    case decryptionFailed
    case invalidPaddingDelimiter
    case trailingRecordsAfterFinal
}

private enum NSERFC8291Crypto: Sendable {
    private static let privateKeyKeychainKey = "push.rfc8291.privateKey"
    private static let authSecretKeychainKey = "push.rfc8291.authSecret"

    private static let maxPayloadBytes = 4200
    private static let maxEncodedPayloadLength = ((maxPayloadBytes + 2) / 3) * 4 + 4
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
        let trimmed = encodedPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maxEncodedPayloadLength else {
            throw NSERFC8291Error.payloadTooLarge
        }
        guard let rawPayload = decodeBase64Flexible(trimmed) else {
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
        guard payload.count <= maxPayloadBytes else {
            throw NSERFC8291Error.payloadTooLarge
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
    case unauthenticatedTruncated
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
            return .unauthenticatedTruncated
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

    /// A notification the extension adds itself. No sound, and no banner of its own in the foreground
    /// (`fmQuiet`): the push's notification alerts for the batch.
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
            content.userInfo = ["accountId": accountId, "openInbox": "1", "cutoff": newest.receivedAt]
            content.badge = inboxUnreadCount.map { NSNumber(value: max(0, $0)) }
        }
        content.userInfo["fmQuiet"] = "1"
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
