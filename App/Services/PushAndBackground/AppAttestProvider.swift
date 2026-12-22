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

    /// Called when the Push Worker rejects an authenticated request with HTTP 401/403.
    /// Returns `true` if stale attestation/auth state was cleared and the caller should retry once.
    func handleAuthFailure(statusCode: Int, message: String) async -> Bool
}

public extension PushWorkerAuthProviding {
    func handleAuthFailure(statusCode: Int, message: String) async -> Bool {
        false
    }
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
    private static let installMarkerKey = "fastermail.appAttest.installMarker"

    private let keychain: any KeychainStoring
    private let devBypassSecret: String?
    private let userDefaults: UserDefaults
    private var inFlightAttestation: Task<(keyId: String, deviceId: String?), Error>?

    public init(
        keychain: any KeychainStoring,
        devBypassSecret: String? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.keychain = keychain
        self.devBypassSecret = devBypassSecret
        self.userDefaults = userDefaults
    }

    public func handleAuthFailure(statusCode: Int, message: String) async -> Bool {
        guard devBypassSecret == nil || devBypassSecret?.isEmpty == true else {
            return false
        }
        guard statusCode == 401 || statusCode == 403 else {
            return false
        }
        clearStaleAttestationState()
        return true
    }

    private func clearStaleAttestationState() {
        inFlightAttestation?.cancel()
        inFlightAttestation = nil
        try? keychain.delete(forKey: PushKeychainKey.appAttestKeyId)
        try? keychain.delete(forKey: PushKeychainKey.appAttestVerified)
        // A key from an earlier build is paired with its deviceId while that is still known.
        _ = WorkerProxyKey.load(from: keychain)
        try? keychain.delete(forKey: PushKeychainKey.workerDeviceId)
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

        // Keychain items survive app deletion, but App Attest keys do not.
        // If our per-install UserDefaults marker is absent, clear stale App Attest keys proactively.
        if userDefaults.string(forKey: Self.installMarkerKey) == nil {
            clearStaleAttestationState()
            userDefaults.set(UUID().uuidString, forKey: Self.installMarkerKey)
        }

        let clientDataHash = WorkerClientDataHasher.clientDataHash(
            method: method,
            pathAndQuery: pathAndQuery,
            rawBody: rawBody
        )

        for attempt in 0..<2 {
            let (keyId, deviceId) = try await ensureAttestedKeySerialized(
                service: service,
                workerBaseURL: workerBaseURL,
                urlSession: urlSession
            )

            do {
                let assertion = try await service.generateAssertion(keyId, clientDataHash: clientDataHash)
                return WorkerAuthHeaders(
                    headers: [
                        "X-App-Attest-Key-Id": keyId,
                        "X-App-Attest-Assertion": assertion.base64EncodedString(),
                    ],
                    attestedDeviceId: deviceId
                )
            } catch {
                // After reinstall or Secure Enclave reset, generateAssertion fails with DCError.invalidKey.
                // Clear stale key state and re-attest once cleanly.
                if attempt == 0, Self.isInvalidKeyError(error) {
                    clearStaleAttestationState()
                    continue
                }
                throw AppAttestProviderError.assertionFailed(error.localizedDescription)
            }
        }
        throw AppAttestProviderError.assertionFailed("Failed to generate App Attest assertion after re-attestation.")
        #else
        throw AppAttestProviderError.unsupportedOnDevice
        #endif
    }

    #if canImport(DeviceCheck) && !targetEnvironment(simulator)
    private static func isInvalidKeyError(_ error: Error) -> Bool {
        if let dcError = error as? DCError, dcError.code == .invalidKey {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == DCErrorDomain && nsError.code == DCError.Code.invalidKey.rawValue
    }

    /// Serializes key generation + attestation across concurrent callers so two App Attest keys
    /// are never created simultaneously.
    private func ensureAttestedKeySerialized(
        service: DCAppAttestService,
        workerBaseURL: URL,
        urlSession: URLSession
    ) async throws -> (keyId: String, deviceId: String?) {
        if let existingTask = inFlightAttestation {
            return try await existingTask.value
        }

        let task = Task<(keyId: String, deviceId: String?), Error> {
            try await self.performEnsureAttestedKey(
                service: service,
                workerBaseURL: workerBaseURL,
                urlSession: urlSession
            )
        }
        inFlightAttestation = task
        defer {
            if inFlightAttestation == task {
                inFlightAttestation = nil
            }
        }
        return try await task.value
    }

    private func performEnsureAttestedKey(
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

        for attempt in 0..<2 {
            let currentKeyId = try? keychain.string(forKey: PushKeychainKey.appAttestKeyId)
            let keyId: String
            if let currentKeyId, !currentKeyId.isEmpty {
                keyId = currentKeyId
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
                let status = (challengeResp as? HTTPURLResponse)?.statusCode ?? -1
                let detail = Self.extractServerError(from: challengeData)
                throw AppAttestProviderError.attestationFailed(
                    "Failed to obtain attestation challenge (HTTP \(status)\(detail.map { ": \($0)" } ?? ""))"
                )
            }
            let challengeBody = try JSONDecoder().decode(WorkerAttestChallengeResponse.self, from: challengeData)

            // Step 2: Generate Apple attestation object binding keyId to SHA-256(challenge)
            let challengeHash = Data(SHA256.hash(data: Data(challengeBody.challenge.utf8)))
            let attestationObject: Data
            do {
                attestationObject = try await service.attestKey(keyId, clientDataHash: challengeHash)
            } catch {
                if attempt == 0, Self.isInvalidKeyError(error) {
                    try? keychain.delete(forKey: PushKeychainKey.appAttestKeyId)
                    try? keychain.delete(forKey: PushKeychainKey.appAttestVerified)
                    continue
                }
                throw AppAttestProviderError.attestationFailed(error.localizedDescription)
            }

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
                let detail = Self.extractServerError(from: verifyData)
                throw AppAttestProviderError.attestationFailed(
                    "Server rejected attestation (HTTP \(verifyHTTP.statusCode)\(detail.map { ": \($0)" } ?? ""))"
                )
            }

            let verified = try JSONDecoder().decode(WorkerAttestVerifyResponse.self, from: verifyData)
            try keychain.setString("1", forKey: PushKeychainKey.appAttestVerified)
            try keychain.setString(verified.deviceId, forKey: PushKeychainKey.workerDeviceId)
            return (keyId, verified.deviceId)
        }

        throw AppAttestProviderError.attestationFailed("Failed to attest App Attest key after retry.")
    }

    private static func extractServerError(from data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? String,
           !err.isEmpty
        {
            return err
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            return String(raw.prefix(200))
        }
        return nil
    }
    #endif
}
