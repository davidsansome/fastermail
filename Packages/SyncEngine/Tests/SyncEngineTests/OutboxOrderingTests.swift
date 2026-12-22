import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Outbox ordering of changes to the same object")
struct OutboxOrderingTests {
    private final class Clock: Sendable {
        let value = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        func now() -> Date { value.withLock { $0 } }
        func advance(_ seconds: TimeInterval = 600) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private func makeEngine(clock: Clock) async throws -> (MockJMAPBackend, AppGroupDatabase, SyncEngine) {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for id in ["em-1", "em-2"] {
            await backend.putEmail(Email(
                id: id,
                threadId: "th-\(id)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: clock.now(),
                subject: "Ordering test"
            ))
        }
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: db,
            configuration: SyncEngineConfiguration(now: { clock.now() })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await backend.clearRecordedRequests()
        return (backend, db, engine)
    }

    /// Makes `Email/set` updates touching `emailId` fail with a server error while `failing` is true.
    private func failUpdates(of emailId: String, on backend: MockJMAPBackend, while failing: Flag) async {
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/set", failing.value.withLock({ $0 }),
                  case .object(let update) = call.arguments["update"], update[emailId] != nil
            else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("serverFail")], callId: call.callId)
        }
    }

    private final class Flag: Sendable {
        let value = Mutex(true)
    }

    @Test("Undo waits for the archive it reverses, while other emails still go out")
    func undoFollowsBackedOffArchive() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        let failing = Flag()
        await failUpdates(of: "em-1", on: backend, while: failing)

        _ = try await engine.outbox.archive(emailIds: ["em-1"])
        _ = try await engine.outbox.archive(emailIds: ["em-2"])
        let first = try await engine.flushOutbox()
        #expect(first.retriedCount == 1)
        #expect(first.ackedCount == 1)
        #expect(await backend.emails["em-2"]?.mailboxIds?["mb-inbox"] != true)

        failing.value.withLock { $0 = false }
        _ = try await engine.outbox.moveToMailbox(emailIds: ["em-1"], toMailboxId: "mb-inbox")
        // The archive is still backing off, so the undo must not overtake it.
        #expect(try await engine.flushOutbox().processedCount == 0)

        clock.advance()
        #expect(try await engine.flushOutbox().ackedCount == 2)
        #expect(await backend.emails["em-1"]?.mailboxIds == ["mb-inbox": true])
        let local = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-1", in: db)?.parsedMailboxIds
        }
        #expect(local == ["mb-inbox"])
    }

    @Test("A draft awaiting reconciliation holds back later changes to that draft only")
    func needsReconcileDraftBlocksOnlyItself() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }

        func payload(_ draft: String, _ version: Int) -> DraftSyncPayload {
            DraftSyncPayload(
                localDraftId: draft,
                creationId: "c-\(draft)-\(version)",
                emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true], subject: draft),
                messageIdHeader: "\(draft)-\(version)@example.com"
            )
        }
        try await db.writer.write { db in
            for id in ["draft-1", "draft-2"] {
                try LocalDraftRecord(accountId: "acc-test", clientId: id, identityId: "id-1", subject: id).insert(db)
            }
        }
        let stuck = try await engine.outbox.enqueueDraftSyncNeedsReconcile(
            payload: payload("draft-1", 1), preRequestState: nil, errorDescription: "lost"
        )
        try await db.writer.write { db in
            try db.execute(
                sql: "UPDATE pending_mutations SET nextAttemptAt = ? WHERE id = ?",
                arguments: [clock.now().timeIntervalSince1970 + 60, stuck.id]
            )
        }
        let blocked = try await engine.outbox.enqueueDraftSync(payload: payload("draft-1", 2))
        let free = try await engine.outbox.enqueueDraftSync(payload: payload("draft-2", 1))

        _ = try await engine.flushOutbox()

        func state(_ id: String) async throws -> String? {
            try await db.reader.read { db in
                try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = ?", arguments: [id])
            }
        }
        #expect(try await state(blocked.id) == PendingMutationState.queued.rawValue)
        #expect(try await state(free.id) == PendingMutationState.acked.rawValue)
    }

    @Test("A lookup that always times out does not stop other changes going out")
    func timingOutReconcileDoesNotStarveQueue() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/query" { throw URLError(.timedOut) }
            return nil
        }

        try await db.writer.write { db in
            try LocalDraftRecord(accountId: "acc-test", clientId: "draft-1", identityId: "id-1").insert(db)
        }
        _ = try await engine.outbox.enqueueDraftSyncNeedsReconcile(
            payload: DraftSyncPayload(
                localDraftId: "draft-1",
                creationId: "c-1",
                emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true]),
                messageIdHeader: "stuck@example.com"
            ),
            preRequestState: nil,
            errorDescription: "lost"
        )
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)

        #expect(try await engine.flushOutbox().ackedCount == 1)
        #expect(await backend.emails["em-1"]?.keywords?["$seen"] == true)
    }

    @Test("Deleting a label waits for emails to be moved out of it")
    func mailboxDestroyFollowsEmailChanges() async throws {
        let clock = Clock()
        let (backend, _, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        await backend.putMailbox(Mailbox(id: "mb-label", name: "Label"))
        let failing = Flag()
        await failUpdates(of: "em-1", on: backend, while: failing)

        // Does not mention the label, but the server must see it before the label goes.
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        _ = try await engine.outbox.deleteMailbox(mailboxId: "mb-label")

        _ = try await engine.flushOutbox()
        #expect(await backend.mailboxes["mb-label"] != nil)

        failing.value.withLock { $0 = false }
        clock.advance()
        #expect(try await engine.flushOutbox().ackedCount == 2)
        #expect(await backend.mailboxes["mb-label"] == nil)
    }

    @Test("A failed label creation fails everything built on it, so nothing is left waiting")
    func failedCreateCascadesThroughDescendants() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Mailbox/set" else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("forbidden")], callId: call.callId)
        }

        let parent = try await engine.outbox.createMailbox(name: "Parent").mailbox
        let child = try await engine.outbox.createMailbox(name: "Child", parentId: parent.id).mailbox
        _ = try await engine.outbox.renameMailbox(mailboxId: child.id, newName: "Renamed")
        _ = try await engine.outbox.addLabel(emailIds: ["em-1"], mailboxId: child.id)
        // Nothing will ever create this one.
        _ = try await engine.outbox.enqueueEmailPatch(
            emailIds: ["em-2"],
            patch: PatchObject(["keywords/$seen": .bool(true)]),
            dependsOnClientId: "mb-gone"
        )
        _ = try await engine.flushOutbox()

        let unresolved = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state != 'failed'")
        }
        #expect(unresolved == 0)

        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        #expect(try await engine.flushOutbox().ackedCount == 1)
    }

    @Test("A newer draft upload is not reconciled ahead of an older one")
    func reconcileKeepsDraftOrder() async throws {
        let clock = Clock()
        let (backend, db, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        try await db.writer.write { db in
            try LocalDraftRecord(accountId: "acc-test", clientId: "draft-1", identityId: "id-1").insert(db)
        }

        var ids: [String] = []
        for version in 1...2 {
            ids.append(try await engine.outbox.enqueueDraftSyncNeedsReconcile(
                payload: DraftSyncPayload(
                    localDraftId: "draft-1",
                    creationId: "c-\(version)",
                    emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true]),
                    messageIdHeader: "v\(version)@example.com"
                ),
                preRequestState: nil,
                errorDescription: "lost"
            ).id)
        }
        // The older one was put off and is now due, which sorts it after the newer one.
        let olderId = ids[0]
        try await db.writer.write { db in
            try db.execute(
                sql: "UPDATE pending_mutations SET nextAttemptAt = ? WHERE id = ?",
                arguments: [clock.now().timeIntervalSince1970, olderId]
            )
        }

        _ = try await engine.flushOutbox()

        let states = try await db.reader.read { [ids] db in
            try ids.map { try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = ?", arguments: [$0]) }
        }
        #expect(states == [PendingMutationState.acked.rawValue, PendingMutationState.needsReconcile.rawValue])
    }

    @Test("A change that always times out does not stay ahead of the others")
    func timingOutRowDoesNotStarveQueue() async throws {
        let clock = Clock()
        let (backend, _, engine) = try await makeEngine(clock: clock)
        defer { Task { await backend.teardown() } }
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set", case .object(let update) = call.arguments["update"], update["em-1"] != nil {
                throw URLError(.timedOut)
            }
            return nil
        }

        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        _ = try await engine.outbox.markRead(emailIds: ["em-2"], isRead: true)

        _ = try await engine.flushOutbox()
        clock.advance()
        #expect(try await engine.flushOutbox().ackedCount == 1)
        #expect(await backend.emails["em-2"]?.keywords?["$seen"] == true)
    }
}
