import CryptoKit
import Foundation
import Storage
#if canImport(DeviceCheck)
import DeviceCheck
#endif

/// Result of authenticating an outgoing request to `cloud/fastermail-worker`.
public struct WorkerAuthHeaders: Equatable, Sendable {
    public let headers: [String: String]
    /// Server-assigned deviceId when attested via App Attest (`nil` in dev-bypass mode).
    public let attestedDeviceId: String?

    public init(headers: [String: String], attestedDeviceId: String? = nil) {
        self.headers = headers
        self.attestedDeviceId = attestedDeviceId
    }
}

/// Abstracts client authentication to `cloud/fastermail-worker` so production uses Apple App Attest
/// (`DCAppAttestService`) while debug/tests can use `X-Dev-Attest-Bypass` or custom mocks.
public protocol PushWorkerAuthProviding: Sendable {
    func authHeaders(
        for method: String,
        pathAndQuery: String,
        rawBody: Data?,
        workerBaseURL: URL,
        urlSession: URLSession
    ) async throws -> WorkerAuthHeaders
}

/// Errors surfaced during App Attest key generation, attestation, or assertion signing.
public enum AppAttestProviderError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedOnDevice
    case attestationFailed(String)
    case assertionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOnDevice:
            return "Apple App Attest is not supported on this device."
        case .attestationFailed(let reason):
            return "App Attest key attestation failed: \(reason)"
        case .assertionFailed(let reason):
            return "App Attest assertion generation failed: \(reason)"
        }
    }
}

/// Computes canonical `clientDataHash` matching `cloud/fastermail-worker/src/appAttest.ts`:
/// `SHA-256(rawBody)` for body-bearing requests, or `SHA-256("METHOD /path?query")` for bodyless requests.
public enum WorkerClientDataHasher: Sendable {
    public static func clientDataHash(
        method: String,
        pathAndQuery: String,
        rawBody: Data?
    ) -> Data {
        let input: Data
        if let rawBody, !rawBody.isEmpty {
            input = rawBody
        } else {
            input = Data("\(method.uppercased()) \(pathAndQuery)".utf8)
        }
        return Data(SHA256.hash(data: input))
    }
}

/// Dev-mode Worker authentication using `X-Dev-Attest-Bypass` (matching `checkDevAttestBypass`
/// when `DEV_MODE === "true"` on the Worker).
public struct DevBypassWorkerAuthProvider: PushWorkerAuthProviding {
    public let bypassSecret: String
    public let keyId: String?

    public init(bypassSecret: String, keyId: String? = nil) {
        self.bypassSecret = bypassSecret
        self.keyId = keyId
    }

    public func authHeaders(
        for method: String,
        pathAndQuery: String,
        rawBody: Data?,
        workerBaseURL: URL,
        urlSession: URLSession
    ) async throws -> WorkerAuthHeaders {
        var headers = ["X-Dev-Attest-Bypass": bypassSecret]
        if let keyId, !keyId.isEmpty {
            headers["X-App-Attest-Key-Id"] = keyId
        }
        return WorkerAuthHeaders(headers: headers, attestedDeviceId: nil)
    }
}

/// Production Apple App Attest authentication provider (`DCAppAttestService`) with optional
/// dev-bypass fallback for Simulator / local development builds.
public actor AppAttestWorkerAuthProvider: PushWorkerAuthProviding {
    private let keychain: any KeychainStoring
    private let devBypassSecret: String?

    public init(
        keychain: any KeychainStoring,
        devBypassSecret: String? = nil
    ) {
        self.keychain = keychain
        self.devBypassSecret = devBypassSecret
    }

    public func authHeaders(
        for method: String,
        pathAndQuery: String,
        rawBody: Data?,
        workerBaseURL: URL,
        urlSession: URLSession
    ) async throws -> WorkerAuthHeaders {
        if let devBypassSecret, !devBypassSecret.isEmpty {
            return WorkerAuthHeaders(
                headers: ["X-Dev-Attest-Bypass": devBypassSecret],
                attestedDeviceId: nil
            )
        }

        #if canImport(DeviceCheck) && !targetEnvironment(simulator)
        let service = DCAppAttestService.shared
        guard service.isSupported else {
            throw AppAttestProviderError.unsupportedOnDevice
        }

        let (keyId, deviceId) = try await ensureAttestedKey(
            service: service,
            workerBaseURL: workerBaseURL,
            urlSession: urlSession
        )

        let clientDataHash = WorkerClientDataHasher.clientDataHash(
            method: method,
            pathAndQuery: pathAndQuery,
            rawBody: rawBody
        )
        let assertion: Data
        do {
            assertion = try await service.generateAssertion(keyId, clientDataHash: clientDataHash)
        } catch {
            throw AppAttestProviderError.assertionFailed(error.localizedDescription)
        }

        return WorkerAuthHeaders(
            headers: [
                "X-App-Attest-Key-Id": keyId,
                "X-App-Attest-Assertion": assertion.base64EncodedString(),
            ],
            attestedDeviceId: deviceId
        )
        #else
        throw AppAttestProviderError.unsupportedOnDevice
        #endif
    }

    #if canImport(DeviceCheck) && !targetEnvironment(simulator)
    private func ensureAttestedKey(
        service: DCAppAttestService,
        workerBaseURL: URL,
        urlSession: URLSession
    ) async throws -> (keyId: String, deviceId: String?) {
        let existingKeyId = try? keychain.string(forKey: PushKeychainKey.appAttestKeyId)
        let isVerified = (try? keychain.string(forKey: PushKeychainKey.appAttestVerified)) == "1"
        let storedDeviceId = try? keychain.string(forKey: PushKeychainKey.workerDeviceId)

        if let existingKeyId, !existingKeyId.isEmpty, isVerified {
            return (existingKeyId, storedDeviceId)
        }

        let keyId: String
        if let existingKeyId, !existingKeyId.isEmpty {
            keyId = existingKeyId
        } else {
            keyId = try await service.generateKey()
            try keychain.setString(keyId, forKey: PushKeychainKey.appAttestKeyId)
        }

        // Step 1: Request single-use server challenge
        let challengeURL = workerBaseURL.appendingPathComponent("push/attest/challenge")
        var challengeReq = URLRequest(url: challengeURL)
        challengeReq.httpMethod = "POST"
        challengeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        challengeReq.httpBody = try JSONEncoder().encode(WorkerAttestChallengeRequest(keyId: keyId))

        let (challengeData, challengeResp) = try await urlSession.data(for: challengeReq)
        guard let challengeHTTP = challengeResp as? HTTPURLResponse,
              (200..<300).contains(challengeHTTP.statusCode)
        else {
            throw AppAttestProviderError.attestationFailed("Failed to obtain attestation challenge")
        }
        let challengeBody = try JSONDecoder().decode(WorkerAttestChallengeResponse.self, from: challengeData)

        // Step 2: Generate Apple attestation object binding keyId to SHA-256(challenge)
        let challengeHash = Data(SHA256.hash(data: Data(challengeBody.challenge.utf8)))
        let attestationObject = try await service.attestKey(keyId, clientDataHash: challengeHash)

        // Step 3: Verify attestation on Worker and store server-derived deviceId
        let verifyURL = workerBaseURL.appendingPathComponent("push/attest")
        var verifyReq = URLRequest(url: verifyURL)
        verifyReq.httpMethod = "POST"
        verifyReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        verifyReq.httpBody = try JSONEncoder().encode(
            WorkerAttestVerifyRequest(
                keyId: keyId,
                challenge: challengeBody.challenge,
                attestationObject: attestationObject.base64EncodedString()
            )
        )

        let (verifyData, verifyResp) = try await urlSession.data(for: verifyReq)
        guard let verifyHTTP = verifyResp as? HTTPURLResponse else {
            throw AppAttestProviderError.attestationFailed("Invalid attestation response")
        }
        if verifyHTTP.statusCode == 409 {
            // Key was already attested on server; mark verified locally.
            try keychain.setString("1", forKey: PushKeychainKey.appAttestVerified)
            return (keyId, storedDeviceId)
        }
        guard (200..<300).contains(verifyHTTP.statusCode) else {
            throw AppAttestProviderError.attestationFailed("Server rejected attestation (HTTP \(verifyHTTP.statusCode))")
        }

        let verified = try JSONDecoder().decode(WorkerAttestVerifyResponse.self, from: verifyData)
        try keychain.setString("1", forKey: PushKeychainKey.appAttestVerified)
        try keychain.setString(verified.deviceId, forKey: PushKeychainKey.workerDeviceId)
        return (keyId, verified.deviceId)
    }
    #endif
}
