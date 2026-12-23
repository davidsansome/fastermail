import CryptoKit
import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import SyncEngine
import Testing
@preconcurrency import UserNotifications
@testable import Fastermail

// MARK: - Thread-Safe Mock URLProtocol for Worker + JMAP Integration Tests

private final class PushTestURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlers = Mutex<[String: Handler]>([:])

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host.lowercased()] = handler }
    }

    static func unregister(host: String) {
        handlers.withLock { _ = $0.removeValue(forKey: host.lowercased()) }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PushTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host?.lowercased(),
              let handler = Self.handlers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        // URLProtocol can deliver POST bodies via httpBodyStream instead of httpBody.
        var normalizedRequest = request
        if normalizedRequest.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 {
                    data.append(buffer, count: count)
                } else {
                    break
                }
            }
            normalizedRequest.httpBody = data
        }

        do {
            let (response, data) = try handler(normalizedRequest)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func hexToData(_ hex: String) -> Data {
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        let byte = UInt8(hex[index..<next], radix: 16)!
        data.append(byte)
        index = next
    }
    return data
}

// MARK: - Suite

@Suite("Push, RFC 8291, Background & NSE Tests")
struct PushAndNSETests {

    // MARK: 1. RFC 8291 Keygen, FakeJMAPServer Interop & Forgery Detection

    @Test("RFC 8291 keypair generation, Keychain round-trip, and FakeJMAPServer webpush.ts interop")
    func rfc8291KeygenAndWebPushTSInterop() throws {
        // 1. Keypair generation & shared Keychain persistence
        let keychain = InMemoryKeychain()
        let generated = try RFC8291Crypto.loadOrGenerateKeyPair(keychain: keychain)
        #expect(generated.privateKeyData.count == 32)
        #expect(generated.publicKeyData.count == 65)
        #expect(generated.publicKeyData.first == 0x04)
        #expect(generated.authSecret.count == 16)
        #expect(!generated.p256dhBase64URL.contains("+"))
        #expect(!generated.p256dhBase64URL.contains("/"))
        #expect(!generated.p256dhBase64URL.contains("="))

        let reloaded = try RFC8291Crypto.loadOrGenerateKeyPair(keychain: keychain)
        #expect(reloaded == generated)

        // 2. Real cross-language vector encrypted by `Tools/FakeJMAPServer/src/webpush.ts`
        let uaPriv = hexToData("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")
        let auth = hexToData("a1a2a3a4a5a6a7a8b1b2b3b4b5b6b7b8")
        let keyPair = try RFC8291KeyPair(privateKeyData: uaPriv, authSecret: auth)

        #expect(keyPair.p256dhBase64URL == "BFFcPW6545a5BNP-yn9U_c0MwemXvzddylFa0KbDtANfRTa-OlDzGPv5pUdZAqIhUCvvDVfgjFOyzApW8X2fk1Q")
        #expect(keyPair.authBase64URL == "oaKjpKWmp6ixsrO0tba3uA")

        let expectedPlaintext = #"{"@type":"StateChange","changed":{"acc-1":{"EmailDelivery":"e42"}}}"#
        let vectorBase64 = "9SbMUfShvNRLwntrFYFsiQAAEABBBG6FDiZdsDGbhCTtf4Ol6J4lS2m8JiwHfdqGLUgFGuqS0SnxGe0dq/ZHthlVZXTriRJ+1aNULS50pqyApab8GJvUVTYoPjBF7wVfRUFGvOUBA4LtW05JI0wEnYt83DbIsmO0AiOcO9m4r429TA5CDm17HgQNsOTbPgZk2HUAxEKNajezT1sHEQdec03n7Ph0E/9jNX0="
        let vectorBase64URL = "9SbMUfShvNRLwntrFYFsiQAAEABBBG6FDiZdsDGbhCTtf4Ol6J4lS2m8JiwHfdqGLUgFGuqS0SnxGe0dq_ZHthlVZXTriRJ-1aNULS50pqyApab8GJvUVTYoPjBF7wVfRUFGvOUBA4LtW05JI0wEnYt83DbIsmO0AiOcO9m4r429TA5CDm17HgQNsOTbPgZk2HUAxEKNajezT1sHEQdec03n7Ph0E_9jNX0"

        let decryptedFromB64 = try RFC8291Crypto.decrypt(encodedPayload: vectorBase64, keyPair: keyPair)
        #expect(String(data: decryptedFromB64, encoding: .utf8) == expectedPlaintext)

        let decryptedFromB64URL = try RFC8291Crypto.decrypt(encodedPayload: vectorBase64URL, keyPair: keyPair)
        #expect(String(data: decryptedFromB64URL, encoding: .utf8) == expectedPlaintext)

        // 3. Pure Swift CryptoKit encrypt -> decrypt round-trip
        let sample = Data(#"{"@type":"PushVerification","pushSubscriptionId":"ps-1","verificationCode":"verify-abc123"}"#.utf8)
        let encrypted = try RFC8291Crypto.encrypt(
            plaintext: sample,
            recipientPublicKeyData: generated.publicKeyData,
            authSecret: generated.authSecret
        )
        let roundTripped = try RFC8291Crypto.decrypt(payload: encrypted, keyPair: generated)
        #expect(roundTripped == sample)
    }

    @Test("Tampered RFC 8291 ciphertext is rejected and NSE downgrades forged alert push")
    func tamperedCiphertextAndForgedPushDowngrade() throws {
        let keyPair = RFC8291Crypto.generateKeyPair()
        let wrongKeyPair = RFC8291Crypto.generateKeyPair()

        let plaintext = Data(#"{"@type":"StateChange","changed":{"acc-1":{"EmailDelivery":"e99"}}}"#.utf8)
        var encrypted = try RFC8291Crypto.encrypt(
            plaintext: plaintext,
            recipientPublicKeyData: keyPair.publicKeyData,
            authSecret: keyPair.authSecret
        )

        // Valid encrypted payload in Worker `fm.ciphertext` format verifies cleanly.
        let validUserInfo: [AnyHashable: Any] = [
            "fm": [
                "v": 1,
                "kind": "alert",
                "ciphertext": encrypted.base64EncodedString(),
                "contentEncoding": "aes128gcm",
            ]
        ]
        #expect(
            NSEPushContentFormatter.verifyAlertPayload(userInfo: validUserInfo, keyPair: keyPair)
                == .verifiedStateChange(accountIds: ["acc-1"])
        )

        // Wrong recipient key fails authentication.
        #expect(throws: RFC8291CryptoError.decryptionFailed) {
            _ = try RFC8291Crypto.decrypt(payload: encrypted, keyPair: wrongKeyPair)
        }

        // Flip a single bit in the GCM authentication tag.
        encrypted[encrypted.count - 1] ^= 0x01
        #expect(throws: RFC8291CryptoError.decryptionFailed) {
            _ = try RFC8291Crypto.decrypt(payload: encrypted, keyPair: keyPair)
        }

        // NSE verifier flags tampered payload as forgery & downgrades content cleanly.
        let forgedUserInfo: [AnyHashable: Any] = [
            "fm": [
                "v": 1,
                "kind": "alert",
                "ciphertext": encrypted.base64EncodedString(),
            ]
        ]
        let forgedResult = NSEPushContentFormatter.verifyAlertPayload(userInfo: forgedUserInfo, keyPair: keyPair)
        if case .forgeryOrInvalid = forgedResult {
            let content = UNMutableNotificationContent()
            content.title = "Loud Alert"
            content.body = "Spoofed"
            content.sound = .default
            content.categoryIdentifier = "EMAIL_NOTIFICATION"

            let downgraded = NSEPushContentFormatter.downgrade(content, neutralBody: "You may have new mail")
            #expect(downgraded.interruptionLevel == .passive)
            #expect(downgraded.relevanceScore == 0)
            #expect(downgraded.sound == nil)
            #expect(downgraded.title == "Fastermail")
            #expect(downgraded.body == "You may have new mail")
            #expect(downgraded.categoryIdentifier.isEmpty)
        } else {
            Issue.record("Expected .forgeryOrInvalid for tampered ciphertext, got \(forgedResult)")
        }

        // Truncated >4KB Worker payload is treated as UNAUTHENTICATED (never skips forgery checks).
        let truncatedUserInfo: [AnyHashable: Any] = [
            "fm": ["v": 1, "kind": "alert", "truncated": true]
        ]
        #expect(
            NSEPushContentFormatter.verifyAlertPayload(userInfo: truncatedUserInfo, keyPair: keyPair)
                == .unauthenticatedTruncated
        )

        // StateChange with empty `changed` map is rejected as invalid/forgery.
        let emptyChangedPlaintext = Data(#"{"@type":"StateChange","changed":{}}"#.utf8)
        let emptyChangedEnc = try RFC8291Crypto.encrypt(
            plaintext: emptyChangedPlaintext,
            recipientPublicKeyData: keyPair.publicKeyData,
            authSecret: keyPair.authSecret
        )
        let emptyChangedResult = NSEPushContentFormatter.verifyAlertPayload(
            userInfo: ["fm": ["ciphertext": emptyChangedEnc.base64EncodedString()]],
            keyPair: keyPair
        )
        if case .forgeryOrInvalid = emptyChangedResult {
            // expected
        } else {
            Issue.record("Expected .forgeryOrInvalid for empty StateChange changed map, got \(emptyChangedResult)")
        }

        // Oversized RFC 8291 payloads (> 4200 bytes) are rejected before decryption.
        let hugePayload = Data(repeating: 0xAA, count: RFC8291Crypto.maxPayloadBytes + 1)
        #expect(throws: RFC8291CryptoError.payloadTooLarge) {
            _ = try RFC8291Crypto.decrypt(payload: hugePayload, keyPair: keyPair)
        }
    }

    @Test("NSE rich notification formatting and non-Inbox downgrade vs filtering entitlement suppression")
    func nseRichFormattingAndNonInboxHandling() throws {
        let email = EmailRecord(
            accountId: "acc-1",
            id: "em-501",
            threadId: "th-501",
            receivedAt: 1_750_000_000,
            subject: "Quarterly Roadmap",
            fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice Rivera", email: "alice@example.com")]),
            preview: "Attached is the Q3 roadmap summary.",
            keywordsJson: "{}",
            mailboxIdsJson: #"{"mb-inbox":true}"#
        )

        let original = UNMutableNotificationContent()
        original.title = "Generic"
        original.userInfo = [
            "aps": ["mutable-content": 1],
            "emailId": "attacker-spoofed-email",
            "threadId": "attacker-spoofed-thread",
            "evilKey": "should-be-stripped",
        ]

        let rich = NSEPushContentFormatter.populateEmailNotification(
            original,
            email: email,
            accountId: "acc-1",
            inboxUnreadCount: 7
        )
        // Original fallback content must NEVER be mutated in place.
        #expect(original.title == "Generic")
        #expect(rich.title == "Alice Rivera")
        #expect(rich.subtitle == "Quarterly Roadmap")
        #expect(rich.body == "Attached is the Q3 roadmap summary.")
        #expect(rich.threadIdentifier == "th-501")
        #expect(rich.categoryIdentifier == "EMAIL_NOTIFICATION")
        #expect(rich.badge == NSNumber(value: 7))
        #expect(rich.userInfo["threadId"] as? String == "th-501")
        #expect(rich.userInfo["emailId"] as? String == "em-501")
        #expect(rich.userInfo["accountId"] as? String == "acc-1")
        #expect(rich.userInfo["evilKey"] == nil)
        #expect(rich.userInfo["aps"] != nil)
        #expect(rich.interruptionLevel == .active)

        // Downgrade also strips untrusted attacker userInfo keys without mutating original.
        let downgraded = NSEPushContentFormatter.handleNoNewInboxEmail(
            bestAttempt: original,
            hasFilteringEntitlement: false
        )
        #expect(original.title == "Generic")
        #expect(downgraded.interruptionLevel == .passive)
        #expect(downgraded.relevanceScore == 0)
        #expect(downgraded.body == "Mailbox updated")
        #expect(downgraded.sound == nil)
        #expect(downgraded.userInfo["emailId"] == nil)
        #expect(downgraded.userInfo["threadId"] == nil)
        #expect(downgraded.userInfo["evilKey"] == nil)

        // With Apple filtering entitlement -> empty content suppresses delivery
        let suppressed = NSEPushContentFormatter.handleNoNewInboxEmail(
            bestAttempt: UNMutableNotificationContent(),
            hasFilteringEntitlement: true
        )
        #expect(suppressed.title.isEmpty)
        #expect(suppressed.body.isEmpty)
    }

    @Test("APNs environment and filtering entitlement parsing from provisioning profile XML")
    func provisioningProfileEntitlementParsing() {
        let devProfile = """
        CMS-HEADER<?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Entitlements</key><dict>
        <key>aps-environment</key><string>development</string>
        <key>com.apple.developer.usernotifications.filtering</key><true/>
        </dict></dict></plist>CMS-FOOTER
        """
        let devData = Data(devProfile.utf8)
        #expect(APNsEnvironment.parse(fromProvisioningProfileData: devData) == .sandbox)
        #expect(NSEPushContentFormatter.parseFilteringEntitlement(fromProvisioningProfileData: devData) == true)

        let prodProfile = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Entitlements</key><dict>
        <key>aps-environment</key><string>production</string>
        </dict></dict></plist>
        """
        let prodData = Data(prodProfile.utf8)
        #expect(APNsEnvironment.parse(fromProvisioningProfileData: prodData) == .production)
        #expect(NSEPushContentFormatter.parseFilteringEntitlement(fromProvisioningProfileData: prodData) == false)
    }

    // MARK: 2. Two-Step Zero-Knowledge Push Registration, Verification, Renewal & Rotation

    @Test("Two-step zero-knowledge push registration, verification, proactive renewal, and token rotation")
    func twoStepPushRegistrationAndRenewalStateMachine() async throws {
        let host = "push-test-\(UUID().uuidString.lowercased()).local"
        defer { PushTestURLProtocol.unregister(host: host) }

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let session = PushTestURLProtocol.makeSession()
        let workerBaseURL = URL(string: "https://\(host)")!
        let jmapSessionURL = URL(string: "https://\(host)/.well-known/jmap")!
        let jmapApiURL = "https://\(host)/jmap/api"

        struct ServerState: Sendable {
            var registerCalls: [[String: AnySendable]] = []
            var registeredFastmail: [WorkerFastmailCredentials?] = []
            var verificationPollCount: Int = 0
            var activateCalls: [(channelId: String, deviceId: String)] = []
            var deletedChannelIds: [String] = []
            var channelCounter: Int = 0
            var activeChannelId: String?
            var activeDeviceId: String?
            var channelState: String = "pendingVerification"
            var bufferedVerifications: [WorkerBufferedVerification] = []
            var subscriptions: [String: MockPushSub] = [:]
            var destroyedSubIds: [String] = []
            var renewedSubIds: [String] = []
        }

        struct MockPushSub: Sendable {
            var id: String
            var deviceClientId: String
            var url: String
            var types: [String]?
            var expiresISO: String
            var expectedCode: String
            var verified: Bool
        }

        enum AnySendable: Sendable {
            case string(String)
            case other
        }

        let server = Mutex(ServerState())
        let devSecret = "test-dev-bypass-secret-1234"
        let defaultExpiresISO = JMAPCoding.formatUTCDate(now.addingTimeInterval(7 * 86400))

        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            func jsonResp(_ obj: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (resp, data)
            }

            // JMAP Session Discovery
            if method == "GET" && path == "/.well-known/jmap" {
                let sessionObj: [String: Any] = [
                    "capabilities": [
                        JMAPCapability.core: [
                            "maxSizeUpload": 50_000_000,
                            "maxConcurrentUpload": 4,
                            "maxSizeRequest": 10_000_000,
                            "maxConcurrentRequests": 4,
                            "maxCallsInRequest": 16,
                            "maxObjectsInGet": 500,
                            "maxObjectsInSet": 500,
                            "collationAlgorithms": [],
                        ],
                        JMAPCapability.mail: [:],
                    ],
                    "accounts": [
                        "acc-1": [
                            "name": "user@example.com",
                            "isPersonal": true,
                            "isReadOnly": false,
                            "accountCapabilities": [JMAPCapability.mail: [:]],
                        ]
                    ],
                    "primaryAccounts": [JMAPCapability.mail: "acc-1"],
                    "username": "user@example.com",
                    "apiUrl": jmapApiURL,
                    "downloadUrl": "https://\(host)/download/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/upload/{accountId}/",
                    "eventSourceUrl": "https://\(host)/events",
                    "state": "s1",
                ]
                return try jsonResp(sessionObj)
            }

            // JMAP API endpoint (PushSubscription/set & PushSubscription/get)
            if method == "POST" && path == "/jmap/api" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let calls = bodyObj["methodCalls"] as! [[Any]]
                var responses: [[Any]] = []

                for call in calls {
                    let name = call[0] as! String
                    let args = call[1] as! [String: Any]
                    let callId = call[2] as! String

                    if name == "PushSubscription/set" {
                        var created: [String: Any] = [:]
                        var notCreated: [String: Any] = [:]
                        var updated: [String: Any] = [:]
                        var destroyed: [String] = []

                        if let createMap = args["create"] as? [String: [String: Any]] {
                            for (cid, spec) in createMap {
                                let subId = "ps-\(cid)-\(UUID().uuidString.prefix(6))"
                                let subURL = spec["url"] as! String
                                let deviceClientId = spec["deviceClientId"] as! String
                                // Fastmail allows only one live subscription per deviceClientId.
                                let isDuplicate = server.withLock { st in
                                    st.subscriptions.values.contains { $0.deviceClientId == deviceClientId }
                                }
                                if isDuplicate {
                                    notCreated[cid] = ["type": "alreadyExists"]
                                    continue
                                }
                                let types = spec["types"] as? [String]
                                let expiresISO = (spec["expires"] as? String) ?? defaultExpiresISO
                                let code = "verify-\(cid)-\(UUID().uuidString.prefix(8))"
                                let keysObj = spec["keys"] as! [String: String]

                                // Encrypt PushVerification payload with client's RFC 8291 keys (just like Fastmail/FakeJMAPServer!)
                                let uaPub = RFC8291Base64.decodeFlexible(keysObj["p256dh"]!)!
                                let authSec = RFC8291Base64.decodeFlexible(keysObj["auth"]!)!
                                let verifyJSON = try JSONSerialization.data(withJSONObject: [
                                    "@type": "PushVerification",
                                    "pushSubscriptionId": subId,
                                    "verificationCode": code,
                                ])
                                let ciphertext = try RFC8291Crypto.encrypt(
                                    plaintext: verifyJSON,
                                    recipientPublicKeyData: uaPub,
                                    authSecret: authSec
                                )

                                let kind = subURL.contains("/push/alert/") ? "alert" : "sync"
                                server.withLock { st in
                                    st.subscriptions[subId] = MockPushSub(
                                        id: subId,
                                        deviceClientId: deviceClientId,
                                        url: subURL,
                                        types: types,
                                        expiresISO: expiresISO,
                                        expectedCode: code,
                                        verified: false
                                    )
                                    st.bufferedVerifications.append(
                                        WorkerBufferedVerification(
                                            kind: kind,
                                            ciphertextBase64: ciphertext.base64EncodedString(),
                                            contentEncoding: "aes128gcm",
                                            encryption: nil,
                                            cryptoKey: nil,
                                            contentType: "application/octet-stream",
                                            receivedAt: now.timeIntervalSince1970 * 1000
                                        )
                                    )
                                }
                                created[cid] = ["id": subId, "expires": expiresISO]
                            }
                        }

                        if let updateMap = args["update"] as? [String: [String: Any]] {
                            for (subId, patch) in updateMap {
                                server.withLock { st in
                                    guard var sub = st.subscriptions[subId] else { return }
                                    if let code = patch["verificationCode"] as? String, code == sub.expectedCode {
                                        sub.verified = true
                                    }
                                    if let newExp = patch["expires"] as? String {
                                        sub.expiresISO = newExp
                                        st.renewedSubIds.append(subId)
                                    }
                                    st.subscriptions[subId] = sub
                                }
                                updated[subId] = NSNull()
                            }
                        }

                        if let destroyList = args["destroy"] as? [String] {
                            server.withLock { st in
                                for id in destroyList {
                                    st.subscriptions.removeValue(forKey: id)
                                    st.destroyedSubIds.append(id)
                                    destroyed.append(id)
                                }
                            }
                        }

                        let setResult: [String: Any] = [
                            "created": created.isEmpty ? (NSNull() as Any) : created,
                            "notCreated": notCreated.isEmpty ? (NSNull() as Any) : notCreated,
                            "updated": updated.isEmpty ? (NSNull() as Any) : updated,
                            "destroyed": destroyed.isEmpty ? (NSNull() as Any) : destroyed,
                        ]
                        responses.append(["PushSubscription/set", setResult, callId])
                    } else if name == "PushSubscription/get" {
                        let ids = args["ids"] as? [String]
                        let (list, notFound) = server.withLock { st -> ([[String: Any]], [String]) in
                            let targetIds = ids ?? Array(st.subscriptions.keys)
                            var found: [[String: Any]] = []
                            var missing: [String] = []
                            for id in targetIds {
                                if let sub = st.subscriptions[id] {
                                    var item: [String: Any] = [
                                        "id": sub.id,
                                        "deviceClientId": sub.deviceClientId,
                                        "expires": sub.expiresISO,
                                    ]
                                    if let types = sub.types { item["types"] = types }
                                    found.append(item)
                                } else {
                                    missing.append(id)
                                }
                            }
                            return (found, missing)
                        }
                        responses.append([
                            "PushSubscription/get",
                            ["list": list, "notFound": notFound],
                            callId,
                        ])
                    }
                }

                return try jsonResp(["methodResponses": responses, "sessionState": "s1"])
            }

            // Worker auth verification (must include X-Dev-Attest-Bypass)
            guard request.value(forHTTPHeaderField: "X-Dev-Attest-Bypass") == devSecret else {
                return try jsonResp(["error": "Unauthorized"], status: 401)
            }

            // Worker POST /push/register
            if method == "POST" && path == "/push/register" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                // The payload keys never go to the Worker, and the Fastmail token only in `fastmail`.
                for forbidden in ["fastmailToken", "apiToken", "jmapToken", "bearerToken", "authSecret", "privateKey"] {
                    #expect(bodyObj[forbidden] == nil)
                }

                let deviceId = bodyObj["deviceId"] as! String
                let apnsEnv = bodyObj["apnsEnvironment"] as! String
                let channelType = bodyObj["channelType"] as! String
                let fastmail = try JSONDecoder().decode(WorkerRegisterRequest.self, from: request.httpBody ?? Data()).fastmail

                let channelId = server.withLock { st -> String in
                    st.channelCounter += 1
                    let cid = "ch_0123456789abcdef012345_\(st.channelCounter)"
                    st.activeChannelId = cid
                    st.activeDeviceId = deviceId
                    st.channelState = "pendingVerification"
                    st.bufferedVerifications = []
                    st.verificationPollCount = 0
                    var snapshot: [String: AnySendable] = [:]
                    for (k, v) in bodyObj {
                        snapshot[k] = (v as? String).map(AnySendable.string) ?? .other
                    }
                    st.registerCalls.append(snapshot)
                    st.registeredFastmail.append(fastmail)
                    return cid
                }

                return try jsonResp([
                    "channelId": channelId,
                    "deviceId": deviceId,
                    "deviceKey": "worker-derived-hmac-key-\(channelId)",
                    "state": "pendingVerification",
                    "channelType": channelType,
                    "apnsEnvironment": apnsEnv,
                    "alertUrl": "https://\(host)/push/alert/\(channelId)",
                    "syncUrl": "https://\(host)/push/sync/\(channelId)",
                ], status: 201)
            }

            // Worker GET /push/verification/:channelId
            if method == "GET" && path.hasPrefix("/push/verification/") {
                let channelId = String(path.dropFirst("/push/verification/".count))
                let (pollCount, buffered, stateStr) = server.withLock { st -> (Int, [WorkerBufferedVerification], String) in
                    st.verificationPollCount += 1
                    return (st.verificationPollCount, st.bufferedVerifications, st.channelState)
                }
                // Simulate async webhook arrival: first poll returns empty, second returns buffered verifications!
                let visible = pollCount >= 2 ? buffered : []
                let resp = WorkerVerificationPollResponse(
                    channelId: channelId,
                    state: stateStr,
                    verifications: visible,
                    alert: visible.last(where: { $0.kind == "alert" }),
                    sync: visible.last(where: { $0.kind == "sync" })
                )
                let data = try JSONEncoder().encode(resp)
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (http, data)
            }

            // Worker POST /push/activate
            if method == "POST" && path == "/push/activate" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let cid = bodyObj["channelId"] as! String
                let did = bodyObj["deviceId"] as! String
                server.withLock { st in
                    st.channelState = "active"
                    st.bufferedVerifications = []
                    st.activateCalls.append((cid, did))
                }
                return try jsonResp([
                    "channelId": cid,
                    "state": "active",
                    "activatedAt": now.timeIntervalSince1970 * 1000,
                ])
            }

            // Worker GET /push/status/:channelId
            if method == "GET" && path.hasPrefix("/push/status/") {
                let channelId = String(path.dropFirst("/push/status/".count))
                let st = server.withLock { $0 }
                return try jsonResp([
                    "exists": true,
                    "channelId": channelId,
                    "state": st.channelState,
                    "channelType": "dual",
                    "apnsEnvironment": "sandbox",
                    "sentAlertCount": 4,
                    "sentSyncCount": 9,
                    "lastAlertAt": (now.timeIntervalSince1970 - 30) * 1000,
                    "lastSyncAt": (now.timeIntervalSince1970 - 10) * 1000,
                    "lastApnsStatus": 200,
                ])
            }

            // Worker DELETE /push/channel/:channelId
            if method == "DELETE" && path.hasPrefix("/push/channel/") {
                let channelId = String(path.dropFirst("/push/channel/".count))
                server.withLock { $0.deletedChannelIds.append(channelId) }
                return try jsonResp(["ok": true, "deleted": true])
            }

            return try jsonResp(["error": "Not found"], status: 404)
        }

        let keychain = InMemoryKeychain()
        let jmapClient = JMAPClient(sessionURL: jmapSessionURL, bearerToken: "test-jmap-token", urlSession: session)
        let config = PushSubscriptionManagerConfiguration(
            subscriptionLifetimeSeconds: 7 * 24 * 60 * 60,
            renewalLeadTimeSeconds: 48 * 60 * 60,
            verificationPollMaxAttempts: 5,
            verificationPollInterval: .milliseconds(5),
            now: { now }
        )
        let manager = PushSubscriptionManager(
            keychain: keychain,
            urlSession: session,
            authProvider: DevBypassWorkerAuthProvider(bypassSecret: devSecret),
            configuration: config
        )

        let token1 = String(repeating: "a1", count: 32)
        let reg1 = try await manager.registerPush(
            deviceTokenHex: token1,
            workerBaseURL: workerBaseURL,
            jmapClient: jmapClient,
            apnsEnvironment: .sandbox
        )

        // Verify full two-step registration succeeded & stored deviceKey in Keychain
        #expect(reg1.healthStatus.state == .active)
        #expect(reg1.healthStatus.isHealthy == true)
        #expect(reg1.healthStatus.sentAlertCount == 4)
        #expect(reg1.healthStatus.sentSyncCount == 9)
        #expect(reg1.healthStatus.apnsEnvironment == .sandbox)
        #expect(try keychain.string(forKey: PushKeychainKey.workerDeviceKey) == reg1.deviceKey)

        // Verify both JMAP PushSubscriptions were created with exact types & verified
        let subsAfterReg1 = server.withLock { $0.subscriptions }
        #expect(subsAfterReg1.count == 2)
        #expect(subsAfterReg1[reg1.alertSubscriptionId]?.verified == true)
        #expect(subsAfterReg1[reg1.alertSubscriptionId]?.types == ["EmailDelivery"])
        #expect(subsAfterReg1[reg1.syncSubscriptionId]?.verified == true)
        #expect(subsAfterReg1[reg1.syncSubscriptionId]?.types == ["Email", "Mailbox"])
        #expect(server.withLock { $0.activateCalls.count } == 1)

        // Proactive renewal: currently 7 days left -> upToDate
        let outcomeFresh = try await manager.checkAndRenewSubscriptionsIfNeeded(
            workerBaseURL: workerBaseURL,
            jmapClient: jmapClient,
            apnsEnvironment: .sandbox
        )
        if case .upToDate = outcomeFresh {
            // expected
        } else {
            Issue.record("Expected .upToDate, got \(outcomeFresh)")
        }

        // Simulate alert subscription expiring in 12 hours (< 48h threshold) -> proactive renewal!
        let soonISO = JMAPCoding.formatUTCDate(now.addingTimeInterval(12 * 3600))
        server.withLock { st in
            st.subscriptions[reg1.alertSubscriptionId]?.expiresISO = soonISO
        }
        let outcomeRenewed = try await manager.checkAndRenewSubscriptionsIfNeeded(
            workerBaseURL: workerBaseURL,
            jmapClient: jmapClient,
            apnsEnvironment: .sandbox
        )
        if case .renewed = outcomeRenewed {
            #expect(server.withLock { $0.renewedSubIds.contains(reg1.alertSubscriptionId) })
        } else {
            Issue.record("Expected .renewed, got \(outcomeRenewed)")
        }

        // APNs token rotation: registers new channel + subscriptions and cleans up old ones!
        let token2 = String(repeating: "b2", count: 32)
        let reg2 = try await manager.registerPush(
            deviceTokenHex: token2,
            workerBaseURL: workerBaseURL,
            jmapClient: jmapClient,
            apnsEnvironment: .sandbox
        )
        #expect(reg2.channelId != reg1.channelId)
        #expect(server.withLock { $0.deletedChannelIds.contains(reg1.channelId) })
        #expect(server.withLock { Set($0.destroyedSubIds) == Set([reg1.alertSubscriptionId, reg1.syncSubscriptionId]) })

        // Fastmail token handover: a channel registered without the current token is replaced once,
        // both for installs that predate the handover and after signing in with another token.
        #expect(server.withLock { $0.registeredFastmail } == [nil, nil])
        func renew() async throws -> Bool {
            let outcome = try await manager.checkAndRenewSubscriptionsIfNeeded(
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: .sandbox
            )
            if case .reRegistered = outcome { return true }
            return false
        }
        let credentials = AppEnvironment.CredentialKey.self
        try keychain.setString("u1", forKey: credentials.accountId)
        try keychain.setString("https://api.fastmail.com/jmap/session", forKey: credentials.sessionURL)
        for token in ["first-token", "second-token"] {
            try keychain.setString(token, forKey: credentials.apiToken)
            #expect(try await renew())
            #expect(server.withLock { $0.registeredFastmail.last } == WorkerFastmailCredentials(accountId: "u1", token: token))
            #expect(try await !renew())
            #expect(try keychain.string(forKey: PushKeychainKey.workerFastmailCredentialsHash)?.contains(token) == false)
        }
        #expect(server.withLock { $0.registeredFastmail.count } == 4)

        // The Worker only talks to Fastmail, so a token for another server is never handed over.
        try keychain.setString("https://mail.example.com/jmap/session", forKey: credentials.sessionURL)
        #expect(try await renew())
        #expect(server.withLock { $0.registeredFastmail.last } == .some(nil))

        // Signing out deletes the Worker channel, and the token with it.
        try keychain.setString("https://api.fastmail.com/jmap/session", forKey: credentials.sessionURL)
        #expect(try await renew())
        let lastChannelId = try #require(try keychain.string(forKey: PushKeychainKey.workerChannelId))
        await manager.unregister(workerBaseURL: workerBaseURL, jmapClient: jmapClient)
        #expect(server.withLock { $0.deletedChannelIds.contains(lastChannelId) })
        #expect(try keychain.string(forKey: PushKeychainKey.workerFastmailCredentialsHash) == nil)
    }

    // MARK: 3. Notification Categories & Background Actions

    @Test("EMAIL_NOTIFICATION category enforces .authenticationRequired and .destructive on Delete")
    func notificationCategorySecurityFlags() throws {
        let category = EmailNotificationCategory.makeEmailCategory()
        #expect(category.identifier == "EMAIL_NOTIFICATION")
        #expect(category.actions.count == 3)

        let byId = Dictionary(uniqueKeysWithValues: category.actions.map { ($0.identifier, $0) })

        let archive = try #require(byId[EmailNotificationCategory.archiveActionIdentifier])
        #expect(archive.title == "Archive")
        #expect(!archive.options.contains(.foreground))
        #expect(!archive.options.contains(.destructive))

        let markRead = try #require(byId[EmailNotificationCategory.markReadActionIdentifier])
        #expect(markRead.title == "Mark Read")
        #expect(!markRead.options.contains(.foreground))
        #expect(!markRead.options.contains(.destructive))

        let delete = try #require(byId[EmailNotificationCategory.deleteActionIdentifier])
        #expect(delete.title == "Delete")
        #expect(delete.options.contains(.destructive))
        #expect(delete.options.contains(.authenticationRequired))
        #expect(!delete.options.contains(.foreground))
    }

    @Test("NotificationActionHandler enqueues Archive, Mark Read, and Delete into MutationOutbox")
    @MainActor
    func notificationActionsEnqueueOutboxMutations() async throws {
        let db = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("push-act-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir, maxBytes: 10 * 1024 * 1024)

        // Seed account, mailboxes, and an unread inbox email
        try await db.writer.write { grdb in
            try AccountRecord(accountId: "acc-act", displayName: "Test", email: "t@example.com").insert(grdb)
            try MailboxRecord(accountId: "acc-act", id: "mb-inbox", name: "Inbox", role: "inbox").insert(grdb)
            try MailboxRecord(accountId: "acc-act", id: "mb-archive", name: "Archive", role: "archive").insert(grdb)
            try MailboxRecord(accountId: "acc-act", id: "mb-trash", name: "Trash", role: "trash").insert(grdb)

            for id in ["em-1", "em-2", "em-3"] {
                let email = EmailRecord(
                    accountId: "acc-act",
                    id: id,
                    threadId: "th-\(id)",
                    receivedAt: 1_750_000_000,
                    subject: "Test \(id)",
                    keywordsJson: "{}",
                    mailboxIdsJson: #"{"mb-inbox":true}"#
                )
                try email.upsert(in: grdb)
            }
        }

        // Point JMAPClient at a dead test URL so outbox flush fails gracefully while keeping local mutations queued!
        let env = AppEnvironment(
            database: db,
            keychain: keychain,
            attachmentCache: cache,
            settings: AppSettings(defaults: UserDefaults(suiteName: "push-act-\(UUID().uuidString)")!),
            router: AppRouter()
        )
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-act", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        env.pushCoordinator.configure(environment: env)
        env.start()

        // Default tap with missing or mismatched accountId MUST be ignored!
        await env.pushCoordinator.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["threadId": "th-em-1", "emailId": "em-1"]
        )
        #expect(env.router.selectedThreadID == nil)

        await env.pushCoordinator.handleNotificationResponse(
            actionIdentifier: EmailNotificationCategory.deleteActionIdentifier,
            userInfo: ["threadId": "th-em-3", "emailId": "em-3", "accountId": "wrong-account"]
        )
        #expect(try await db.reader.read { try EmailRecord.fetchOne(accountId: "acc-act", id: "em-3", in: $0)?.parsedMailboxIds } == ["mb-inbox"])

        // Default tap with matching verified accountId opens the thread in AppRouter
        await env.pushCoordinator.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["threadId": "th-em-1", "emailId": "em-1", "accountId": "acc-act"]
        )
        #expect(env.router.selectedThreadID == "th-em-1")

        // Archive, Mark Read, and Delete actions with matching accountId enqueue local optimistic mutations in SQLite
        await env.pushCoordinator.handleNotificationResponse(
            actionIdentifier: EmailNotificationCategory.archiveActionIdentifier,
            userInfo: ["threadId": "th-em-1", "emailId": "em-1", "accountId": "acc-act"]
        )
        await env.pushCoordinator.handleNotificationResponse(
            actionIdentifier: EmailNotificationCategory.markReadActionIdentifier,
            userInfo: ["threadId": "th-em-2", "emailId": "em-2", "accountId": "acc-act"]
        )
        await env.pushCoordinator.handleNotificationResponse(
            actionIdentifier: EmailNotificationCategory.deleteActionIdentifier,
            userInfo: ["threadId": "th-em-3", "emailId": "em-3", "accountId": "acc-act"]
        )

        let (em1, em2, em3, pendingCount) = try await db.reader.read { grdb in
            let e1 = try EmailRecord.fetchOne(accountId: "acc-act", id: "em-1", in: grdb)
            let e2 = try EmailRecord.fetchOne(accountId: "acc-act", id: "em-2", in: grdb)
            let e3 = try EmailRecord.fetchOne(accountId: "acc-act", id: "em-3", in: grdb)
            let count = try Int.fetchOne(
                grdb,
                sql: "SELECT COUNT(*) FROM pending_mutations WHERE accountId = 'acc-act'"
            ) ?? 0
            return (e1, e2, e3, count)
        }

        #expect(em1?.parsedMailboxIds == ["mb-archive"])
        #expect(em2?.parsedKeywords["$seen"] == true)
        #expect(em3?.parsedMailboxIds == ["mb-trash"])
        #expect(pendingCount >= 3)
    }

    @Test("Only notifications whose email has been read are removed")
    @MainActor
    func readMailNotificationsAreRemoved() async throws {
        let db = try AppGroupDatabase.openInMemory()
        try await db.writer.write { grdb in
            try AccountRecord(accountId: "acc-1", displayName: "Test", email: "t@example.com").insert(grdb)
            for (id, keywords) in [("read", #"{"$seen":true}"#), ("unread", "{}")] {
                try EmailRecord(
                    accountId: "acc-1",
                    id: id,
                    threadId: "thread",
                    receivedAt: 1_750_000_000,
                    subject: "Test",
                    keywordsJson: keywords,
                    mailboxIdsJson: #"{"mb-inbox":true}"#
                ).upsert(in: grdb)
            }
        }

        let shown = Mutex([("acc-1", "read"), ("acc-1", "unread"), ("acc-1", "unsynced"), ("acc-2", "read")].map {
            DeliveredNotificationCleaner.DeliveredEmail(
                requestIdentifier: "\($0.0)/\($0.1)", accountId: $0.0, emailId: $0.1
            )
        })
        let cleaner = DeliveredNotificationCleaner(
            fetchDelivered: { shown.withLock { $0 } },
            removeDelivered: { ids in shown.withLock { $0.removeAll { ids.contains($0.requestIdentifier) } } }
        )

        await cleaner.removeNotificationsForReadMail(in: db.reader)
        #expect(shown.withLock { $0.map(\.requestIdentifier) } == ["acc-1/unread", "acc-1/unsynced", "acc-2/read"])

        // Read later, e.g. on another device.
        try await db.writer.write { grdb in
            try grdb.execute(sql: #"UPDATE emails SET keywordsJson = '{"$seen":true}' WHERE id = 'unread'"#)
        }
        await cleaner.removeNotificationsForReadMail(in: db.reader)
        #expect(shown.withLock { $0.map(\.requestIdentifier) } == ["acc-1/unsynced", "acc-2/read"])
    }

    // MARK: 4. NSESyncHelper Expiration & Schema-Version-Mismatch Fallback

    @Test("NSESyncHelper handleExpiration cancels work and posts Database.suspendNotification (0xdead10cc safe)")
    func nseSyncHelperExpirationSuspendsDatabase() async throws {
        let host = "nse-expire-\(UUID().uuidString.lowercased()).local"
        defer { PushTestURLProtocol.unregister(host: host) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nse-exp-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("fastermail.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        defer { try? mainDB.close() }

        try await mainDB.writer.write { db in
            try AccountRecord(accountId: "acc-exp", displayName: "Exp", email: "exp@example.com").insert(db)
            try MailboxRecord(accountId: "acc-exp", id: "mb-inbox", name: "Inbox", role: "inbox").insert(db)
            try SyncStateRecord(accountId: "acc-exp", dataType: SyncDataType.email.rawValue, stateToken: "e1").insert(db)
        }

        let requestStarted = Mutex(false)
        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/.well-known/jmap" {
                let sessionObj: [String: Any] = [
                    "capabilities": [JMAPCapability.core: [:], JMAPCapability.mail: [:]],
                    "accounts": ["acc-exp": ["name": "exp@example.com", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [JMAPCapability.mail: [:]]]],
                    "primaryAccounts": [JMAPCapability.mail: "acc-exp"],
                    "username": "exp@example.com",
                    "apiUrl": "https://\(host)/jmap/api",
                    "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/ul/{accountId}/",
                    "eventSourceUrl": "https://\(host)/es",
                    "state": "s1",
                ]
                let data = try JSONSerialization.data(withJSONObject: sessionObj)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, data)
            }
            requestStarted.withLock { $0 = true }
            // Simulate slow network response that exceeds NSE time window.
            Thread.sleep(forTimeInterval: 0.5)
            throw URLError(.cancelled)
        }

        let suspendCount = Mutex(0)
        let suspendObs = NotificationCenter.default.addObserver(
            forName: Database.suspendNotification,
            object: nil,
            queue: nil
        ) { _ in
            suspendCount.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(suspendObs) }

        let session = PushTestURLProtocol.makeSession()
        let client = JMAPClient(
            sessionURL: URL(string: "https://\(host)/.well-known/jmap")!,
            bearerToken: "tok",
            urlSession: session
        )
        let helper = NSESyncHelper(accountId: "acc-exp", client: client)

        let syncTask = Task {
            try await helper.syncNewInboxMessages(databaseURL: dbURL)
        }

        // Wait briefly for the JMAP call to start, then simulate serviceExtensionTimeWillExpire().
        for _ in 0..<40 {
            if requestStarted.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        helper.handleExpiration()

        var didThrow = false
        do {
            _ = try await syncTask.value
        } catch {
            didThrow = true
        }
        #expect(didThrow == true)
        #expect(suspendCount.withLock { $0 } >= 1)

        // Verify sync_states remained untouched and no partial rows were written.
        let stateToken = try await mainDB.reader.read { db in
            try String.fetchOne(db, sql: "SELECT stateToken FROM sync_states WHERE accountId = 'acc-exp' AND dataType = 'Email'")
        }
        #expect(stateToken == "e1")
    }

    @Test("Schema version mismatch skips DB write while DB-free fallback still fetches rich notification")
    func schemaVersionMismatchFallbackDisplaysNotification() async throws {
        let host = "nse-mismatch-\(UUID().uuidString.lowercased()).local"
        defer { PushTestURLProtocol.unregister(host: host) }

        // Create a SQLite database with a mismatched PRAGMA user_version (simulating newer/older schema).
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nse-mm-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("fastermail.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        try await mainDB.writer.write { db in
            try db.execute(sql: "PRAGMA user_version = 999")
        }
        try mainDB.close()

        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            func jsonResp(_ obj: Any) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, data)
            }

            if url.path == "/.well-known/jmap" {
                return try jsonResp([
                    "capabilities": [JMAPCapability.core: [:], JMAPCapability.mail: [:]],
                    "accounts": ["acc-mm": ["name": "mm@example.com", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [JMAPCapability.mail: [:]]]],
                    "primaryAccounts": [JMAPCapability.mail: "acc-mm"],
                    "username": "mm@example.com",
                    "apiUrl": "https://\(host)/jmap/api",
                    "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/ul/{accountId}/",
                    "eventSourceUrl": "https://\(host)/es",
                    "state": "s1",
                ])
            }

            let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
            let calls = bodyObj["methodCalls"] as! [[Any]]
            var responses: [[Any]] = []
            for call in calls {
                let name = call[0] as! String
                let callId = call[2] as! String
                switch name {
                case "Mailbox/get":
                    responses.append([
                        "Mailbox/get",
                        [
                            "accountId": "acc-mm",
                            "state": "m1",
                            "list": [[
                                "id": "mb-inbox",
                                "name": "Inbox",
                                "role": "inbox",
                                "unreadThreads": 3,
                                "unreadEmails": 4,
                            ]],
                            "notFound": [],
                        ],
                        callId,
                    ])
                case "Email/query":
                    responses.append([
                        "Email/query",
                        [
                            "accountId": "acc-mm",
                            "queryState": "q1",
                            "canCalculateChanges": false,
                            "position": 0,
                            "ids": ["em-fallback-1"],
                        ],
                        callId,
                    ])
                case "Email/get":
                    responses.append([
                        "Email/get",
                        [
                            "accountId": "acc-mm",
                            "state": "e1",
                            "list": [[
                                "id": "em-fallback-1",
                                "blobId": "b-1",
                                "threadId": "th-fallback-1",
                                "mailboxIds": ["mb-inbox": true],
                                "keywords": [:],
                                "size": 512,
                                "receivedAt": "2026-03-15T12:00:00Z",
                                "from": [["name": "Grace Hopper", "email": "grace@example.com"]],
                                "subject": "Compiler Update",
                                "preview": "Schema mismatch didn't stop this alert!",
                            ]],
                            "notFound": [],
                        ],
                        callId,
                    ])
                default:
                    break
                }
            }
            return try jsonResp(["methodResponses": responses, "sessionState": "s1"])
        }

        let session = PushTestURLProtocol.makeSession()
        let client = JMAPClient(
            sessionURL: URL(string: "https://\(host)/.well-known/jmap")!,
            bearerToken: "tok",
            urlSession: session
        )
        let helper = NSESyncHelper(accountId: "acc-mm", client: client)

        // 1. NSESyncHelper refuses to migrate and throws StorageError.schemaVersionMismatch
        var sawMismatch = false
        do {
            _ = try await helper.syncNewInboxMessages(databaseURL: dbURL)
        } catch StorageError.schemaVersionMismatch(let expected, let found) {
            sawMismatch = true
            #expect(expected == Migrations.currentSchemaVersion)
            #expect(found == 999)
        }
        #expect(sawMismatch == true)

        // 2. DB-free fallback fetches recent unseen Inbox mail cleanly WITHOUT touching SQLite
        let emailReceivedAt = try #require(ISO8601DateFormatter().date(from: "2026-03-15T12:00:00Z"))
        let fallback = try await NSEPushContentFormatter.fetchLatestInboxWithoutDatabase(
            accountId: "acc-mm",
            client: client,
            now: emailReceivedAt.addingTimeInterval(60)
        )
        let latest = try #require(fallback.emails.first)
        #expect(latest.id == "em-fallback-1")
        #expect(fallback.inboxUnreadCount == 3)

        // Stale Inbox mail (> 5 min old) MUST be filtered out so old mail is never loudly announced
        let staleFallback = try await NSEPushContentFormatter.fetchLatestInboxWithoutDatabase(
            accountId: "acc-mm",
            client: client,
            now: emailReceivedAt.addingTimeInterval(600)
        )
        #expect(staleFallback.emails.isEmpty)

        let notif = NSEPushContentFormatter.populateEmailNotification(
            UNMutableNotificationContent(),
            email: latest,
            accountId: "acc-mm",
            inboxUnreadCount: fallback.inboxUnreadCount
        )
        #expect(notif.title == "Grace Hopper")
        #expect(notif.subtitle == "Compiler Update")
        #expect(notif.body == "Schema mismatch didn't stop this alert!")
        #expect(notif.badge == NSNumber(value: 3))
        #expect(notif.categoryIdentifier == "EMAIL_NOTIFICATION")

        // 3. Verify SQLite user_version is STILL 999 (zero migrations / zero writes occurred!)
        let queue = try DatabaseQueue(path: dbURL.path)
        let finalVersion = try await queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version")
        }
        #expect(finalVersion == 999)
    }

    // MARK: 5. Registration Rollback, Path Validation, Token Rotation, Undecryptable Skip & Sign-Out Teardown

    @Test("PushSubscriptionManager validates worker identifiers and rolls back subscriptions/channel on failure without clobbering Keychain")
    func pushRegistrationRollbackAndIdentifierValidation() async throws {
        #expect(PushSubscriptionManager.isValidWorkerIdentifier("ch_0123456789abcdef-XYZ") == true)
        #expect(PushSubscriptionManager.isValidWorkerIdentifier("../admin") == false)
        #expect(PushSubscriptionManager.isValidWorkerIdentifier("ch/evil") == false)
        #expect(PushSubscriptionManager.isValidWorkerIdentifier("") == false)
        #expect(PushSubscriptionManager.isValidWorkerIdentifier(String(repeating: "a", count: 129)) == false)

        let host = "push-rollback-\(UUID().uuidString.lowercased()).local"
        defer { PushTestURLProtocol.unregister(host: host) }

        let session = PushTestURLProtocol.makeSession()
        let workerBaseURL = URL(string: "https://\(host)")!
        let jmapSessionURL = URL(string: "https://\(host)/.well-known/jmap")!

        struct RollbackServer: Sendable {
            var destroyedSubIds: [String] = []
            var deletedChannels: [String] = []
        }
        let state = Mutex(RollbackServer())

        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            func jsonResp(_ obj: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, data)
            }

            if path == "/.well-known/jmap" {
                return try jsonResp([
                    "capabilities": [JMAPCapability.core: [:], JMAPCapability.mail: [:]],
                    "accounts": ["acc-rb": ["name": "rb@example.com", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [JMAPCapability.mail: [:]]]],
                    "primaryAccounts": [JMAPCapability.mail: "acc-rb"],
                    "username": "rb@example.com",
                    "apiUrl": "https://\(host)/jmap/api",
                    "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/ul/{accountId}/",
                    "eventSourceUrl": "https://\(host)/es",
                    "state": "s1",
                ])
            }

            if path == "/jmap/api" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let calls = bodyObj["methodCalls"] as! [[Any]]
                var responses: [[Any]] = []
                for call in calls {
                    let name = call[0] as! String
                    let args = call[1] as! [String: Any]
                    let callId = call[2] as! String
                    if name == "PushSubscription/set" {
                        var created: [String: Any] = [:]
                        if args["create"] != nil {
                            created["alert"] = ["id": "ps-new-alert"]
                            created["sync"] = ["id": "ps-new-sync"]
                        }
                        var destroyed: [String] = []
                        if let destroyList = args["destroy"] as? [String] {
                            state.withLock { $0.destroyedSubIds.append(contentsOf: destroyList) }
                            destroyed = destroyList
                        }
                        responses.append([
                            "PushSubscription/set",
                            [
                                "created": created.isEmpty ? (NSNull() as Any) : created,
                                "destroyed": destroyed.isEmpty ? (NSNull() as Any) : destroyed,
                            ],
                            callId,
                        ])
                    }
                }
                return try jsonResp(["methodResponses": responses, "sessionState": "s1"])
            }

            if method == "POST" && path == "/push/register" {
                return try jsonResp([
                    "channelId": "ch_new_will_fail",
                    "deviceId": "dev_rb_1",
                    "deviceKey": "new-key-should-not-commit",
                    "state": "pendingVerification",
                    "channelType": "dual",
                    "apnsEnvironment": "sandbox",
                    "alertUrl": "https://\(host)/push/alert/ch_new_will_fail",
                    "syncUrl": "https://\(host)/push/sync/ch_new_will_fail",
                ], status: 201)
            }

            if method == "GET" && path.hasPrefix("/push/verification/") {
                // Return ONLY an undecryptable bogus candidate -> must continue and time out cleanly!
                return try jsonResp([
                    "channelId": "ch_new_will_fail",
                    "state": "pendingVerification",
                    "verifications": [[
                        "kind": "alert",
                        "ciphertextBase64": Data("not-valid-rfc8291".utf8).base64EncodedString(),
                        "receivedAt": 1_760_000_000_000.0,
                    ]],
                ])
            }

            if method == "DELETE" && path.hasPrefix("/push/channel/") {
                let cid = String(path.dropFirst("/push/channel/".count))
                state.withLock { $0.deletedChannels.append(cid) }
                return try jsonResp(["ok": true, "deleted": true])
            }

            return try jsonResp(["error": "Not found"], status: 404)
        }

        let keychain = InMemoryKeychain()
        // Pre-populate existing active registration state in Keychain
        try keychain.setString("ch_previous_valid", forKey: PushKeychainKey.workerChannelId)
        try keychain.setString("old-device-key", forKey: PushKeychainKey.workerDeviceKey)
        try keychain.setString("ps-old-alert", forKey: PushKeychainKey.jmapAlertSubscriptionId)
        try keychain.setString("ps-old-sync", forKey: PushKeychainKey.jmapSyncSubscriptionId)

        let jmapClient = JMAPClient(sessionURL: jmapSessionURL, bearerToken: "tok", urlSession: session)
        let manager = PushSubscriptionManager(
            keychain: keychain,
            urlSession: session,
            authProvider: DevBypassWorkerAuthProvider(bypassSecret: "sec"),
            configuration: PushSubscriptionManagerConfiguration(
                verificationPollMaxAttempts: 2,
                verificationPollInterval: .milliseconds(5)
            )
        )

        var sawTimeout = false
        do {
            _ = try await manager.registerPush(
                deviceTokenHex: String(repeating: "c3", count: 32),
                workerBaseURL: workerBaseURL,
                jmapClient: jmapClient,
                apnsEnvironment: .sandbox,
                force: true
            )
        } catch PushRegistrationError.verificationTimeout {
            sawTimeout = true
        }
        #expect(sawTimeout == true)

        // Newly created JMAP subscriptions and new Worker channel MUST be rolled back!
        #expect(Set(state.withLock { $0.destroyedSubIds }) == Set(["ps-new-alert", "ps-new-sync"]))
        #expect(state.withLock { $0.deletedChannels } == ["ch_new_will_fail"])

        // Previous Keychain state MUST remain completely untouched!
        #expect(try keychain.string(forKey: PushKeychainKey.workerChannelId) == "ch_previous_valid")
        #expect(try keychain.string(forKey: PushKeychainKey.workerDeviceKey) == "old-device-key")
        #expect(try keychain.string(forKey: PushKeychainKey.jmapAlertSubscriptionId) == "ps-old-alert")
        #expect(try keychain.string(forKey: PushKeychainKey.jmapSyncSubscriptionId) == "ps-old-sync")
    }

    @Test("PushSubscriptionManager detects cold-launch APNs token rotation, skips undecryptable candidates, and retries auth once on 401")
    func tokenRotationUndecryptableSkipAndAuthRetry() async throws {
        let host = "push-rot-\(UUID().uuidString.lowercased()).local"
        defer { PushTestURLProtocol.unregister(host: host) }

        let session = PushTestURLProtocol.makeSession()
        let workerBaseURL = URL(string: "https://\(host)")!
        let jmapSessionURL = URL(string: "https://\(host)/.well-known/jmap")!

        final class RetryingMockAuthProvider: PushWorkerAuthProviding, @unchecked Sendable {
            private let state = Mutex<(calls: Int, failuresHandled: Int)>((0, 0))

            var failuresHandled: Int { state.withLock { $0.failuresHandled } }

            func authHeaders(
                for method: String,
                pathAndQuery: String,
                rawBody: Data?,
                workerBaseURL: URL,
                urlSession: URLSession
            ) async throws -> WorkerAuthHeaders {
                let attempt = state.withLock { st -> Int in
                    st.calls += 1
                    return st.calls
                }
                return WorkerAuthHeaders(headers: ["X-Test-Attempt": "\(attempt)"])
            }

            func handleAuthFailure(statusCode: Int, message: String) async -> Bool {
                state.withLock { $0.failuresHandled += 1 }
                return statusCode == 401
            }
        }

        struct ServerBox: Sendable {
            var registerAttempts: Int = 0
            var bufferedVerifications: [WorkerBufferedVerification] = []
        }
        let serverBox = Mutex(ServerBox())

        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            func jsonResp(_ obj: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, data)
            }

            if path == "/.well-known/jmap" {
                return try jsonResp([
                    "capabilities": [JMAPCapability.core: [:], JMAPCapability.mail: [:]],
                    "accounts": ["acc-rot": ["name": "rot@example.com", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [JMAPCapability.mail: [:]]]],
                    "primaryAccounts": [JMAPCapability.mail: "acc-rot"],
                    "username": "rot@example.com",
                    "apiUrl": "https://\(host)/jmap/api",
                    "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/ul/{accountId}/",
                    "eventSourceUrl": "https://\(host)/es",
                    "state": "s1",
                ])
            }

            if path == "/jmap/api" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let calls = bodyObj["methodCalls"] as! [[Any]]
                var responses: [[Any]] = []
                for call in calls {
                    let name = call[0] as! String
                    let args = call[1] as! [String: Any]
                    let callId = call[2] as! String
                    if name == "PushSubscription/set" {
                        var created: [String: Any] = [:]
                        if let createMap = args["create"] as? [String: [String: Any]] {
                            // Inject an undecryptable bogus candidate BEFORE the valid verifications
                            serverBox.withLock { st in
                                st.bufferedVerifications.append(
                                    WorkerBufferedVerification(
                                        kind: "alert",
                                        ciphertextBase64: Data("forged-garbage".utf8).base64EncodedString(),
                                        contentEncoding: "aes128gcm",
                                        encryption: nil,
                                        cryptoKey: nil,
                                        contentType: nil,
                                        receivedAt: 1_760_000_000_000
                                    )
                                )
                            }
                            for (cid, spec) in createMap {
                                let subId = "ps-rot-\(cid)"
                                let keysObj = spec["keys"] as! [String: String]
                                let uaPub = RFC8291Base64.decodeFlexible(keysObj["p256dh"]!)!
                                let authSec = RFC8291Base64.decodeFlexible(keysObj["auth"]!)!
                                let verifyJSON = try JSONSerialization.data(withJSONObject: [
                                    "@type": "PushVerification",
                                    "pushSubscriptionId": subId,
                                    "verificationCode": "code-\(cid)",
                                ])
                                let ct = try RFC8291Crypto.encrypt(
                                    plaintext: verifyJSON,
                                    recipientPublicKeyData: uaPub,
                                    authSecret: authSec
                                )
                                serverBox.withLock { st in
                                    st.bufferedVerifications.append(
                                        WorkerBufferedVerification(
                                            kind: cid,
                                            ciphertextBase64: ct.base64EncodedString(),
                                            contentEncoding: "aes128gcm",
                                            encryption: nil,
                                            cryptoKey: nil,
                                            contentType: nil,
                                            receivedAt: 1_760_000_000_001
                                        )
                                    )
                                }
                                created[cid] = ["id": subId]
                            }
                        }
                        var updated: [String: Any] = [:]
                        if let updateMap = args["update"] as? [String: Any] {
                            for k in updateMap.keys { updated[k] = NSNull() }
                        }
                        responses.append([
                            "PushSubscription/set",
                            [
                                "created": created.isEmpty ? (NSNull() as Any) : created,
                                "updated": updated.isEmpty ? (NSNull() as Any) : updated,
                            ],
                            callId,
                        ])
                    } else if name == "PushSubscription/get" {
                        responses.append(["PushSubscription/get", ["list": [], "notFound": []], callId])
                    }
                }
                return try jsonResp(["methodResponses": responses, "sessionState": "s1"])
            }

            if method == "POST" && path == "/push/register" {
                let attempt = serverBox.withLock { st -> Int in
                    st.registerAttempts += 1
                    return st.registerAttempts
                }
                // First attempt returns 401 (stale App Attest key after reinstall); retry must succeed!
                if attempt == 1 {
                    return try jsonResp(["error": "App Attest key is not attested"], status: 401)
                }
                return try jsonResp([
                    "channelId": "ch_rotated_2",
                    "deviceId": "dev_rot_2",
                    "deviceKey": "key_rot_2",
                    "state": "pendingVerification",
                    "channelType": "dual",
                    "apnsEnvironment": "sandbox",
                    "alertUrl": "https://\(host)/push/alert/ch_rotated_2",
                    "syncUrl": "https://\(host)/push/sync/ch_rotated_2",
                ], status: 201)
            }

            if method == "GET" && path.hasPrefix("/push/verification/") {
                let buffered = serverBox.withLock { $0.bufferedVerifications }
                let resp = WorkerVerificationPollResponse(
                    channelId: "ch_rotated_2",
                    state: "pendingVerification",
                    verifications: buffered,
                    alert: nil,
                    sync: nil
                )
                let data = try JSONEncoder().encode(resp)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, data)
            }

            if method == "POST" && path == "/push/activate" {
                return try jsonResp(["channelId": "ch_rotated_2", "state": "active"])
            }

            if method == "GET" && path.hasPrefix("/push/status/") {
                return try jsonResp(["exists": true, "channelId": "ch_rotated_2", "state": "active"])
            }

            if method == "DELETE" && path.hasPrefix("/push/channel/") {
                return try jsonResp(["ok": true, "deleted": true])
            }

            return try jsonResp(["error": "Not found"], status: 404)
        }

        let keychain = InMemoryKeychain()
        let oldToken = String(repeating: "11", count: 32)
        let newToken = String(repeating: "22", count: 32)
        // Simulate coordinator having already stored `newToken` in `apnsDeviceToken`,
        // while `lastRegisteredApnsToken` still holds `oldToken` (cold-launch rotation!).
        try keychain.setString(newToken, forKey: PushKeychainKey.apnsDeviceToken)
        try keychain.setString(oldToken, forKey: PushKeychainKey.lastRegisteredApnsToken)
        try keychain.setString("sandbox", forKey: PushKeychainKey.apnsEnvironment)
        try keychain.setString("ch_old_1", forKey: PushKeychainKey.workerChannelId)
        try keychain.setString("dev_old_1", forKey: PushKeychainKey.workerDeviceId)
        try keychain.setString("key_old_1", forKey: PushKeychainKey.workerDeviceKey)
        try keychain.setString("ps-old-a", forKey: PushKeychainKey.jmapAlertSubscriptionId)
        try keychain.setString("ps-old-s", forKey: PushKeychainKey.jmapSyncSubscriptionId)

        let authProvider = RetryingMockAuthProvider()
        let jmapClient = JMAPClient(sessionURL: jmapSessionURL, bearerToken: "tok", urlSession: session)
        let manager = PushSubscriptionManager(
            keychain: keychain,
            urlSession: session,
            authProvider: authProvider,
            configuration: PushSubscriptionManagerConfiguration(
                verificationPollMaxAttempts: 3,
                verificationPollInterval: .milliseconds(5)
            )
        )

        // Even with force: false, cold-launch token rotation MUST be detected!
        let result = try await manager.registerPush(
            deviceTokenHex: newToken,
            workerBaseURL: workerBaseURL,
            jmapClient: jmapClient,
            apnsEnvironment: .sandbox,
            force: false
        )
        #expect(result.channelId == "ch_rotated_2")
        #expect(authProvider.failuresHandled == 1)
        #expect(try keychain.string(forKey: PushKeychainKey.lastRegisteredApnsToken) == newToken)
    }

    @Test("AppEnvironment.signOut unregisters push subscriptions and Worker channel BEFORE wiping Keychain")
    @MainActor
    func signOutUnregistersPushBeforeWipingKeychain() async throws {
        let host = "push-signout-\(UUID().uuidString.lowercased()).local"
        defer { PushTestURLProtocol.unregister(host: host) }

        struct TeardownLog: Sendable {
            var destroyedSubIds: [String] = []
            var deletedChannelIds: [String] = []
        }
        let log = Mutex(TeardownLog())

        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            func jsonResp(_ obj: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, data)
            }

            if path == "/.well-known/jmap" {
                return try jsonResp([
                    "capabilities": [JMAPCapability.core: [:], JMAPCapability.mail: [:]],
                    "accounts": ["acc-so": ["name": "so@example.com", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [JMAPCapability.mail: [:]]]],
                    "primaryAccounts": [JMAPCapability.mail: "acc-so"],
                    "username": "so@example.com",
                    "apiUrl": "https://\(host)/jmap/api",
                    "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/ul/{accountId}/",
                    "eventSourceUrl": "https://\(host)/es",
                    "state": "s1",
                ])
            }
            if path == "/jmap/api" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let calls = bodyObj["methodCalls"] as! [[Any]]
                var responses: [[Any]] = []
                for call in calls {
                    let name = call[0] as! String
                    let args = call[1] as! [String: Any]
                    let callId = call[2] as! String
                    if name == "PushSubscription/set", let destroy = args["destroy"] as? [String] {
                        log.withLock { $0.destroyedSubIds.append(contentsOf: destroy) }
                        responses.append(["PushSubscription/set", ["destroyed": destroy], callId])
                    }
                }
                return try jsonResp(["methodResponses": responses, "sessionState": "s1"])
            }
            if method == "DELETE" && path.hasPrefix("/push/channel/") {
                let cid = String(path.dropFirst("/push/channel/".count))
                log.withLock { $0.deletedChannelIds.append(cid) }
                return try jsonResp(["ok": true, "deleted": true])
            }
            return try jsonResp(["error": "Not found"], status: 404)
        }

        let db = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("push-so-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir, maxBytes: 10 * 1024 * 1024)
        let suiteName = "push-so-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.workerBaseURLString = "https://\(host)"
        settings.deviceProxyKey = "in-memory-proxy-key"

        try keychain.setString("tok-so", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-so", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        try keychain.setString("ch_signout_1", forKey: PushKeychainKey.workerChannelId)
        try keychain.setString("ps-so-alert", forKey: PushKeychainKey.jmapAlertSubscriptionId)
        try keychain.setString("ps-so-sync", forKey: PushKeychainKey.jmapSyncSubscriptionId)

        let session = PushTestURLProtocol.makeSession()
        let env = AppEnvironment(
            database: db,
            keychain: keychain,
            attachmentCache: cache,
            settings: settings,
            router: AppRouter()
        )
        env.pushCoordinator.configure(environment: env)
        env.pushCoordinator.setSubscriptionManager(
            PushSubscriptionManager(
                keychain: keychain,
                urlSession: session,
                authProvider: DevBypassWorkerAuthProvider(bypassSecret: "sec")
            )
        )
        env.start()
        #expect(env.isAuthenticated == true)

        await env.signOut()

        #expect(log.withLock { $0.deletedChannelIds } == ["ch_signout_1"])
        #expect(env.isAuthenticated == false)
        #expect(env.settings.deviceProxyKey.isEmpty)
        #expect(try keychain.string(forKey: PushKeychainKey.workerChannelId) == nil)
        #expect(try keychain.string(forKey: AppEnvironment.CredentialKey.apiToken) == nil)

        // Also verify direct unregister tears down both JMAP subscriptions and Worker channel via mock JMAPClient
        try keychain.setString("ch_signout_2", forKey: PushKeychainKey.workerChannelId)
        try keychain.setString("ps-so-alert-2", forKey: PushKeychainKey.jmapAlertSubscriptionId)
        try keychain.setString("ps-so-sync-2", forKey: PushKeychainKey.jmapSyncSubscriptionId)
        let jmapClient = JMAPClient(
            sessionURL: URL(string: "https://\(host)/.well-known/jmap")!,
            bearerToken: "tok-so",
            urlSession: session
        )
        let manager = PushSubscriptionManager(
            keychain: keychain,
            urlSession: session,
            authProvider: DevBypassWorkerAuthProvider(bypassSecret: "sec")
        )
        await manager.unregister(workerBaseURL: URL(string: "https://\(host)")!, jmapClient: jmapClient)
        #expect(Set(log.withLock { $0.destroyedSubIds }) == Set(["ps-so-alert-2", "ps-so-sync-2"]))
        #expect(log.withLock { $0.deletedChannelIds }.contains("ch_signout_2"))
    }

    @Test("Settings push toggle disables cleanly and APNs failure is handled gracefully")
    @MainActor
    func pushToggleDisableAndAPNsFailureGraceful() async throws {
        let db = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("push-toggle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir, maxBytes: 10 * 1024 * 1024)
        let suiteName = "push-toggle-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        var registerCount = 0
        var unregisterCount = 0
        let coordinator = PushAndBackgroundCoordinator(
            registerForRemoteNotifications: { registerCount += 1 },
            unregisterForRemoteNotifications: { unregisterCount += 1 }
        )

        let env = AppEnvironment(
            database: db,
            keychain: keychain,
            attachmentCache: cache,
            settings: settings,
            router: AppRouter(),
            pushCoordinator: coordinator
        )
        coordinator.configure(environment: env)
        #expect(PushAndBackgroundCoordinator.active === coordinator)

        // Simulate toggling Push Notifications OFF
        try keychain.setString("ch_toggle_1", forKey: PushKeychainKey.workerChannelId)
        try keychain.setString("ps-toggle-alert", forKey: PushKeychainKey.jmapAlertSubscriptionId)
        try keychain.setString("ps-toggle-sync", forKey: PushKeychainKey.jmapSyncSubscriptionId)
        try keychain.setString("aabbccddeeff00112233445566778899", forKey: PushKeychainKey.lastRegisteredApnsToken)

        settings.notificationsEnabled = false
        await coordinator.disablePushNotifications()
        #expect(unregisterCount == 1)
        #expect(registerCount == 0)
        #expect(coordinator.healthStatus.state == .unregistered)
        #expect(try keychain.string(forKey: PushKeychainKey.workerChannelId) == nil)
        #expect(try keychain.string(forKey: PushKeychainKey.lastRegisteredApnsToken) == nil)

        // Simulate APNs failure (e.g. iOS Simulator / unavailable APNs) — never crashes or hangs
        struct SimulatedAPNsError: LocalizedError {
            var errorDescription: String? { "Remote notifications are not supported in the simulator" }
        }
        coordinator.didFailToRegisterForRemoteNotifications(error: SimulatedAPNsError())
        #expect(coordinator.isRegistering == false)
        #expect(coordinator.healthStatus.lastError == "Remote notifications are not supported in the simulator")
        #expect(coordinator.healthStatus.lastCheckedAt != nil)
    }

    @Test("enablePushNotifications reverts toggle when authorization is denied or declined, and registers when authorized")
    @MainActor
    func enablePushNotificationsDeniedRevertAndAuthorizedRegistration() async throws {
        let db = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("push-auth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir, maxBytes: 10 * 1024 * 1024)
        let suiteName = "push-auth-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        var registerCount = 0
        var simulatedStatus: UNAuthorizationStatus = .denied
        var simulatedGrant = false

        let coordinator = PushAndBackgroundCoordinator(
            registerForRemoteNotifications: { registerCount += 1 },
            unregisterForRemoteNotifications: {},
            authorizationStatusProvider: { _ in simulatedStatus },
            requestAuthorizationProvider: { _ in
                simulatedStatus = simulatedGrant ? .authorized : .denied
                return simulatedGrant
            }
        )

        let env = AppEnvironment(
            database: db,
            keychain: keychain,
            attachmentCache: cache,
            settings: settings,
            router: AppRouter(),
            pushCoordinator: coordinator
        )
        coordinator.configure(environment: env)

        // 1. Already denied in iOS Settings -> returns .denied and reverts notificationsEnabled to false
        settings.notificationsEnabled = true
        let deniedOutcome = await coordinator.enablePushNotifications()
        #expect(deniedOutcome == .denied)
        #expect(settings.notificationsEnabled == false)
        #expect(registerCount == 0)
        #expect(coordinator.healthStatus.state == .unregistered)

        // 2. Undetermined and user declines prompt -> returns .denied and reverts notificationsEnabled to false
        simulatedStatus = .notDetermined
        simulatedGrant = false
        settings.notificationsEnabled = true
        let declinedOutcome = await coordinator.enablePushNotifications()
        #expect(declinedOutcome == .denied)
        #expect(settings.notificationsEnabled == false)
        #expect(registerCount == 0)

        // 3. Authorized -> returns .enabled, keeps toggle ON, and calls registerForRemoteNotifications
        simulatedStatus = .authorized
        settings.notificationsEnabled = true
        let enabledOutcome = await coordinator.enablePushNotifications()
        #expect(enabledOutcome == .enabled)
        #expect(settings.notificationsEnabled == true)
        #expect(registerCount == 1)
    }

    @Test("bootstrapPushOnAuthenticatedLaunch syncs denied state and always refreshes APNs token when authorized")
    @MainActor
    func bootstrapPushOnAuthenticatedLaunchBehavior() async throws {
        let db = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("push-boot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir, maxBytes: 10 * 1024 * 1024)
        let suiteName = "push-boot-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try keychain.setString("tok-boot", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-boot", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)

        let settings = AppSettings(defaults: defaults)
        var registerCount = 0
        var simulatedStatus: UNAuthorizationStatus = .denied

        let coordinator = PushAndBackgroundCoordinator(
            registerForRemoteNotifications: { registerCount += 1 },
            unregisterForRemoteNotifications: {},
            authorizationStatusProvider: { _ in simulatedStatus }
        )
        let env = AppEnvironment(
            database: db,
            keychain: keychain,
            attachmentCache: cache,
            settings: settings,
            router: AppRouter(),
            pushCoordinator: coordinator
        )
        coordinator.configure(environment: env)
        env.start()
        #expect(env.isAuthenticated == true)
        // Let the unstructured Task spawned by `env.start()` -> `registerBackgroundTasks()` settle while denied.
        for _ in 0..<5 { await Task.yield() }

        // Denied on launch -> syncs notificationsEnabled to false without registering for APNs
        registerCount = 0
        settings.notificationsEnabled = true
        await coordinator.bootstrapPushOnAuthenticatedLaunch()
        #expect(settings.notificationsEnabled == false)
        #expect(registerCount == 0)

        // Authorized on launch -> always calls registerForRemoteNotifications() to catch token rotation
        registerCount = 0
        simulatedStatus = .authorized
        settings.notificationsEnabled = true
        await coordinator.bootstrapPushOnAuthenticatedLaunch()
        #expect(settings.notificationsEnabled == true)
        #expect(registerCount == 1)
    }

    @Test("AppearanceMode persists in AppSettings and maps to ColorScheme and UIUserInterfaceStyle")
    @MainActor
    func appearanceModePersistenceAndMapping() throws {
        let suiteName = "appearance-mode-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.appearanceMode == .system)
        #expect(settings.appearanceMode.preferredColorScheme == nil)
        #expect(AppearanceMode.light.preferredColorScheme == .light)
        #expect(AppearanceMode.dark.preferredColorScheme == .dark)
        #if canImport(UIKit)
        #expect(AppearanceMode.light.uiUserInterfaceStyle == .light)
        #expect(AppearanceMode.dark.uiUserInterfaceStyle == .dark)
        #expect(AppearanceMode.system.uiUserInterfaceStyle == .unspecified)
        #endif

        settings.appearanceMode = .dark
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.appearanceMode == .dark)

        reloaded.appearanceMode = .light
        #expect(AppSettings(defaults: defaults).appearanceMode == .light)

        reloaded.resetToDefaults()
        #expect(reloaded.appearanceMode == .system)
    }

    @Test("Cold-launch AppEnvironment hydrates JMAPClient session immediately from persisted AccountRecord")
    @MainActor
    func coldLaunchSessionHydrationFromAccountRecord() async throws {
        let host = "cold-seed-\(UUID().uuidString.lowercased()).test"
        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            let data = try JSONSerialization.data(withJSONObject: [
                "capabilities": ["urn:ietf:params:jmap:core": [:], "urn:ietf:params:jmap:mail": [:]],
                "accounts": ["acc-cold": ["name": "Alex Example", "isPersonal": true, "isReadOnly": false, "accountCapabilities": ["urn:ietf:params:jmap:mail": [:]]]],
                "primaryAccounts": ["urn:ietf:params:jmap:mail": "acc-cold"],
                "username": "alex@example.com",
                "apiUrl": "https://\(host)/jmap/api/",
                "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                "uploadUrl": "https://\(host)/ul/{accountId}/",
                "eventSourceUrl": "https://\(host)/events",
                "state": "live-s1",
            ])
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (resp, data)
        }
        defer { PushTestURLProtocol.unregister(host: host) }

        let db = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("cold-seed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir, maxBytes: 10 * 1024 * 1024)
        let suiteName = "cold-seed-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = AccountRecord(
            accountId: "acc-cold",
            displayName: "Alex Example",
            email: "alex@example.com",
            username: "alex@example.com",
            sessionUrl: "https://\(host)/jmap/session",
            apiUrl: "https://\(host)/jmap/api/",
            downloadUrl: "https://\(host)/dl/{accountId}/{blobId}/{name}",
            uploadUrl: "https://\(host)/ul/{accountId}/",
            eventSourceUrl: "https://\(host)/events",
            capabilitiesJson: StorageJSON.encode([
                JMAPCapability.core: true,
                JMAPCapability.mail: true,
                JMAPCapability.submission: true,
                JMAPCapability.contacts: true,
            ]),
            limitsJson: StorageJSON.encode([
                "maxSizeUpload": Int64(50_000_000),
                "maxSizeRequest": Int64(10_000_000),
                "maxCallsInRequest": Int64(32),
                "maxObjectsInGet": Int64(100),
                "maxObjectsInSet": Int64(250),
                "maxDelayedSend": Int64(3600),
            ]),
            mailboxMode: MailboxMode.folders.rawValue
        )

        let seeded = try #require(AppEnvironment.makeSeededSession(from: account))
        #expect(seeded.apiUrl == "https://\(host)/jmap/api/")
        #expect(seeded.downloadUrl == "https://\(host)/dl/{accountId}/{blobId}/{name}")
        #expect(seeded.uploadUrl == "https://\(host)/ul/{accountId}/")
        #expect(seeded.eventSourceUrl == "https://\(host)/events")
        #expect(seeded.primaryMailAccountId == "acc-cold")
        #expect(seeded.primarySubmissionAccountId == "acc-cold")
        #expect(seeded.primaryContactsAccountId == "acc-cold")
        #expect(seeded.maxCallsInRequest == 32)
        #expect(seeded.maxObjectsInGet == 100)
        #expect(seeded.maxDelayedSend(for: "acc-cold") == 3600)
        #expect(seeded.mailCapability(for: "acc-cold")?.maxMailboxesPerEmail == 1)

        // Incomplete AccountRecord (missing apiUrl) returns nil safely
        var incomplete = account
        incomplete.apiUrl = nil
        #expect(AppEnvironment.makeSeededSession(from: incomplete) == nil)

        // End-to-end cold launch restoration seeds JMAPClient immediately using mock URLSession (zero real network!)
        try await db.writer.write { db in
            try account.save(db)
        }
        try keychain.setString("tok-cold", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc-cold", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("https://\(host)/jmap/session", forKey: AppEnvironment.CredentialKey.sessionURL)
        try keychain.setString("alex@example.com", forKey: AppEnvironment.CredentialKey.accountEmail)
        try keychain.setString("Alex Example", forKey: AppEnvironment.CredentialKey.accountDisplayName)

        let env = AppEnvironment(
            database: db,
            keychain: keychain,
            attachmentCache: cache,
            settings: AppSettings(defaults: defaults),
            router: AppRouter(),
            jmapURLSession: PushTestURLProtocol.makeSession()
        )
        // A notification tap that launches the app arrives before the session is restored.
        let tap = NotificationActionHandler()
        await tap.handle(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["threadId": "th-tapped", "emailId": "em-tapped", "accountId": "acc-cold"],
            environment: env
        )
        #expect(env.router.selectedThreadID == nil)

        env.start()
        #expect(env.isAuthenticated == true)
        #expect(env.router.selectedThreadID == "th-tapped")

        // A tap while running uncovers the thread; another account's notification is ignored.
        env.router.isSettingsPresented = true
        await tap.handle(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["threadId": "th-second", "accountId": "acc-cold"],
            environment: env
        )
        #expect(env.router.selectedThreadID == "th-second")
        #expect(env.router.isSettingsPresented == false)
        await tap.handle(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["threadId": "th-foreign", "accountId": "acc-other"],
            environment: env
        )
        #expect(env.router.selectedThreadID == "th-second")
        let restoredClient = try #require(env.jmapClient)
        let current = await restoredClient.currentSession()
        #expect(current?.apiUrl == "https://\(host)/jmap/api/")
        #expect(current?.downloadUrl == "https://\(host)/dl/{accountId}/{blobId}/{name}")
    }

    @Test("NSESyncHelper performs two-phase memory-bounded fetch and marks bodyFetched=true only for small complete untruncated emails")
    func nseSyncHelperSmallBodyFetchAndTruncationGuard() async throws {
        // Unit check: shouldMarkBodyFetched rejects hasAttachment==true when attachments is nil
        let missingAttachmentsEmail = Email(
            id: "em-no-att",
            size: 4096,
            hasAttachment: true,
            bodyValues: ["t1": EmailBodyValue(value: "hi", isTruncated: false)],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")],
            attachments: nil
        )
        #expect(NSESyncHelper.shouldMarkBodyFetched(for: missingAttachmentsEmail) == false)

        struct CapturedGetCall: Sendable {
            var ids: [String]?
            var fetchHTMLBodyValues: Bool?
            var fetchTextBodyValues: Bool?
            var maxBodyValueBytes: Int?
            var properties: [String]
        }

        let host = "nse-small-\(UUID().uuidString.lowercased()).test"
        let recordedGetCalls = Mutex<[CapturedGetCall]>([])

        PushTestURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            func jsonResp(_ obj: Any) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (resp, data)
            }
            if path == "/.well-known/jmap" {
                return try jsonResp([
                    "capabilities": ["urn:ietf:params:jmap:core": [:], "urn:ietf:params:jmap:mail": [:]],
                    "accounts": ["acc-nse": ["name": "NSE", "isPersonal": true, "isReadOnly": false, "accountCapabilities": ["urn:ietf:params:jmap:mail": [:]]]],
                    "primaryAccounts": ["urn:ietf:params:jmap:mail": "acc-nse"],
                    "username": "nse@example.com",
                    "apiUrl": "https://\(host)/jmap/api",
                    "downloadUrl": "https://\(host)/dl/{accountId}/{blobId}/{name}",
                    "uploadUrl": "https://\(host)/ul/{accountId}/",
                    "eventSourceUrl": "https://\(host)/es",
                    "state": "s1",
                ])
            }
            if path == "/jmap/api" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let calls = bodyObj["methodCalls"] as! [[Any]]

                // Phase 1: Email/query + Email/get (metadata)
                if calls.count == 2 {
                    let getCall = calls[1]
                    let getArgs = getCall[1] as! [String: Any]
                    let captured = CapturedGetCall(
                        ids: getArgs["ids"] as? [String],
                        fetchHTMLBodyValues: getArgs["fetchHTMLBodyValues"] as? Bool,
                        fetchTextBodyValues: getArgs["fetchTextBodyValues"] as? Bool,
                        maxBodyValueBytes: getArgs["maxBodyValueBytes"] as? Int,
                        properties: (getArgs["properties"] as? [String]) ?? []
                    )
                    recordedGetCalls.withLock { $0.append(captured) }

                    let qCallId = calls[0][2] as! String
                    let gCallId = getCall[2] as! String
                    return try jsonResp([
                        "methodResponses": [
                            ["Email/query", [
                                "accountId": "acc-nse",
                                "queryState": "qs1",
                                "canCalculateChanges": true,
                                "position": 0,
                                "ids": ["em-small", "em-large", "em-trunc"],
                            ], qCallId],
                            ["Email/get", [
                                "accountId": "acc-nse",
                                "state": "es1",
                                "list": [
                                    [
                                        "id": "em-small",
                                        "threadId": "th-small",
                                        "mailboxIds": ["mb-inbox": true],
                                        "keywords": [:],
                                        "size": 8192,
                                        "receivedAt": "2026-06-01T12:00:00Z",
                                        "from": [["name": "Sam", "email": "sam@example.com"]],
                                        "subject": "Small HTML Email",
                                        "preview": "Hello world",
                                        "hasAttachment": true,
                                    ],
                                    [
                                        "id": "em-large",
                                        "threadId": "th-large",
                                        "mailboxIds": ["mb-inbox": true],
                                        "keywords": [:],
                                        "size": 300_000,
                                        "receivedAt": "2026-06-01T12:01:00Z",
                                        "from": [["name": "Big", "email": "big@example.com"]],
                                        "subject": "Large Email",
                                        "preview": "Large body",
                                        "textBody": [["partId": "t2", "type": "text/plain"]],
                                        "bodyValues": [
                                            "t2": ["value": "Truncated snippet...", "isEncodingProblem": false, "isTruncated": true],
                                        ],
                                    ],
                                    [
                                        "id": "em-trunc",
                                        "threadId": "th-trunc",
                                        "mailboxIds": ["mb-inbox": true],
                                        "keywords": [:],
                                        "size": 120_000,
                                        "receivedAt": "2026-06-01T12:02:00Z",
                                        "from": [["name": "Trunc", "email": "trunc@example.com"]],
                                        "subject": "Truncated HTML",
                                        "preview": "Truncated",
                                    ],
                                ],
                                "notFound": [],
                            ], gCallId],
                        ],
                        "sessionState": "s1",
                    ])
                }

                // Phase 2: Email/get (fullBody ONLY for small candidates <= 256 KB within 512 KB budget)
                let getCall = calls[0]
                let getArgs = getCall[1] as! [String: Any]
                let captured = CapturedGetCall(
                    ids: getArgs["ids"] as? [String],
                    fetchHTMLBodyValues: getArgs["fetchHTMLBodyValues"] as? Bool,
                    fetchTextBodyValues: getArgs["fetchTextBodyValues"] as? Bool,
                    maxBodyValueBytes: getArgs["maxBodyValueBytes"] as? Int,
                    properties: (getArgs["properties"] as? [String]) ?? []
                )
                recordedGetCalls.withLock { $0.append(captured) }

                let gCallId = getCall[2] as! String
                return try jsonResp([
                    "methodResponses": [
                        ["Email/get", [
                            "accountId": "acc-nse",
                            "state": "es1",
                            "list": [
                                [
                                    "id": "em-small",
                                    "threadId": "th-small",
                                    "mailboxIds": ["mb-inbox": true],
                                    "keywords": [:],
                                    "size": 8192,
                                    "receivedAt": "2026-06-01T12:00:00Z",
                                    "from": [["name": "Sam", "email": "sam@example.com"]],
                                    "subject": "Small HTML Email",
                                    "preview": "Hello world",
                                    "hasAttachment": true,
                                    "textBody": [["partId": "t1", "type": "text/plain"]],
                                    "htmlBody": [["partId": "h1", "type": "text/html"]],
                                    "attachments": [["partId": "a1", "blobId": "b-pdf", "name": "notes.pdf", "type": "application/pdf", "size": 1024]],
                                    "bodyValues": [
                                        "t1": ["value": "Hello world", "isEncodingProblem": false, "isTruncated": false],
                                        "h1": ["value": "<p>Hello <b>world</b></p>", "isEncodingProblem": false, "isTruncated": false],
                                    ],
                                ],
                                [
                                    "id": "em-trunc",
                                    "threadId": "th-trunc",
                                    "mailboxIds": ["mb-inbox": true],
                                    "keywords": [:],
                                    "size": 120_000,
                                    "receivedAt": "2026-06-01T12:02:00Z",
                                    "from": [["name": "Trunc", "email": "trunc@example.com"]],
                                    "subject": "Truncated HTML",
                                    "preview": "Truncated",
                                    "textBody": [["partId": "t3", "type": "text/plain"]],
                                    "htmlBody": [["partId": "h3", "type": "text/html"]],
                                    "bodyValues": [
                                        "t3": ["value": "Short text", "isEncodingProblem": false, "isTruncated": false],
                                        "h3": ["value": "<p>Cut off...", "isEncodingProblem": false, "isTruncated": true],
                                    ],
                                ],
                            ],
                            "notFound": [],
                        ], gCallId],
                    ],
                    "sessionState": "s1",
                ])
            }
            return try jsonResp(["error": "unexpected"])
        }
        defer { PushTestURLProtocol.unregister(host: host) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nse-small-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("fastermail.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        try await mainDB.writer.write { db in
            try AccountRecord(accountId: "acc-nse", email: "nse@example.com", username: "nse@example.com").save(db)
            try MailboxRecord(accountId: "acc-nse", id: "mb-inbox", name: "Inbox", role: "inbox").save(db)
        }
        try mainDB.close()

        let client = JMAPClient(
            sessionURL: URL(string: "https://\(host)/.well-known/jmap")!,
            bearerToken: "tok-nse",
            urlSession: PushTestURLProtocol.makeSession()
        )
        let helper = NSESyncHelper(accountId: "acc-nse", client: client)
        let result = try await helper.syncNewInboxMessages(databaseURL: dbURL)
        #expect(result.wroteToDatabase == true)
        #expect(result.fetchedEmails.count == 3)

        // Verify two-phase bounded fetch:
        // Phase 1: lightweight NSE metadata (4096 B cap)
        // Phase 2: fullBody ONLY for em-small & em-trunc (em-large excluded BEFORE fetching!)
        let capturedCalls = recordedGetCalls.withLock { $0 }
        #expect(capturedCalls.count == 2)
        #expect(capturedCalls[0].maxBodyValueBytes == SyncEngineConfiguration.default.nseMaxBodyValueBytes)
        #expect(capturedCalls[0].fetchHTMLBodyValues == nil)

        #expect(capturedCalls[1].ids == ["em-small", "em-trunc"])
        #expect(capturedCalls[1].fetchHTMLBodyValues == true)
        #expect(capturedCalls[1].fetchTextBodyValues == true)
        #expect(capturedCalls[1].maxBodyValueBytes == NSESyncHelper.maxSmallBodyBytes)
        let fullProps = Set(capturedCalls[1].properties)
        #expect(fullProps.contains(EmailProperty.htmlBody))
        #expect(fullProps.contains(EmailProperty.attachments))

        // Verify persisted SQLite records
        let checkDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        defer { try? checkDB.close() }
        let (smallRec, largeRec, truncRec) = try await checkDB.reader.read { db in
            (
                try EmailRecord.fetchOne(accountId: "acc-nse", id: "em-small", in: db),
                try EmailRecord.fetchOne(accountId: "acc-nse", id: "em-large", in: db),
                try EmailRecord.fetchOne(accountId: "acc-nse", id: "em-trunc", in: db)
            )
        }

        // Small untruncated email: bodyFetched == true with HTML, text, and attachments persisted!
        #expect(smallRec?.bodyFetched == true)
        #expect(smallRec?.htmlBody == "<p>Hello <b>world</b></p>")
        #expect(smallRec?.textBody == "Hello world")
        let smallAttachments = StorageJSON.decode([EmailAttachmentValue].self, from: smallRec?.attachmentsJson) ?? []
        #expect(smallAttachments.map(\.blobId) == ["b-pdf"])

        // Large (> 256 KB) and truncated emails: bodyFetched == false AND zero truncated body values stored!
        #expect(largeRec?.bodyFetched == false)
        #expect(largeRec?.htmlBody == nil)
        #expect(largeRec?.textBody == nil)
        #expect(largeRec?.preview == "Large body")

        #expect(truncRec?.bodyFetched == false)
        #expect(truncRec?.htmlBody == nil)
        #expect(truncRec?.textBody == nil)
        #expect(truncRec?.preview == "Truncated")
    }
}

@Suite("Image Proxy Signing Tests")
@MainActor
struct ImageProxySigningTests {
    @Test("Proxy URLs name the device ID the Worker assigned, not the push client ID")
    func usesWorkerDeviceId() throws {
        let keychain = InMemoryKeychain()
        try keychain.setString("client-id", forKey: PushKeychainKey.deviceClientId)
        try keychain.setString("att-worker-id", forKey: PushKeychainKey.workerDeviceId)
        try keychain.setString(String(repeating: "ab", count: 32), forKey: PushKeychainKey.workerDeviceKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(
            database: try AppGroupDatabase.openInMemory(),
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory, maxBytes: 1024),
            settings: AppSettings(defaults: UserDefaults(suiteName: "proxy-\(UUID().uuidString)")!)
        )
        let rewriter = try #require(ThreadProxyFactory.makeRewriter(environment: environment))
        let url = try #require(rewriter.siteIconURL(forDomain: "example.com"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items?.first { $0.name == "did" }?.value == "att-worker-id")
    }
}
