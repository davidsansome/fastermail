import Foundation
import JMAPClient
import Storage

extension MutationOutbox {
    static func resolvePatchObjectMailboxIds(
        accountId: String,
        patches: [String: JSONValue],
        in db: Database
    ) throws -> PatchObject {
        var resolved: [String: JSONValue] = [:]
        for (rawPath, value) in patches {
            let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false).map {
                unescapeJSONPointer(String($0))
            }
            if segments.count == 2, segments[0] == "mailboxIds" {
                let mappedId = try resolveMappedId(accountId: accountId, entityType: .mailbox, id: segments[1], in: db)
                let newPath = JSONPointer.patchPath("mailboxIds", mappedId)
                resolved[newPath] = value
            } else {
                resolved[rawPath] = value
            }
        }
        return PatchObject(resolved)
    }

    static func resolveMappedId(
        accountId: String,
        entityType: IDMappingEntityType,
        id: String,
        in db: Database
    ) throws -> String {
        if let mapped = try String.fetchOne(
            db,
            sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = ? AND clientId = ?",
            arguments: [accountId, entityType.rawValue, id]
        ) {
            return mapped
        }
        return id
    }

    /// `resolveMappedId` for many IDs in one query, in the same order.
    static func resolveMappedIds(
        accountId: String,
        entityType: IDMappingEntityType,
        ids: [String],
        in db: Database
    ) throws -> [String] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT clientId, serverId FROM id_mappings
                WHERE accountId = ? AND entityType = ? AND clientId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, entityType.rawValue, StorageJSON.encode(ids)]
        )
        guard !rows.isEmpty else { return ids }
        let mapped = Dictionary(rows.map { ($0["clientId"] as String, $0["serverId"] as String) }) { $1 }
        return ids.map { mapped[$0] ?? $0 }
    }

    static func mailboxId(accountId: String, role: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(COALESCE(role, '')) = LOWER(?) LIMIT 1",
            arguments: [accountId, role]
        )
    }

    static func requiredMailboxId(accountId: String, role: String, in db: Database) throws -> String {
        guard let id = try mailboxId(accountId: accountId, role: role, in: db) else {
            throw SyncEngineError.mailboxNotFound(role)
        }
        return id
    }

    static func makeClientId(prefix: String) -> String {
        "c-\(prefix)-\(UUID().uuidString.lowercased())"
    }

    static func isClientGeneratedId(_ id: String) -> Bool {
        id.hasPrefix("c-")
    }

    static func unescapeJSONPointer(_ token: String) -> String {
        token
            .replacingOccurrences(of: "~1", with: "/")
            .replacingOccurrences(of: "~0", with: "~")
    }
}
