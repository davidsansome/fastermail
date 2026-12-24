import Foundation
import GRDB
import Storage

/// Outbox rows and ID mappings that nothing can need any more. Who might still need one is read from the
/// database each time; an age only stands in for what is not recorded there, such as an Undo on offer.
/// Whatever is in doubt stays.
struct Leftovers: Equatable, Sendable {
    /// Refused changes the user has heard about.
    var mutationIds: [String] = []
    /// Refused sends that stay, with a copy of an email that is also stored as a draft.
    var bulkyMutationIds: [String] = []
    /// The client IDs of emails the server has long given an ID.
    var emailClientIds: [String] = []

    var isEmpty: Bool { self == Leftovers() }

    /// For what holds on to a refused send or upload in memory: its Undo, or a caller waiting for the outcome.
    static let failureAge: TimeInterval = 7 * 24 * 60 * 60
    /// For what holds on to an email's client ID in memory: an action's Undo, an open conversation.
    static let mappingAge: TimeInterval = 30 * 24 * 60 * 60
    /// The most rows one write takes.
    static let batchSize = 100

    /// The next batch, of one kind only.
    static func next(accountId: String, now: Double, in db: Database) throws -> Leftovers {
        var next = Leftovers()
        next.mutationIds = try finishedFailures(accountId: accountId, now: now, in: db)
        guard next.isEmpty else { return next }
        next.bulkyMutationIds = try bulkyFailures(accountId: accountId, now: now, in: db)
        guard next.isEmpty else { return next }
        next.emailClientIds = try unusedEmailClientIds(accountId: accountId, now: now, in: db)
        return next
    }

    func remove(accountId: String, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM pending_mutations WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))",
            arguments: [accountId, StorageJSON.encode(mutationIds)]
        )
        try db.execute(
            sql: """
                UPDATE pending_mutations SET payloadJson = json_remove(payloadJson, '$.emailCreate', '$.draft')
                WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(bulkyMutationIds)]
        )
        try Self.forget(.email, clientIds: emailClientIds, accountId: accountId, in: db)
    }

    static func forget(
        _ type: IDMappingEntityType, clientIds: [String], accountId: String, in db: Database
    ) throws {
        try db.execute(
            sql: """
                DELETE FROM id_mappings
                WHERE accountId = ? AND entityType = ? AND clientId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, type.rawValue, StorageJSON.encode(clientIds)]
        )
    }

    /// Failed rows that have been told and restored. One of a draft stays while it says that the server lacks
    /// what is in the draft (`UnsentWork`), and one of a send while it has the only copy of the email, as the
    /// first versions could leave it, or the only record of whose a submission is.
    private static func finishedFailures(accountId: String, now: Double, in db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                SELECT p.id FROM pending_mutations AS p
                WHERE p.accountId = :account AND p.state = 'failed' AND p.nextAttemptAt IS NULL
                    AND IFNULL(p.attemptId, '') NOT IN (SELECT value FROM json_each(:untold))
                    AND CASE
                        WHEN p.mutationType NOT IN ('submitEmail', 'draftSync') THEN 1
                        WHEN p.updatedAt >= :before THEN 0
                        WHEN EXISTS (
                            SELECT 1 FROM local_drafts AS d
                            WHERE d.accountId = p.accountId AND d.clientId = p.targetId
                                AND (IFNULL(d.serverEmailId, '') = '' OR p.updatedAt >= d.updatedAt)
                        ) THEN 0
                        WHEN p.mutationType = 'draftSync' THEN 1
                        WHEN NOT json_valid(p.payloadJson) THEN 0
                        WHEN json_type(p.payloadJson, '$.emailCreate') = 'object'
                            AND json_type(p.payloadJson, '$.draft') IS NOT 'object'
                            AND json_extract(p.payloadJson, '$.existingServerEmailId') IS NULL
                            AND NOT EXISTS (
                                SELECT 1 FROM local_drafts AS d
                                WHERE d.accountId = p.accountId AND d.clientId = p.targetId
                            ) THEN 0
                        WHEN json_extract(p.payloadJson, '$.serverSubmissionId') IS NOT NULL
                            AND NOT EXISTS (
                                SELECT 1 FROM id_mappings AS m
                                WHERE m.accountId = p.accountId AND m.entityType = 'EmailSubmission'
                                    AND m.serverId = json_extract(p.payloadJson, '$.serverSubmissionId')
                            ) THEN 0
                        ELSE 1
                    END
                LIMIT :limit
            """,
            arguments: [
                "account": accountId, "untold": StorageJSON.encode(MutationOutbox.untoldMarkers),
                "before": now - failureAge, "limit": batchSize,
            ]
        )
    }

    private static func bulkyFailures(accountId: String, now: Double, in db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                SELECT p.id FROM pending_mutations AS p
                WHERE p.accountId = ? AND p.state = 'failed' AND p.mutationType = 'submitEmail' AND p.updatedAt < ?
                    AND CASE
                        WHEN NOT EXISTS (
                            SELECT 1 FROM local_drafts AS d WHERE d.accountId = p.accountId AND d.clientId = p.targetId
                        ) THEN 0
                        WHEN NOT json_valid(p.payloadJson) THEN 0
                        ELSE json_type(p.payloadJson, '$.emailCreate') = 'object'
                            OR json_type(p.payloadJson, '$.draft') = 'object'
                    END
                LIMIT ?
            """,
            arguments: [accountId, now - failureAge, batchSize]
        )
    }

    /// Every ID an outbox row of any state has in it, as its target, dependency or anywhere in its payload.
    private static let idsInOutbox = """
        SELECT targetId FROM pending_mutations WHERE accountId = :account AND targetId IS NOT NULL
        UNION SELECT dependsOnClientId FROM pending_mutations WHERE accountId = :account AND dependsOnClientId IS NOT NULL
        UNION SELECT j.atom FROM pending_mutations AS p,
            json_tree(CASE WHEN json_valid(p.payloadJson) THEN p.payloadJson ELSE '[]' END) AS j
        WHERE p.accountId = :account AND j.type = 'text' AND LENGTH(j.atom) <= 100
    """

    /// An email's client ID is only ever looked up for an outbox row that has it. A stored draft or email that
    /// has it, or the draft's present server copy, keeps it too.
    private static func unusedEmailClientIds(accountId: String, now: Double, in db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                SELECT m.clientId FROM id_mappings AS m
                WHERE m.accountId = :account AND m.entityType = 'Email' AND m.createdAt < :before
                    AND NOT EXISTS (SELECT 1 FROM emails AS e WHERE e.accountId = m.accountId AND e.id = m.clientId)
                    AND m.serverId NOT IN (
                        SELECT serverEmailId FROM local_drafts WHERE accountId = :account AND serverEmailId IS NOT NULL
                    )
                    AND m.clientId NOT IN (
                        SELECT serverEmailId FROM local_drafts WHERE accountId = :account AND serverEmailId IS NOT NULL
                    )
                    AND m.clientId NOT IN (\(idsInOutbox))
                LIMIT :limit
            """,
            arguments: ["account": accountId, "before": now - mappingAge, "limit": batchSize]
        )
    }

    /// The remembered submissions (client ID by server ID) that are no longer stored, while no send is
    /// unresolved or can still be undone: only the lookup of a send asks whose a submission was, and a later
    /// send's hears of those destroyed since the last sync before it. So they can go once a sync has begun and
    /// finished after this was read, see `DeltaSyncCoordinator.removeLeftovers`.
    static func goneSubmissions(accountId: String, limit: Int, in db: Database) throws -> [String: String] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT m.clientId, m.serverId FROM id_mappings AS m
                WHERE m.accountId = :account AND m.entityType = 'EmailSubmission'
                    AND NOT EXISTS (
                        SELECT 1 FROM pending_mutations
                        WHERE accountId = :account AND state IN ('queued', 'inFlight', 'needsReconcile', 'acked')
                            AND mutationType = 'submitEmail'
                    )
                    AND NOT EXISTS (
                        SELECT 1 FROM email_submissions AS s WHERE s.accountId = m.accountId AND s.id = m.serverId
                    )
                    AND m.clientId NOT IN (\(idsInOutbox))
                LIMIT :limit
            """,
            arguments: ["account": accountId, "limit": limit]
        )
        return Dictionary(rows.map { ($0["serverId"] as String, $0["clientId"] as String) }) { first, _ in first }
    }
}

extension DeltaSyncCoordinator {
    private static let leftoversPause = Duration.milliseconds(50)
    private static let mostGoneSubmissions = 1000

    /// Deletes outbox rows and ID mappings nothing can need any more, a small write at a time. Writes nothing
    /// if there are none. Run after a sync; what is left when it is cancelled goes after the next.
    func removeLeftovers() async throws {
        while try await removeSomeLeftovers() {
            try await Task.sleep(for: Self.leftoversPause)
        }
    }

    private func removeSomeLeftovers() async throws -> Bool {
        let now = configuration.now().timeIntervalSince1970
        let found = try await database.reader.read { [accountId] db in
            try Leftovers.next(accountId: accountId, now: now, in: db)
        }
        guard found.isEmpty else {
            try await database.writer.write { [accountId] db in
                // Read again: anything may have changed since.
                try Leftovers.next(accountId: accountId, now: now, in: db).remove(accountId: accountId, in: db)
            }
            return true
        }
        return try await forgetGoneSubmissions()
    }

    func forgetGoneSubmissions() async throws -> Bool {
        // Those noted are the server's past for any send from now on.
        let isSynced = lastSyncFinished > goneSubmissions.syncsBegun
        if isSynced, !goneSubmissions.ids.isEmpty {
            let batch = Set(goneSubmissions.ids.prefix(Leftovers.batchSize))
            try await database.writer.write { [accountId] db in
                let gone = try Leftovers.goneSubmissions(accountId: accountId, limit: Self.mostGoneSubmissions, in: db)
                try Leftovers.forget(
                    .emailSubmission, clientIds: gone.filter { batch.contains($0.key) }.map(\.value),
                    accountId: accountId, in: db
                )
            }
            goneSubmissions.ids.subtract(batch)
            return true
        }
        guard goneSubmissions.ids.isEmpty else { return false }
        let gone = try await database.reader.read { [accountId] db in
            try Leftovers.goneSubmissions(accountId: accountId, limit: Self.mostGoneSubmissions, in: db)
        }
        // Counted after the read: one that began during it may have been past the submissions already.
        goneSubmissions = (Set(gone.keys), syncsBegun)
        return false
    }
}
