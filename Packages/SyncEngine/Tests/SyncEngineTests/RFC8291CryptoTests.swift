import CryptoKit
import Foundation
import Storage
import Testing
@testable import SyncEngine

@Suite("RFC 8291 decryption, and what else the app and the extension share")
struct RFC8291CryptoTests {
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
        let uaPriv = Self.bytes("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")
        let auth = Self.bytes("a1a2a3a4a5a6a7a8b1b2b3b4b5b6b7b8")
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

    private static func bytes(_ hex: String) -> Data {
        let digits = hex.compactMap(\.hexDigitValue)
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
    }

    @Test("Nothing over 4200 bytes is decrypted, however it is encoded")
    func sizeCap() throws {
        let keyPair = RFC8291Crypto.generateKeyPair()
        func payload(count: Int) throws -> Data {
            let framing = 103 // header, delimiter and tag
            let payload = try RFC8291Crypto.encrypt(
                plaintext: Data(repeating: 0x41, count: count - framing),
                recipientPublicKeyData: keyPair.publicKeyData, authSecret: keyPair.authSecret
            )
            try #require(payload.count == count)
            return payload
        }

        let largest = try payload(count: 4200)
        #expect(try RFC8291Crypto.decrypt(payload: largest, keyPair: keyPair).count == 4097)
        #expect(try RFC8291Crypto.decrypt(encodedPayload: largest.base64EncodedString(), keyPair: keyPair).count == 4097)

        for count in [4201, 5000] {
            let tooLarge = try payload(count: count)
            #expect(throws: RFC8291CryptoError.payloadTooLarge) {
                try RFC8291Crypto.decrypt(payload: tooLarge, keyPair: keyPair)
            }
            for encoded in [tooLarge.base64EncodedString(), RFC8291Base64.encodeURL(tooLarge)] {
                #expect(throws: RFC8291CryptoError.payloadTooLarge) {
                    try RFC8291Crypto.decrypt(encodedPayload: encoded, keyPair: keyPair)
                }
            }
        }
    }

    @Test("A changed byte or another key is refused")
    func tampered() throws {
        let keyPair = RFC8291Crypto.generateKeyPair()
        var payload = try RFC8291Crypto.encrypt(
            plaintext: Data("Hello".utf8), recipientPublicKeyData: keyPair.publicKeyData, authSecret: keyPair.authSecret
        )
        #expect(throws: RFC8291CryptoError.decryptionFailed) {
            try RFC8291Crypto.decrypt(payload: payload, keyPair: RFC8291Crypto.generateKeyPair())
        }
        payload[payload.count - 1] ^= 1
        #expect(throws: RFC8291CryptoError.decryptionFailed) {
            try RFC8291Crypto.decrypt(payload: payload, keyPair: keyPair)
        }
    }

    @Test("The entitlements are read out of a provisioning profile's envelope")
    func provisioningProfile() {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Entitlements</key><dict>\
            <key>aps-environment</key><string>production</string></dict></dict></plist>
            """
        let profile = Data([0x30, 0x82, 0xFF, 0x00]) + Data(plist.utf8) + Data([0xA0, 0x80])
        #expect(ProvisioningProfile.entitlements(in: profile)?["aps-environment"] as? String == "production")
        #expect(ProvisioningProfile.entitlements(in: Data([0x30, 0x82])) == nil)
    }
}
