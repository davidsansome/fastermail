import Foundation
import GRDB
import JMAPClient
import Storage

/// What one outbox row touches, so that changes to the same object reach the server in the order
/// they were made while unrelated ones can overtake a row that is waiting.
/// Ids are as written in the payload until `resolved` maps client ids to server ids.
struct MutationFootprint: Sendable {
    enum Object: Hashable, Sendable {
        case email(String)
        case mailbox(String)
        case draft(String)
        /// Mailbox changes depend on each other through nesting and unique names.
        case mailboxTree
    }

    var changes: [Object] = []
    /// Mail that a deletion turned out not to delete. Nothing has to wait for it any more.
    var spared: [Object] = []
    /// Mailboxes referred to but not changed: rows may share them.
    var uses: [Object] = []
    var changesEmails = false
    /// A mailbox can only go once the emails have been moved out of it (or they go with it).
    var followsAllEmailChanges = false
    /// The client id that gets a server id when this row succeeds.
    var creates: String?
    /// The submission a send is known to have, and the one a cancel is about, which settles that send.
    var submission: String?
    var cancels: String?

    init(type: MutationType?, payloadJson: String) {
        func decode<T: Decodable>(_ type: T.Type) -> T? { StorageJSON.decode(type, from: payloadJson) }

        switch type {
        case .emailPatch:
            guard let payload = decode(EmailPatchPayload.self) else { return }
            changesEmails = true
            changes = payload.emailIds.map(Object.email)
            uses = payload.patches.keys.compactMap { path in
                let segments = path.split(separator: "/", omittingEmptySubsequences: false)
                guard segments.count == 2, segments[0] == "mailboxIds" else { return nil }
                return .mailbox(MutationOutbox.unescapeJSONPointer(String(segments[1])))
            }
        case .emailDestroy:
            guard let payload = decode(EmailDestroyPayload.self) else { return }
            changesEmails = true
            changes = payload.emailIds.map(Object.email)
            spared = (payload.sparedIds ?? []).map(Object.email)
        case .mailboxCreate:
            guard let payload = decode(MailboxCreatePayload.self) else { return }
            creates = payload.clientId
            changes = [.mailbox(payload.clientId), .mailboxTree]
            uses = payload.parentId.map { [.mailbox($0)] } ?? []
        case .mailboxUpdate:
            guard let payload = decode(MailboxUpdatePayload.self) else { return }
            changes = [.mailbox(payload.mailboxId), .mailboxTree]
            if case .string(let parentId) = payload.patches["parentId"] {
                uses = [.mailbox(parentId)]
            }
        case .mailboxDestroy:
            guard let payload = decode(MailboxDestroyPayload.self) else { return }
            changes = [.mailbox(payload.mailboxId), .mailboxTree]
            followsAllEmailChanges = true
        case .draftSync:
            guard let payload = decode(DraftSyncPayload.self) else { return }
            changes = [.draft(payload.localDraftId)]
        case .submitEmail:
            guard let payload = decode(SubmitEmailPayload.self) else { return }
            creates = payload.emailCreationId
            submission = payload.serverSubmissionId
            changes = [.email(payload.emailCreationId)]
            changes += payload.localDraftId.map { [.draft($0)] } ?? []
            changes += [payload.existingServerEmailId, payload.previousDraftServerEmailId]
                .compactMap { $0.map(Object.email) }
        case .cancelSubmission:
            // Holds up nothing else: it only moves an email that nobody has changed since.
            cancels = decode(CancelSubmissionPayload.self)?.submissionId
        case nil:
            break
        }
    }

    /// Adds each draft's current server email and replaces client ids that now have server ids.
    func resolved(draftEmails: [String: String], mappings: [Object: String]) -> MutationFootprint {
        func resolve(_ object: Object) -> Object {
            guard let serverId = mappings[object] else { return object }
            if case .mailbox = object { return .mailbox(serverId) }
            return .email(serverId)
        }

        var result = self
        for case .draft(let localDraftId) in changes {
            if let emailId = draftEmails[localDraftId] {
                result.changes.append(.email(emailId))
            }
        }
        result.changes = result.changes.map(resolve)
        result.uses = uses.map(resolve)
        return result
    }
}

/// Everything touched by the unresolved rows passed over so far.
struct UnresolvedChanges {
    private var changed = Set<MutationFootprint.Object>()
    private var used = Set<MutationFootprint.Object>()
    private var hasEmailChange = false

    func blocks(_ next: MutationFootprint) -> Bool {
        next.changes.contains { changed.contains($0) || used.contains($0) }
            || next.uses.contains { changed.contains($0) }
            || (next.followsAllEmailChanges && hasEmailChange)
    }

    mutating func add(_ footprint: MutationFootprint) {
        changed.formUnion(footprint.changes)
        used.formUnion(footprint.uses)
        hasEmailChange = hasEmailChange || footprint.changesEmails
    }
}

/// An unresolved outbox row and whether an earlier one holds it back.
struct OrderedMutation: Sendable {
    let id: String
    let type: MutationType?
    let state: PendingMutationState?
    let nextAttemptAt: Double?
    /// Waiting on purpose for `nextAttemptAt` (a send held for undo), not backing off.
    let isHeld: Bool
    /// An earlier row touches the same object, or has yet to create what this one depends on, or a send waits for
    /// its cancel.
    /// A dependency that nothing will create does not block: the row runs, and fails.
    let isBlocked: Bool
}

/// The order of an account's unresolved rows. Payloads can hold whole email bodies, so each is
/// only loaded when its footprint is not cached.
struct OutboxOrder {
    /// Footprints by row id, kept for one flush; `updatedAt` catches rewritten payloads.
    typealias Cache = [String: (updatedAt: Double, footprint: MutationFootprint)]

    static func unresolved(accountId: String, cache: inout Cache, in db: Database) throws -> [OrderedMutation] {
        // rowid, not createdAt: it gives the order of insertion even if the clock moved.
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id, mutationType, state, nextAttemptAt, lastError, dependsOnClientId, updatedAt
                FROM pending_mutations
                WHERE accountId = ? AND state IN (?, ?, ?)
                ORDER BY rowid
            """,
            arguments: [
                accountId,
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
            ]
        )

        let footprints = try rows.map { row -> MutationFootprint in
            let id: String = row["id"]
            let updatedAt: Double = row["updatedAt"]
            if let cached = cache[id], cached.updatedAt == updatedAt { return cached.footprint }
            let payloadJson = try String.fetchOne(
                db,
                sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = ? AND id = ?",
                arguments: [accountId, id]
            ) ?? ""
            let footprint = MutationFootprint(type: MutationType(rawValue: row["mutationType"]), payloadJson: payloadJson)
            cache[id] = (updatedAt, footprint)
            return footprint
        }

        var ids = Set<String>()
        var draftIds = Set<String>()
        for footprint in footprints {
            for object in footprint.changes + footprint.uses {
                switch object {
                case .email(let id), .mailbox(let id): ids.insert(id)
                case .draft(let id): draftIds.insert(id)
                case .mailboxTree: break
                }
            }
        }

        var draftEmails: [String: String] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT clientId, serverEmailId FROM local_drafts
                WHERE accountId = ? AND serverEmailId <> '' AND clientId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(Array(draftIds))]
        ) {
            draftEmails[row["clientId"]] = row["serverEmailId"]
        }
        ids.formUnion(draftEmails.values)
        ids.formUnion(rows.compactMap { $0["dependsOnClientId"] as String? })

        var mappings: [MutationFootprint.Object: String] = [:]
        var mappedClientIds = Set<String>()
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT entityType, clientId, serverId FROM id_mappings
                WHERE accountId = ? AND entityType IN (?, ?, ?) AND clientId IN (SELECT value FROM json_each(?))
            """,
            arguments: [
                accountId,
                IDMappingEntityType.email.rawValue,
                IDMappingEntityType.mailbox.rawValue,
                IDMappingEntityType.emailSubmission.rawValue,
                StorageJSON.encode(Array(ids)),
            ]
        ) {
            let clientId: String = row["clientId"]
            mappedClientIds.insert(clientId)
            switch IDMappingEntityType(rawValue: row["entityType"]) {
            case .email: mappings[.email(clientId)] = row["serverId"]
            case .mailbox: mappings[.mailbox(clientId)] = row["serverId"]
            case .emailSubmission, nil: break
            }
        }

        let canceling = Set(footprints.compactMap(\.cancels))
        var earlier = UnresolvedChanges()
        var toBeCreated = Set<String>()
        return zip(rows, footprints).map { row, decoded in
            let footprint = decoded.resolved(draftEmails: draftEmails, mappings: mappings)
            let dependency: String? = row["dependsOnClientId"]
            let awaitsDependency = dependency.map { !mappedClientIds.contains($0) && toBeCreated.contains($0) } ?? false
            let state = PendingMutationState(rawValue: row["state"])
            let entry = OrderedMutation(
                id: row["id"],
                type: MutationType(rawValue: row["mutationType"]),
                state: state,
                nextAttemptAt: row["nextAttemptAt"],
                // A draft's idle delay is not: it can be paced like any retry.
                isHeld: state == .queued && row["nextAttemptAt"] != nil && row["lastError"] == nil
                    && row["mutationType"] != MutationType.draftSync.rawValue,
                isBlocked: awaitsDependency || earlier.blocks(footprint)
                    || footprint.submission.map(canceling.contains) == true
            )
            earlier.add(footprint)
            if let creates = decoded.creates { toBeCreated.insert(creates) }
            return entry
        }
    }
}
