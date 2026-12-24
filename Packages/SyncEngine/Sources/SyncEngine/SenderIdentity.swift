import Foundation
import GRDB
import JMAPClient
import Storage

/// Which identity a message goes out with: only ever one that sends as the address the user chose.
enum SenderIdentity {
    /// The chosen identity or, if it is gone, another that sends as exactly `address`: one deleted and made
    /// again has a new ID. An exact one goes before a wildcard. Without an `address`, only the chosen one.
    static func find(
        accountId: String,
        chosenId: String?,
        address: String?,
        in db: Database
    ) throws -> IdentityRecord? {
        let identities = try IdentityRecord.fetchAll(
            db,
            sql: "SELECT * FROM identities WHERE accountId = ? ORDER BY mayDelete ASC, id ASC",
            arguments: [accountId]
        )
        let chosen = identities.first { $0.id == chosenId }
        guard let address else { return chosen }
        if let chosen, chosen.canSend(as: address) { return chosen }
        let others = identities.filter { $0.canSend(as: address) }
        return others.first { !$0.isWildcard } ?? others.first
    }

    /// Fetches the identities, for when one isn't stored: the sync may not have got to it yet.
    static func refresh(
        accountId: String, client: JMAPClient, database: AppGroupDatabase, now: Date
    ) async throws {
        let all = try await client.getIdentities(accountId: accountId)
        try await DeltaSyncCoordinator.saveAllIdentities(
            all.list, state: all.state, accountId: accountId, database: database, now: now
        )
    }

    /// Whether the server refused a send because of who it is from. RFC 8621 has no error of its own for an
    /// identity that doesn't exist.
    static func isRefused(by error: any Error) -> Bool {
        guard case .setErrors(let notCreated, _, _) = error as? JMAPError else { return false }
        return notCreated.values.contains { refusal in
            switch refusal.type {
            case .forbiddenFrom, .forbiddenMailFrom, .unknown("identityNotFound"): true
            case .invalidProperties: refusal.properties?.contains("identityId") == true
            default: false
            }
        }
    }

    /// What became of a send the server refused because of who it is from.
    enum Refusal {
        /// It is tried again: with another identity, or once the server says which there are.
        case requeued
        /// No other identity sends as the address.
        case unavailable
        /// The server doesn't say which there are, and won't.
        case unverified
    }

    /// `raw` without the space around it, or `nil` if that leaves nothing.
    static func address(_ raw: String?) -> String? {
        raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension IdentityRecord {
    var isWildcard: Bool {
        email.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("*@")
    }

    func canSend(as address: String) -> Bool {
        (try? ComposeSubmissionManager.validateFromEmailOverride(address, against: email)) != nil
    }
}
