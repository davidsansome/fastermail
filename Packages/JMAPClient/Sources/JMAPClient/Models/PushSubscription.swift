import Foundation

/// RFC 8291 Web Push encryption keys for `PushSubscription` (`p256dh` and `auth`, base64url-encoded).
public struct PushKeys: Sendable, Equatable, Codable {
    public let p256dh: String
    public let auth: String

    public init(p256dh: String, auth: String) {
        self.p256dh = p256dh
        self.auth = auth
    }
}

/// RFC 8620 §7.2 `PushSubscription` object.
public struct PushSubscription: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let deviceClientId: String?
    public let url: String?
    public let keys: PushKeys?
    public let verificationCode: String?
    public let expires: Date?
    public let types: [String]?

    public init(
        id: String,
        deviceClientId: String? = nil,
        url: String? = nil,
        keys: PushKeys? = nil,
        verificationCode: String? = nil,
        expires: Date? = nil,
        types: [String]? = nil
    ) {
        self.id = id
        self.deviceClientId = deviceClientId
        self.url = url
        self.keys = keys
        self.verificationCode = verificationCode
        self.expires = expires
        self.types = types
    }
}

/// Payload for creating a `PushSubscription` via `PushSubscription/set`.
public struct PushSubscriptionCreate: Sendable, Equatable, Codable {
    public let deviceClientId: String
    public let url: String
    public let keys: PushKeys?
    public let expires: Date?
    public let types: [String]?

    public init(
        deviceClientId: String,
        url: String,
        keys: PushKeys? = nil,
        expires: Date? = nil,
        types: [String]? = nil
    ) {
        self.deviceClientId = deviceClientId
        self.url = url
        self.keys = keys
        self.expires = expires
        self.types = types
    }
}

/// Typed `PatchObject` helpers for `PushSubscription/set` updates (verification, renewal, type updates).
public extension PatchObject {
    static func pushSubscriptionUpdate(
        verificationCode: String? = nil,
        expires: Date? = nil,
        types: [String]? = nil
    ) -> PatchObject {
        var patch = PatchObject()
        if let verificationCode {
            patch["verificationCode"] = .string(verificationCode)
        }
        if let expires {
            patch["expires"] = .string(JMAPCoding.formatUTCDate(expires))
        }
        if let types {
            patch["types"] = .array(types.map { .string($0) })
        }
        return patch
    }
}

// MARK: - JMAPClient PushSubscription Methods (RFC 8620 §7.2 — not account-scoped)

public extension JMAPClient {
    func getPushSubscriptions(
        ids: [String]? = nil,
        properties: [String]? = nil
    ) async throws -> GetResponse<PushSubscription> {
        try await executeChunkedGet(
            method: "PushSubscription/get",
            accountId: nil,
            ids: ids,
            properties: properties,
            using: [JMAPCapability.core]
        )
    }

    func setPushSubscriptions(
        create: [String: PushSubscriptionCreate]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil
    ) async throws -> SetResponse<PushSubscription> {
        let request = SetRequest(
            accountId: nil,
            ifInState: nil,
            create: create,
            update: update,
            destroy: destroy
        )
        return try await executeSingle(
            method: "PushSubscription/set",
            arguments: request,
            using: [JMAPCapability.core]
        )
    }
}
