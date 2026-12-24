import Foundation
@testable import Fastermail

/// Dev-mode Worker authentication using `X-Dev-Attest-Bypass` (matching `checkDevAttestBypass`
/// when `DEV_MODE === "true"` on the Worker).
struct DevBypassWorkerAuthProvider: PushWorkerAuthProviding {
    let bypassSecret: String
    let keyId: String?

    init(bypassSecret: String, keyId: String? = nil) {
        self.bypassSecret = bypassSecret
        self.keyId = keyId
    }

    func authHeaders(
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
