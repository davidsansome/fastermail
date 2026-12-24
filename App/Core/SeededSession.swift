import Foundation
import JMAPClient
import Storage

extension AppEnvironment {
    /// Reconstructs a cold-launch `JMAPSession` from a persisted `AccountRecord` so initial
    /// `Email/get` and attachment downloads can execute immediately without waiting on `GET /jmap/session`.
    public nonisolated static func makeSeededSession(from account: AccountRecord) -> JMAPSession? {
        guard let apiUrl = account.apiUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiUrl.isEmpty,
              URL(string: apiUrl) != nil,
              let downloadUrl = account.downloadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !downloadUrl.isEmpty,
              let uploadUrl = account.uploadUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uploadUrl.isEmpty,
              let eventSourceUrl = account.eventSourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !eventSourceUrl.isEmpty
        else {
            return nil
        }

        let coreCap = StorageJSON.decode(CoreCapability.self, from: account.limitsJson) ?? CoreCapability()
        let coreCapJSON: JSONValue = [
            "maxSizeUpload": .int(coreCap.maxSizeUpload),
            "maxConcurrentUpload": .int(Int64(coreCap.maxConcurrentUpload)),
            "maxSizeRequest": .int(coreCap.maxSizeRequest),
            "maxConcurrentRequests": .int(Int64(coreCap.maxConcurrentRequests)),
            "maxCallsInRequest": .int(Int64(coreCap.maxCallsInRequest)),
            "maxObjectsInGet": .int(Int64(coreCap.maxObjectsInGet)),
            "maxObjectsInSet": .int(Int64(coreCap.maxObjectsInSet)),
            "collationAlgorithms": .array(coreCap.collationAlgorithms.map { .string($0) }),
        ]

        // `capabilitiesJson` may be either `[String: JSONValue]` (from `persistAccountAndCredentials`)
        // or `[String: Bool]` (from `SyncRecordMapper.accountRecord`). Support both seamlessly.
        var supportsContacts = false
        var capabilities: [String: JSONValue] = [
            JMAPCapability.core: coreCapJSON,
            JMAPCapability.mail: .object([:]),
            JMAPCapability.submission: .object([:]),
        ]
        if let rawCaps = StorageJSON.decode([String: JSONValue].self, from: account.capabilitiesJson) {
            for (key, value) in rawCaps {
                if case .bool(let flag) = value {
                    if flag {
                        if key == JMAPCapability.contacts { supportsContacts = true }
                        if capabilities[key] == nil {
                            capabilities[key] = .object([:])
                        }
                    }
                } else {
                    if key == JMAPCapability.contacts { supportsContacts = true }
                    if key != JMAPCapability.core {
                        capabilities[key] = value
                    }
                }
            }
        }
        if supportsContacts {
            capabilities[JMAPCapability.contacts] = capabilities[JMAPCapability.contacts] ?? .object([:])
        }

        let maxDelayedSend: Int = {
            if let limits = StorageJSON.decode([String: Int64].self, from: account.limitsJson),
               let delayed = limits["maxDelayedSend"], delayed > 0
            {
                return Int(delayed)
            }
            return 0
        }()

        var mailCapDict: [String: JSONValue] = [:]
        if account.parsedMailboxMode == .folders {
            mailCapDict["maxMailboxesPerEmail"] = .int(1)
        }
        var submissionCapDict: [String: JSONValue] = [:]
        if maxDelayedSend > 0 {
            submissionCapDict["maxDelayedSend"] = .int(Int64(maxDelayedSend))
        }

        var accountCapabilities: [String: JSONValue] = [
            JMAPCapability.mail: .object(mailCapDict),
            JMAPCapability.submission: .object(submissionCapDict),
        ]
        var primaryAccounts: [String: String] = [
            JMAPCapability.mail: account.accountId,
            JMAPCapability.submission: account.accountId,
        ]
        if supportsContacts {
            accountCapabilities[JMAPCapability.contacts] = .object([:])
            primaryAccounts[JMAPCapability.contacts] = account.accountId
        }

        let resolvedUsername = account.username.isEmpty ? account.email : account.username
        let resolvedName = account.displayName.isEmpty ? resolvedUsername : account.displayName

        return JMAPSession(
            capabilities: capabilities,
            accounts: [
                account.accountId: JMAPAccount(
                    name: resolvedName,
                    isPersonal: true,
                    isReadOnly: false,
                    accountCapabilities: accountCapabilities
                )
            ],
            primaryAccounts: primaryAccounts,
            username: resolvedUsername,
            apiUrl: apiUrl,
            downloadUrl: downloadUrl,
            uploadUrl: uploadUrl,
            eventSourceUrl: eventSourceUrl,
            state: ""
        )
    }
}
