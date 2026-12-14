import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Mutation Outbox, Rebase & Crash Recovery")
struct MutationOutboxAndRebaseTests {
    @Test("All email mutations emit RFC 6901 patch paths, enforce Archive invariant, and toggle $junk/$notjunk")
    func patchPathsArchiveInvariantAndSpamToggles() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        await backend.putEmail(Email(
            id: "em-only-work",
            threadId: "th-1",
            mailboxIds: ["mb-work": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-60),
            subject: "Only work label"
        ))
        await backend.putEmail(Email(
            id: "em-two-labels",
            threadId: "th-2",
            mailboxIds: ["mb-inbox": true, "mb-work": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-120),
            subject: "Inbox and work"
        ))
        await backend.putEmail(Email(
            id: "em-spam-target",
            threadId: "th-3",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$notjunk": true],
            receivedAt: now.addingTimeInterval(-180),
            subject: "Suspicious offer"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await backend.clearRecordedRequests()

        // 1. Removing the ONLY mailbox from `em-only-work` MUST add `mb-archive` in the same patch!
        _ = try await engine.outbox.removeLabel(emailIds: ["em-only-work"], mailboxId: "mb-work")
        let localOnlyWork = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-only-work", in: db)
        }
        #expect(localOnlyWork?.parsedMailboxIds == ["mb-archive"])

        // 2. Removing `mb-work` from `em-two-labels` keeps `mb-inbox` without adding `mb-archive`.
        _ = try await engine.outbox.removeLabel(emailIds: ["em-two-labels"], mailboxId: "mb-work")
        let localTwoLabels = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-two-labels", in: db)
        }
        #expect(localTwoLabels?.parsedMailboxIds == ["mb-inbox"])

        // 3. Report spam: moves to junk, sets $junk: true, clears $notjunk: null.
        _ = try await engine.outbox.reportSpam(emailIds: ["em-spam-target"])
        let afterSpam = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-spam-target", in: db)
        }
        #expect(afterSpam?.parsedMailboxIds == ["mb-junk"])
        #expect(afterSpam?.parsedKeywords[EmailKeyword.junk] == true)
        #expect(afterSpam?.parsedKeywords[EmailKeyword.notJunk] != true)

        // 4. Mark not spam: moves from junk to inbox, sets $notjunk: true, clears $junk: null.
        _ = try await engine.outbox.markNotSpam(emailIds: ["em-spam-target"])
        let afterNotSpam = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-spam-target", in: db)
        }
        #expect(afterNotSpam?.parsedMailboxIds == ["mb-inbox"])
        #expect(afterNotSpam?.parsedKeywords[EmailKeyword.notJunk] == true)
        #expect(afterNotSpam?.parsedKeywords[EmailKeyword.junk] != true)

        // Flush all queued mutations and verify EVERY Email/set update used patch paths (never full object replacement!).
        let flush = try await engine.flushOutbox()
        #expect(flush.ackedCount == 4)

        let requests = await backend.recordedRequests
        let emailSetCalls = requests.flatMap(\.methodCalls).filter { $0.name == "Email/set" }
        #expect(emailSetCalls.count == 4)
        for call in emailSetCalls {
            let updateMap = try #require(call.arguments["update"]?.objectValue)
            for (_, patchVal) in updateMap {
                let patchDict = try #require(patchVal.objectValue)
                #expect(patchDict["keywords"] == nil, "Must never emit full keywords replacement")
                #expect(patchDict["mailboxIds"] == nil, "Must never emit full mailboxIds replacement")
                for key in patchDict.keys {
                    #expect(key.hasPrefix("keywords/") || key.hasPrefix("mailboxIds/"))
                }
            }
        }
    }

    @Test("ackedNewState anti-flicker keeps acked mutation rebased until sync_states catches up")
    func ackedNewStateAntiFlickerRebase() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        await backend.putEmail(Email(
            id: "em-1",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:], // unread on server initially
            receivedAt: Date(timeIntervalSince1970: 1_749_999_000),
            subject: "Anti-flicker test"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { clock.withLock { $0 } })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()

        // Advance clock so acked mutation has updatedAt = t + 100.
        clock.withLock { $0 = $0.addingTimeInterval(100) }
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)
        let flushResult = try await engine.flushOutbox()
        #expect(flushResult.ackedCount == 1)

        // Inspect ackedNewState recorded by flush.
        let ackedRow = try await db.reader.read { db in
            try PendingMutationRecord.fetchOne(db, sql: "SELECT * FROM pending_mutations WHERE state = 'acked'")
        }
        let ackedState = try #require(ackedRow?.ackedNewState)
        #expect(!ackedState.isEmpty)

        // Simulate a STALE delta sync response (e1 -> e-intermediate, started BEFORE ack at t + 50!)
        // where server still reports em-1 as UNREAD (keywords: [:]).
        await backend.putEmail(Email(
            id: "em-1",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: Date(timeIntervalSince1970: 1_749_999_000),
            subject: "Anti-flicker test"
        ))
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e1",
                newState: "e-intermediate",
                hasMoreChanges: false,
                created: [],
                updated: ["em-1"],
                destroyed: []
            )
        )

        // Run delta sync with clock rewound to t + 50 (representing a delta sync that started before ack!).
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_750_000_050) }
        _ = try await engine.deltaSync.performDeltaSync()

        // Local email & thread summary MUST STILL BE READ (zero flicker!) and acked row must STILL exist.
        let (midEmail, midSummary, midAckedCount) = try await db.reader.read { db in
            let em = try EmailRecord.fetchOne(accountId: "acc-test", id: "em-1", in: db)
            let summary = try ThreadMailboxSummaryRecord.fetchOne(
                db,
                sql: "SELECT * FROM thread_mailbox_summaries WHERE accountId = ? AND mailboxId = 'mb-inbox' AND threadId = 'th-1'",
                arguments: ["acc-test"]
            )
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state = 'acked'") ?? 0
            return (em, summary, count)
        }
        #expect(midEmail?.isUnread == false)
        #expect(midSummary?.isUnread == false)
        #expect(midAckedCount == 1)

        // Now server delta sync catches up to `ackedState`!
        await backend.putEmail(Email(
            id: "em-1",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: Date(timeIntervalSince1970: 1_749_999_000),
            subject: "Anti-flicker test"
        ))
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e-intermediate",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e-intermediate",
                newState: ackedState,
                hasMoreChanges: false,
                created: [],
                updated: ["em-1"],
                destroyed: []
            )
        )
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_750_000_200) }
        _ = try await engine.deltaSync.performDeltaSync()

        let finalAckedCount = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state = 'acked'") ?? 0
        }
        #expect(finalAckedCount == 0)
    }

    @Test("Offline-created mailbox persists id_mappings and resolves dependent rename + label mutations")
    func offlineMailboxCreationAndIdMappings() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-1",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now,
            subject: "Label me"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db)
        _ = try await engine.bootstrap()

        // Create mailbox offline, rename it, AND label `em-1` with the client-generated ID.
        let (createdMb, _) = try await engine.outbox.createMailbox(name: "Receipts", localColor: "#FF8800")
        let clientId = createdMb.id
        _ = try await engine.outbox.renameMailbox(mailboxId: clientId, newName: "Tax Receipts")
        _ = try await engine.outbox.addLabel(emailIds: ["em-1"], mailboxId: clientId)

        let flush = try await engine.flushOutbox()
        #expect(flush.ackedCount == 3)

        // Verify id_mappings recorded clientId -> serverId and server mailbox has renamed title.
        let mappedServerId = try await db.reader.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT serverId FROM id_mappings WHERE accountId = ? AND entityType = 'Mailbox' AND clientId = ?",
                arguments: ["acc-test", clientId]
            )
        }
        let serverId = try #require(mappedServerId)
        let serverMb = await backend.mailboxes[serverId]
        #expect(serverMb?.name == "Tax Receipts")

        let serverEmail = await backend.emails["em-1"]
        #expect(serverEmail?.mailboxIds?[serverId] == true)
    }

    @Test("inFlight crash recovery + state-based Message-ID reconciliation guarantees ZERO double-send")
    func crashRecoveryMessageIDReconciliationNeverDoubleSends() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(outboxBaseRetryDelay: 0.01, now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()

        // Queue an offline send, then inject commitThenDrop on the server so the server COMMITS
        // the Email + EmailSubmission, then drops the connection mid-response!
        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-drop-1",
            identityId: "id-1",
            subject: "Wire transfer confirmation",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Do not send twice!"
        )
        let queued = try await engine.submissionManager.send(draft: draft, mode: .immediate, isOffline: true)
        guard case .queuedOffline = queued.state else {
            Issue.record("Expected queuedOffline")
            return
        }

        // Next HTTP POST commits on server then drops TCP connection!
        await backend.setCommitThenDropNext(true)
        let firstFlush = try await engine.flushOutbox()
        #expect(firstFlush.retriedCount == 1)

        // Verify server ALREADY has 1 submission committed, and local mutation is `needsReconcile`!
        let serverSubCountAfterDrop = await backend.submissions.count
        #expect(serverSubCountAfterDrop == 1)

        let mutationState = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE mutationType = 'submitEmail'")
        }
        #expect(mutationState == PendingMutationState.needsReconcile.rawValue)

        // Script EmailSubmission/changes from preRequestState ("s1") returning the committed submission ID!
        let committedSubId = try #require(await backend.submissions.keys.first)
        let currentSubState = await backend.submissionState
        await backend.scriptChanges(
            method: "EmailSubmission/changes",
            sinceState: "s1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "s1",
                newState: currentSubState,
                hasMoreChanges: false,
                created: [committedSubId],
                updated: [],
                destroyed: []
            )
        )

        // Now simulate app restart + recovery + flush!
        _ = try await engine.outbox.recoverFromCrash()
        await backend.clearRecordedRequests()
        let secondFlush = try await engine.flushOutbox()
        #expect(secondFlush.reconciledCount == 1)

        // CRITICAL ASSERTION: Server STILL has exactly ONE submission and NO EmailSubmission/set was sent!
        let serverSubCountAfterReconcile = await backend.submissions.count
        #expect(serverSubCountAfterReconcile == 1)

        let sentMethods = await backend.recordedRequests.flatMap(\.methodCalls).map(\.name)
        #expect(sentMethods.contains("EmailSubmission/changes"))
        #expect(!sentMethods.contains("EmailSubmission/set"))
    }

    @Test("Startup recoverFromCrash transitions inFlight plain patches to needsReconcile and re-queues")
    func crashRecoveryPlainPatchRequeues() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-crash",
            threadId: "th-crash",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now,
            subject: "Crash test"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db)
        _ = try await engine.bootstrap()

        let mutation = try #require(try await engine.outbox.markRead(emailIds: ["em-crash"], isRead: true))
        // Simulate Jetsam kill while mutation was `inFlight`.
        try await db.writer.write { db in
            try db.execute(
                sql: "UPDATE pending_mutations SET state = 'inFlight', inFlightSince = ? WHERE id = ?",
                arguments: [now.timeIntervalSince1970, mutation.id]
            )
        }

        let recovered = try await engine.outbox.recoverFromCrash()
        #expect(recovered == 1)

        let flush = try await engine.flushOutbox()
        #expect(flush.reconciledCount == 1)
        #expect(flush.ackedCount == 1)

        let serverEmail = await backend.emails["em-crash"]
        #expect(serverEmail?.keywords?["$seen"] == true)
    }
}
