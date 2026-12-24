import CryptoKit
import Foundation
import JMAPClient
import Storage

/// Shared App Group Keychain keys used by both the main app and the Notification Service Extension.
/// All items are persisted via `SharedKeychain` with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
public enum PushKeychainKey: Sendable {
    public static let rfc8291PrivateKey = "push.rfc8291.privateKey"
    public static let rfc8291AuthSecret = "push.rfc8291.authSecret"
    public static let deviceClientId = "push.deviceClientId"
    public static let workerDeviceId = "push.worker.deviceId"
    public static let workerDeviceKey = "push.worker.deviceKey"
    /// ``WorkerProxyKey``. `workerDeviceKey` is where builds before it kept the key alone.
    public static let workerProxyKey = "push.worker.proxyKey"
    public static let workerChannelId = "push.worker.channelId"
    public static let workerAlertURL = "push.worker.alertURL"
    public static let workerSyncURL = "push.worker.syncURL"
    public static let jmapAlertSubscriptionId = "push.jmap.alertSubscriptionId"
    public static let jmapSyncSubscriptionId = "push.jmap.syncSubscriptionId"
    public static let apnsDeviceToken = "push.apns.deviceToken"
    public static let lastRegisteredApnsToken = "push.apns.lastRegisteredToken"
    /// Hash of the Fastmail credentials the Worker channel was registered with.
    public static let workerFastmailCredentialsHash = "push.worker.fastmailCredentialsHash"
    public static let apnsEnvironment = "push.apns.environment"
    public static let appAttestKeyId = "push.appAttest.keyId"
    public static let appAttestVerified = "push.appAttest.verified"
}

/// Errors thrown by pure-CryptoKit RFC 8291 (`aes128gcm`) operations.
public enum RFC8291CryptoError: Error, Equatable, Sendable, LocalizedError {
    case invalidPrivateKey
    case invalidPublicKey
    case invalidAuthSecret
    case invalidBase64
    case payloadTooShort
    case payloadTooLarge
    case invalidRecordSize(UInt32)
    case invalidKeyIDLength(Int)
    case decryptionFailed
    case invalidPaddingDelimiter
    case trailingRecordsAfterFinal

    public var errorDescription: String? {
        switch self {
        case .invalidPrivateKey:
            return "Invalid P-256 private key representation."
        case .invalidPublicKey:
            return "Invalid uncompressed P-256 public key (expected 65 bytes starting with 0x04)."
        case .invalidAuthSecret:
            return "Invalid RFC 8291 auth secret (expected 16 bytes)."
        case .invalidBase64:
            return "Invalid base64 or base64url encoded payload."
        case .payloadTooShort:
            return "RFC 8291 payload is truncated."
        case .payloadTooLarge:
            return "RFC 8291 payload exceeds the 4200-byte maximum."
        case .invalidRecordSize(let rs):
            return "Invalid RFC 8188 record size (\(rs); minimum is 18)."
        case .invalidKeyIDLength(let len):
            return "Invalid RFC 8291 keyid length (\(len); expected 65)."
        case .decryptionFailed:
            return "RFC 8291 AES-128-GCM decryption or authentication failed."
        case .invalidPaddingDelimiter:
            return "Invalid RFC 8291 record padding delimiter."
        case .trailingRecordsAfterFinal:
            return "Unexpected trailing ciphertext after final RFC 8188 record."
        }
    }
}

/// Unpadded RFC 4648 §5 Base64URL helpers with tolerant decoding for both standard Base64 and Base64URL.
public enum RFC8291Base64: Sendable {
    public static func encodeURL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeFlexible(_ string: String) -> Data? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var normalized = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }
}

/// Client-side RFC 8291 Web Push key material (`p256dh` P-256 ECDH keypair + 16-byte `auth` secret).
public struct RFC8291KeyPair: Equatable, Sendable {
    /// 32-byte raw P-256 private scalar (`P256.KeyAgreement.PrivateKey.rawRepresentation`).
    public let privateKeyData: Data
    /// 65-byte uncompressed X9.63 P-256 public key (`0x04 || x || y`).
    public let publicKeyData: Data
    /// 16-byte random authentication secret.
    public let authSecret: Data

    public init(privateKeyData: Data, authSecret: Data) throws {
        guard authSecret.count == 16 else {
            throw RFC8291CryptoError.invalidAuthSecret
        }
        guard let privateKey = try? P256.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData) else {
            throw RFC8291CryptoError.invalidPrivateKey
        }
        let pub = privateKey.publicKey.x963Representation
        guard pub.count == 65, pub.first == 0x04 else {
            throw RFC8291CryptoError.invalidPublicKey
        }
        self.privateKeyData = privateKey.rawRepresentation
        self.publicKeyData = pub
        self.authSecret = authSecret
    }

    fileprivate init(validatedPrivateKeyData: Data, publicKeyData: Data, authSecret: Data) {
        self.privateKeyData = validatedPrivateKeyData
        self.publicKeyData = publicKeyData
        self.authSecret = authSecret
    }

    /// Unpadded base64url-encoded 65-byte uncompressed P-256 public key for JMAP `PushSubscription.keys.p256dh`.
    public var p256dhBase64URL: String {
        RFC8291Base64.encodeURL(publicKeyData)
    }

    /// Unpadded base64url-encoded 16-byte authentication secret for JMAP `PushSubscription.keys.auth`.
    public var authBase64URL: String {
        RFC8291Base64.encodeURL(authSecret)
    }

    /// JMAP `PushKeys` value ready to attach to `PushSubscriptionCreate`.
    public var pushKeys: PushKeys {
        PushKeys(p256dh: p256dhBase64URL, auth: authBase64URL)
    }
}

/// Pure-CryptoKit RFC 8291 + RFC 8188 (`aes128gcm`) Web Push encryption and decryption, for the app and the
/// Notification Service Extension.
///
/// Wire-compatible with Fastmail JMAP Web Push and `Tools/FakeJMAPServer/src/webpush.ts`:
/// - ECDH on P-256 (`prime256v1`)
/// - `IKM = HKDF-SHA256(salt: auth_secret, ikm: ecdh_secret, info: "WebPush: info\0" || ua_public || as_public, L: 32)`
/// - `CEK = HKDF-SHA256(salt: header_salt, ikm: IKM, info: "Content-Encoding: aes128gcm\0", L: 16)`
/// - `NONCE = HKDF-SHA256(salt: header_salt, ikm: IKM, info: "Content-Encoding: nonce\0", L: 12)`
/// - AES-128-GCM with RFC 8188 record framing (`0x01` intermediate, `0x02` final + optional `0x00` padding).
public enum RFC8291Crypto: Sendable {
    public static let maxPayloadBytes = 4200
    /// Maximum Base64/Base64URL character length corresponding to `maxPayloadBytes` (+ padding).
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

    // MARK: - Key Generation & Shared Keychain Persistence

    /// Generates a fresh P-256 ECDH keypair and 16-byte CSPRNG auth secret via `SymmetricKey(size: .bits128)`.
    public static func generateKeyPair() -> RFC8291KeyPair {
        let privateKey = P256.KeyAgreement.PrivateKey()
        let authSecret = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        return RFC8291KeyPair(
            validatedPrivateKeyData: privateKey.rawRepresentation,
            publicKeyData: privateKey.publicKey.x963Representation,
            authSecret: authSecret
        )
    }

    /// Loads an existing RFC 8291 keypair from the shared Keychain, or generates and persists a new one.
    public static func loadOrGenerateKeyPair(keychain: any KeychainStoring) throws -> RFC8291KeyPair {
        if let existing = try loadKeyPair(keychain: keychain) {
            return existing
        }
        let generated = generateKeyPair()
        try saveKeyPair(generated, keychain: keychain)
        return generated
    }

    /// Loads an existing RFC 8291 keypair from the shared Keychain if present and valid.
    public static func loadKeyPair(keychain: any KeychainStoring) throws -> RFC8291KeyPair? {
        guard let privateKeyData = try keychain.data(forKey: PushKeychainKey.rfc8291PrivateKey),
              let authSecret = try keychain.data(forKey: PushKeychainKey.rfc8291AuthSecret)
        else {
            return nil
        }
        return try RFC8291KeyPair(privateKeyData: privateKeyData, authSecret: authSecret)
    }

    /// Persists an RFC 8291 keypair into the shared Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
    public static func saveKeyPair(_ keyPair: RFC8291KeyPair, keychain: any KeychainStoring) throws {
        try keychain.setData(keyPair.privateKeyData, forKey: PushKeychainKey.rfc8291PrivateKey)
        try keychain.setData(keyPair.authSecret, forKey: PushKeychainKey.rfc8291AuthSecret)
    }

    // MARK: - Decryption (RFC 8291 / RFC 8188 aes128gcm)

    /// Decrypts a Base64 or Base64URL encoded RFC 8291 (`aes128gcm`) payload.
    public static func decrypt(encodedPayload: String, keyPair: RFC8291KeyPair) throws -> Data {
        let trimmed = encodedPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maxEncodedPayloadLength else {
            throw RFC8291CryptoError.payloadTooLarge
        }
        guard let rawPayload = RFC8291Base64.decodeFlexible(trimmed) else {
            throw RFC8291CryptoError.invalidBase64
        }
        return try decrypt(payload: rawPayload, keyPair: keyPair)
    }

    /// Decrypts a raw RFC 8291 (`aes128gcm`) binary payload using `keyPair`.
    public static func decrypt(payload: Data, keyPair: RFC8291KeyPair) throws -> Data {
        try decrypt(
            payload: payload,
            privateKeyData: keyPair.privateKeyData,
            authSecret: keyPair.authSecret
        )
    }

    /// Decrypts a raw RFC 8291 (`aes128gcm`) binary payload using a 32-byte raw P-256 private key and 16-byte auth secret.
    public static func decrypt(
        payload: Data,
        privateKeyData: Data,
        authSecret: Data
    ) throws -> Data {
        guard authSecret.count == 16 else {
            throw RFC8291CryptoError.invalidAuthSecret
        }
        guard let uaPrivateKey = try? P256.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData) else {
            throw RFC8291CryptoError.invalidPrivateKey
        }

        // Bound memory/CPU in the 24 MB NSE budget (RFC 8030 Web Push payloads <= 4 KB + framing).
        guard payload.count <= maxPayloadBytes else {
            throw RFC8291CryptoError.payloadTooLarge
        }

        // Minimum header: 16 (salt) + 4 (rs) + 1 (idlen) = 21 bytes
        guard payload.count >= keyIDOffset else {
            throw RFC8291CryptoError.payloadTooShort
        }

        let bytes = [UInt8](payload)
        let salt = Data(bytes[0..<saltLength])
        let recordSize: UInt32 =
            (UInt32(bytes[recordSizeOffset]) << 24) |
            (UInt32(bytes[recordSizeOffset + 1]) << 16) |
            (UInt32(bytes[recordSizeOffset + 2]) << 8) |
            UInt32(bytes[recordSizeOffset + 3])

        guard recordSize >= minimumRecordSize else {
            throw RFC8291CryptoError.invalidRecordSize(recordSize)
        }

        let keyIDLength = Int(bytes[keyIDLengthOffset])
        guard keyIDLength == uncompressedP256KeyLength else {
            throw RFC8291CryptoError.invalidKeyIDLength(keyIDLength)
        }

        let bodyOffset = keyIDOffset + keyIDLength
        guard bytes.count >= bodyOffset + gcmTagLength + 1 else {
            throw RFC8291CryptoError.payloadTooShort
        }

        let asPublicData = Data(bytes[keyIDOffset..<bodyOffset])
        guard asPublicData.first == 0x04,
              let asPublicKey = try? P256.KeyAgreement.PublicKey(x963Representation: asPublicData)
        else {
            throw RFC8291CryptoError.invalidPublicKey
        }

        let uaPublicData = uaPrivateKey.publicKey.x963Representation
        let sharedSecret: SharedSecret
        do {
            sharedSecret = try uaPrivateKey.sharedSecretFromKeyAgreement(with: asPublicKey)
        } catch {
            throw RFC8291CryptoError.decryptionFailed
        }

        let (cek, baseNonce) = deriveCEKAndNonce(
            sharedSecret: sharedSecret,
            authSecret: authSecret,
            uaPublicData: uaPublicData,
            asPublicData: asPublicData,
            salt: salt
        )

        // Decrypt one or more RFC 8188 records.
        let recordSizeInt = Int(recordSize)
        var offset = bodyOffset
        var seqNo: UInt64 = 0
        var plaintext = Data()
        var sawFinalRecord = false

        while offset < bytes.count {
            if sawFinalRecord {
                throw RFC8291CryptoError.trailingRecordsAfterFinal
            }
            let remaining = bytes.count - offset
            let chunkLen = min(recordSizeInt, remaining)
            guard chunkLen > gcmTagLength else {
                throw RFC8291CryptoError.payloadTooShort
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
                throw RFC8291CryptoError.decryptionFailed
            }

            // Strip trailing 0x00 padding bytes and inspect delimiter (0x01 intermediate, 0x02 final).
            var end = decryptedRecord.count - 1
            while end >= 0 && decryptedRecord[end] == 0x00 {
                end -= 1
            }
            guard end >= 0 else {
                throw RFC8291CryptoError.invalidPaddingDelimiter
            }
            let delimiter = decryptedRecord[end]
            let isLastSlice = (offset + chunkLen) == bytes.count

            if delimiter == 0x02 {
                guard isLastSlice else {
                    throw RFC8291CryptoError.trailingRecordsAfterFinal
                }
                sawFinalRecord = true
            } else if delimiter == 0x01 {
                guard !isLastSlice else {
                    throw RFC8291CryptoError.invalidPaddingDelimiter
                }
            } else {
                throw RFC8291CryptoError.invalidPaddingDelimiter
            }

            if end > 0 {
                plaintext.append(decryptedRecord.subdata(in: 0..<end))
            }

            offset += chunkLen
            seqNo += 1
        }

        guard sawFinalRecord else {
            throw RFC8291CryptoError.invalidPaddingDelimiter
        }

        return plaintext
    }

    // MARK: - Encryption (RFC 8291 / RFC 8188 aes128gcm — Test & Interop Helper)

    /// Encrypts plaintext using RFC 8291 (`aes128gcm`), matching `Tools/FakeJMAPServer/src/webpush.ts`.
    public static func encrypt(
        plaintext: Data,
        recipientPublicKeyData: Data,
        authSecret: Data,
        salt: Data? = nil,
        ephemeralPrivateKey: P256.KeyAgreement.PrivateKey? = nil,
        recordSize: UInt32? = nil
    ) throws -> Data {
        guard recipientPublicKeyData.count == uncompressedP256KeyLength,
              recipientPublicKeyData.first == 0x04,
              let uaPublicKey = try? P256.KeyAgreement.PublicKey(x963Representation: recipientPublicKeyData)
        else {
            throw RFC8291CryptoError.invalidPublicKey
        }
        guard authSecret.count == 16 else {
            throw RFC8291CryptoError.invalidAuthSecret
        }

        let asPrivateKey = ephemeralPrivateKey ?? P256.KeyAgreement.PrivateKey()
        let asPublicData = asPrivateKey.publicKey.x963Representation
        let actualSalt = salt ?? randomBytes(count: saltLength)
        guard actualSalt.count == saltLength else {
            throw RFC8291CryptoError.payloadTooShort
        }

        let sharedSecret = try asPrivateKey.sharedSecretFromKeyAgreement(with: uaPublicKey)
        let (cek, baseNonce) = deriveCEKAndNonce(
            sharedSecret: sharedSecret,
            authSecret: authSecret,
            uaPublicData: recipientPublicKeyData,
            asPublicData: asPublicData,
            salt: actualSalt
        )

        var paddedPlaintext = plaintext
        paddedPlaintext.append(0x02) // final record delimiter

        let nonce = try AES.GCM.Nonce(data: baseNonce)
        let sealedBox = try AES.GCM.seal(paddedPlaintext, using: cek, nonce: nonce)

        let rs = recordSize ?? UInt32(max(4096, plaintext.count + 17))
        guard rs >= minimumRecordSize else {
            throw RFC8291CryptoError.invalidRecordSize(rs)
        }

        var output = Data()
        output.reserveCapacity(keyIDOffset + asPublicData.count + sealedBox.ciphertext.count + gcmTagLength)
        output.append(actualSalt)
        var bigEndianRS = rs.bigEndian
        withUnsafeBytes(of: &bigEndianRS) { output.append(contentsOf: $0) }
        output.append(UInt8(asPublicData.count))
        output.append(asPublicData)
        output.append(sealedBox.ciphertext)
        output.append(sealedBox.tag)
        return output
    }

    // MARK: - Internal Key Derivation Helpers

    private static func deriveCEKAndNonce(
        sharedSecret: SharedSecret,
        authSecret: Data,
        uaPublicData: Data,
        asPublicData: Data,
        salt: Data
    ) -> (cek: SymmetricKey, nonce: Data) {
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
        let nonceData = nonceKey.withUnsafeBytes { Data($0) }
        return (cek, nonceData)
    }

    private static func xorNonce(_ baseNonce: Data, sequenceNumber: UInt64) -> Data {
        guard sequenceNumber != 0 else { return baseNonce }
        var result = [UInt8](baseNonce)
        for i in 0..<8 {
            let shift = (7 - i) * 8
            let seqByte = UInt8((sequenceNumber >> shift) & 0xff)
            result[4 + i] ^= seqByte
        }
        return Data(result)
    }

    private static func randomBytes(count: Int) -> Data {
        if count == 16 {
            return SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        }
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
        }
        return Data(bytes)
    }
}
