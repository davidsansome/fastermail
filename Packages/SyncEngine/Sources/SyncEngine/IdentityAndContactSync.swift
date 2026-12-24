import Foundation
import JMAPClient
import Storage

extension DeltaSyncCoordinator {
    func syncIdentityChanges(
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<Identity>?
    ) async throws -> (updated: Int, recalculated: Bool) {
        guard var sinceState = try await readStateToken(for: .identity), !sinceState.isEmpty else {
            let all = try await client.getIdentities(accountId: accountId)
            try await saveAllIdentities(all.list, state: all.state)
            return (all.list.count, true)
        }

        var totalUpdated = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil
        while true {
            let page = next
            next = nil
            let changes: ChangesResponse
            do {
                changes = if let page {
                    page.changes
                } else {
                    try await client.getIdentityChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let all = try await client.getIdentities(accountId: accountId)
                try await saveAllIdentities(all.list, state: all.state)
                return (all.list.count, true)
            }

            let fetchIds = page?.fetched == nil ? Array(Set(changes.created + changes.updated)) : []
            var fetched: [Identity] = page?.fetched?.list ?? []
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let resp = try await client.getIdentities(accountId: accountId, ids: chunk)
                fetched.append(contentsOf: resp.list)
            }

            let now = configuration.now()
            let immutableFetched = fetched
            try await database.writer.write { db in
                for identity in immutableFetched {
                    let rec = SyncRecordMapper.identityRecord(from: identity, accountId: accountId)
                    try rec.save(db)
                }
                for destroyedId in changes.destroyed {
                    try db.execute(
                        sql: "DELETE FROM identities WHERE accountId = ? AND id = ?",
                        arguments: [accountId, destroyedId]
                    )
                }
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .identity,
                    stateToken: changes.newState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }

            totalUpdated += fetched.count
            if !changes.hasMoreChanges || changes.newState == sinceState {
                break
            }
            sinceState = changes.newState
        }

        return (totalUpdated, false)
    }

    func saveAllIdentities(_ identities: [Identity], state: String) async throws {
        try await Self.saveAllIdentities(
            identities, state: state, accountId: accountId, database: database, now: configuration.now()
        )
    }

    static func saveAllIdentities(
        _ identities: [Identity], state: String, accountId: String, database: AppGroupDatabase, now: Date
    ) async throws {
        let serverIds = Set(identities.map(\.id))
        try await database.writer.write { db in
            for identity in identities {
                try SyncRecordMapper.identityRecord(from: identity, accountId: accountId).save(db)
            }
            let existingIds = try String.fetchAll(
                db,
                sql: "SELECT id FROM identities WHERE accountId = ?",
                arguments: [accountId]
            )
            for id in existingIds where !serverIds.contains(id) {
                try db.execute(
                    sql: "DELETE FROM identities WHERE accountId = ? AND id = ?",
                    arguments: [accountId, id]
                )
            }
            if !state.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .identity,
                    stateToken: state,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }
        }
    }

    func syncContactCardChanges(
        maxObjectsInGet: Int,
        maxChanges: Int,
        ahead: FirstPage<ContactCard>?
    ) async throws -> (updated: Int, supported: Bool, recalculated: Bool) {
        let supported = try await client.supportsContacts(accountId: accountId)
        guard supported else {
            return (0, false, false)
        }

        guard var sinceState = try await readStateToken(for: .contactCard), !sinceState.isEmpty else {
            let res = try await client.getContactCards(accountId: accountId)
            switch res {
            case .unsupported:
                return (0, false, false)
            case .available(let getResp):
                let count = try await saveAllContacts(getResp.list, state: getResp.state)
                return (count, true, true)
            }
        }

        var totalUpdated = 0
        var next = ahead?.sinceState == sinceState ? ahead : nil
        while true {
            let page = next
            next = nil
            let changesResult: ContactCardResult<ChangesResponse>
            do {
                changesResult = if let page {
                    .available(page.changes)
                } else {
                    try await client.getContactCardChanges(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
                }
            } catch let error as JMAPError where isCannotCalculateChanges(error) {
                let res = try await client.getContactCards(accountId: accountId)
                switch res {
                case .unsupported:
                    return (0, false, false)
                case .available(let getResp):
                    let count = try await saveAllContacts(getResp.list, state: getResp.state)
                    return (count, true, true)
                }
            }

            guard case .available(let changes) = changesResult else {
                return (totalUpdated, false, false)
            }

            let fetchIds = page?.fetched == nil ? Array(Set(changes.created + changes.updated)) : []
            var fetched: [ContactCard] = page?.fetched?.list ?? []
            for chunk in JMAPRequestChunker.chunkIDs(fetchIds, maxObjectsInGet: maxObjectsInGet) where !chunk.isEmpty {
                let getRes = try await client.getContactCards(accountId: accountId, ids: chunk)
                if case .available(let resp) = getRes {
                    fetched.append(contentsOf: resp.list)
                }
            }

            let now = configuration.now()
            let immutableFetched = fetched
            try await database.writer.write { db in
                for card in immutableFetched {
                    // Remove any old secondary address rows for this card before saving updated addresses.
                    try db.execute(
                        sql: "DELETE FROM contacts_cache WHERE accountId = ? AND (id = ? OR id LIKE ?)",
                        arguments: [accountId, card.id, "\(card.id)#%"]
                    )
                    let records = SyncRecordMapper.contactRecords(from: card, accountId: accountId, now: now)
                    for rec in records {
                        try rec.save(db)
                    }
                }
                for destroyedId in changes.destroyed {
                    try db.execute(
                        sql: "DELETE FROM contacts_cache WHERE accountId = ? AND (id = ? OR id LIKE ?)",
                        arguments: [accountId, destroyedId, "\(destroyedId)#%"]
                    )
                }
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .contactCard,
                    stateToken: changes.newState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }

            totalUpdated += fetched.count
            if !changes.hasMoreChanges || changes.newState == sinceState {
                break
            }
            sinceState = changes.newState
        }

        return (totalUpdated, true, false)
    }

    func saveAllContacts(_ cards: [ContactCard], state: String) async throws -> Int {
        let now = configuration.now()
        return try await database.writer.write { db in
            try db.execute(
                sql: "DELETE FROM contacts_cache WHERE accountId = ?",
                arguments: [accountId]
            )
            var count = 0
            for card in cards {
                for rec in SyncRecordMapper.contactRecords(from: card, accountId: accountId, now: now) {
                    try rec.save(db)
                    count += 1
                }
            }
            if !state.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .contactCard,
                    stateToken: state,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }
            return count
        }
    }
}
