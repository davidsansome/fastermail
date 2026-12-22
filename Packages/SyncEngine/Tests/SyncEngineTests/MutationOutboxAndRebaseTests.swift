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
        await engine.waitForOlderMail()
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
        await engine.waitForOlderMail()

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
        await engine.waitForOlderMail()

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
        let clock = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(outboxBaseRetryDelay: 0.5, now: { clock.withLock { $0 } })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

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

        // Before backoff expires, flush must honor `nextAttemptAt` and NOT immediately hammer the server!
        await backend.clearRecordedRequests()
        let prematureFlush = try await engine.flushOutbox()
        #expect(prematureFlush.reconciledCount == 0)
        #expect(await backend.recordedRequests.isEmpty)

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

        // Advance clock past backoff, then simulate app restart + recovery + flush!
        clock.withLock { $0 = $0.addingTimeInterval(2.0) }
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
        await engine.waitForOlderMail()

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

    @Test("Reconciliation detects sent-email proof when server deleted final EmailSubmission (ZERO double-send)")
    func reconciliationDetectsSentEmailProofWithoutSubmission() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        // Server has the email ALREADY moved to Sent with $draft cleared, and NO EmailSubmission object!
        await backend.putEmail(Email(
            id: "em-already-sent",
            threadId: "th-sent",
            mailboxIds: ["mb-sent": true],
            keywords: ["$seen": true],
            receivedAt: now,
            messageId: ["<proof-msg-1@example.com>"],
            subject: "Already sent"
        ))
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e1",
                newState: "e2",
                hasMoreChanges: false,
                created: ["em-already-sent"],
                updated: [],
                destroyed: []
            )
        )

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Insert a `needsReconcile` submitEmail row matching `<proof-msg-1@example.com>`.
        let payload = SubmitEmailPayload(
            localDraftId: "draft-proof",
            emailCreationId: "c-send-1",
            emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true], keywords: ["$draft": true], subject: "Already sent"),
            identityId: "id-1",
            identityEmail: "david@example.com",
            rcptTo: ["alice@example.com"],
            messageIdHeader: "proof-msg-1@example.com",
            sendMode: .immediate,
            draftsMailboxId: "mb-drafts",
            sentMailboxId: "mb-sent",
            scheduledMailboxId: "mb-scheduled"
        )
        let preState = PreRequestStateSnapshot([
            SyncDataType.email.rawValue: "e1",
            SyncDataType.emailSubmission.rawValue: "s1",
        ]).encodeToString()
        try await db.writer.write { db in
            try PendingMutationRecord(
                accountId: "acc-test",
                id: "mut-proof",
                mutationType: MutationType.submitEmail.rawValue,
                targetId: "draft-proof",
                payloadJson: StorageJSON.encode(payload),
                messageIdHeader: "proof-msg-1@example.com",
                preRequestState: preState,
                state: .needsReconcile,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            ).insert(db)
        }

        await backend.clearRecordedRequests()
        let flush = try await engine.flushOutbox()
        #expect(flush.reconciledCount == 1)

        // MUST ack without submitting again!
        let state = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = 'mut-proof'")
        }
        #expect(state == PendingMutationState.acked.rawValue)
        #expect(await backend.submissions.isEmpty)
        let methods = await backend.recordedRequests.flatMap(\.methodCalls).map(\.name)
        #expect(!methods.contains("EmailSubmission/set"))
    }

    @Test("Poison-pill SyncEngineError marks row failed without blocking subsequent mutations or delta sync")
    func poisonPillIsolationDoesNotBlockOutboxOrDeltaSync() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-good",
            threadId: "th-good",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now,
            subject: "Healthy mutation"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Insert a corrupt `submitEmail` payload ahead of a valid `markRead`.
        try await db.writer.write { db in
            try PendingMutationRecord(
                accountId: "acc-test",
                id: "mut-poison",
                mutationType: MutationType.submitEmail.rawValue,
                targetId: "bad-draft",
                payloadJson: "{invalid-json",
                state: .queued,
                createdAt: now.timeIntervalSince1970 - 10,
                updatedAt: now.timeIntervalSince1970 - 10
            ).insert(db)
        }
        _ = try await engine.outbox.markRead(emailIds: ["em-good"], isRead: true)

        let flush = try await engine.flushOutbox()
        #expect(flush.failedCount == 1)
        #expect(flush.ackedCount == 1)

        let poisonState = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = 'mut-poison'")
        }
        #expect(poisonState == PendingMutationState.failed.rawValue)
        #expect(await backend.emails["em-good"]?.keywords?["$seen"] == true)
    }

    @Test("Failed mailboxCreate removes optimistic row and cascade-fails dependent mutations; failed emailPatch reverts local state")
    func failedMailboxCreateCascadeAndEmailPatchRevert() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-revert",
            threadId: "th-revert",
            mailboxIds: ["mb-inbox": true],
            keywords: [:], // unread on server
            receivedAt: now,
            subject: "Revert test"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Queue offline mailboxCreate + dependent rename + emailPatch markRead.
        let (optimisticMb, createMut) = try await engine.outbox.createMailbox(name: "Forbidden")
        let renameMut = try await engine.outbox.renameMailbox(mailboxId: optimisticMb.id, newName: "Still Forbidden")
        let readMut = try #require(try await engine.outbox.markRead(emailIds: ["em-revert"], isRead: true))

        // Optimistically, em-revert is read locally and optimisticMb exists.
        let beforeEmail = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-revert", in: db)
        }
        #expect(beforeEmail?.isUnread == false)

        // Reject both Mailbox/set create and Email/set update with permanent `forbidden` SetErrors.
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Mailbox/set", let createMap = call.arguments["create"]?.objectValue, let key = createMap.keys.first {
                return InvocationResponse(
                    name: "Mailbox/set",
                    arguments: [
                        "accountId": .string("acc-test"),
                        "oldState": .string("m1"),
                        "newState": .string("m1"),
                        "notCreated": .object([key: .object(["type": .string("forbidden")])]),
                    ],
                    callId: call.callId
                )
            }
            if call.name == "Email/set", let updateMap = call.arguments["update"]?.objectValue, let key = updateMap.keys.first {
                return InvocationResponse(
                    name: "Email/set",
                    arguments: [
                        "accountId": .string("acc-test"),
                        "oldState": .string("e1"),
                        "newState": .string("e1"),
                        "notUpdated": .object([key: .object(["type": .string("forbidden")])]),
                    ],
                    callId: call.callId
                )
            }
            return nil
        }

        _ = try await engine.flushOutbox()

        let (mbStillExists, createState, renameState, readState, revertedEmail) = try await db.reader.read { db in
            let mb = try MailboxRecord.fetchOne(db, sql: "SELECT * FROM mailboxes WHERE id = ?", arguments: [optimisticMb.id])
            let cs = try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = ?", arguments: [createMut.id])
            let rs = try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = ?", arguments: [renameMut.id])
            let es = try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = ?", arguments: [readMut.id])
            let em = try EmailRecord.fetchOne(accountId: "acc-test", id: "em-revert", in: db)
            return (mb != nil, cs, rs, es, em)
        }
        #expect(!mbStillExists, "Failed mailboxCreate must remove optimistic mailbox row")
        #expect(createState == PendingMutationState.failed.rawValue)
        #expect(renameState == PendingMutationState.failed.rawValue, "Dependents of failed mailboxCreate must cascade-fail")
        #expect(readState == PendingMutationState.failed.rawValue)
        #expect(revertedEmail?.isUnread == true, "Failed emailPatch must refetch server truth and revert optimistic read state")
    }

    @Test("draftSync coalesces queued rows per localDraftId, submitEmail drops queued draftSync, and emptyMailbox purges server-only old Trash mail")
    func draftSyncCoalescingAndServerEmptyMailbox() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        // Seed an old Trash email outside the 90-day window so it is NOT cached locally!
        await backend.putEmail(Email(
            id: "em-old-trash",
            threadId: "th-old-trash",
            mailboxIds: ["mb-trash": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-180 * 86_400),
            subject: "Old trash item"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Confirm em-old-trash is not cached locally.
        let cachedTrash = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-old-trash", in: db)
        }
        #expect(cachedTrash == nil)

        // emptyMailbox("trash") must query server inMailbox and purge em-old-trash too!
        let destroyMuts = try await engine.outbox.emptyMailbox(role: "trash")
        #expect(!destroyMuts.isEmpty)
        _ = try await engine.flushOutbox()
        #expect(await backend.emails["em-old-trash"] == nil)

        // Enqueue 3 offline draftSyncs for the same draft -> must coalesce to 1!
        for i in 1...3 {
            let p = DraftSyncPayload(
                localDraftId: "d-coalesce",
                creationId: "c-draft-\(i)",
                emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true], keywords: ["$draft": true], subject: "V\(i)"),
                messageIdHeader: "m-\(i)@example.com"
            )
            _ = try await engine.outbox.enqueueDraftSync(payload: p)
        }
        let queuedDraftSyncCount = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE mutationType = 'draftSync' AND targetId = 'd-coalesce'") ?? 0
        }
        #expect(queuedDraftSyncCount == 1)

        // Enqueue submitEmail for the same draft -> drops queued draftSync row!
        let submitPayload = SubmitEmailPayload(
            localDraftId: "d-coalesce",
            emailCreationId: "c-send-coalesce",
            emailCreate: EmailCreate(mailboxIds: ["mb-drafts": true], keywords: ["$draft": true], subject: "Final"),
            identityId: "id-1",
            identityEmail: "david@example.com",
            rcptTo: ["alice@example.com"],
            messageIdHeader: "final@example.com",
            sendMode: .immediate,
            draftsMailboxId: "mb-drafts",
            sentMailboxId: "mb-sent"
        )
        _ = try await engine.outbox.enqueueSubmitEmail(payload: submitPayload)
        let afterSubmitDraftSyncCount = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE mutationType = 'draftSync' AND targetId = 'd-coalesce'") ?? 0
        }
        #expect(afterSubmitDraftSyncCount == 0)
    }

    @Test("pruneCaughtUpAckedMutations skips time-based pruning on mid-pagination pages (isFinalPage == false)")
    func midPagePruneDoesNotDropUnobservedAck() throws {
        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }

        try db.writer.write { db in
            try PendingMutationRecord(
                accountId: "acc-test",
                id: "mut-ack-1",
                mutationType: MutationType.emailPatch.rawValue,
                targetId: "em-1",
                payloadJson: "{}",
                preRequestState: "e1",
                ackedNewState: "e3",
                state: .acked,
                createdAt: 100,
                updatedAt: 100
            ).insert(db)

            // Mid-page (e1 -> e2, hasMoreChanges: true) started after ack (t=200): MUST NOT prune yet!
            try MutationOutbox.pruneCaughtUpAckedMutations(
                accountId: "acc-test",
                dataType: .email,
                previousSyncState: "e1",
                currentSyncState: "e2",
                deltaRequestStartedAt: 200,
                isFullReconcile: false,
                isFinalPage: false,
                in: db
            )
            let midCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE id = 'mut-ack-1'") ?? 0
            #expect(midCount == 1)

            // Final page (e2 -> e4, hasMoreChanges: false): now safe to prune!
            try MutationOutbox.pruneCaughtUpAckedMutations(
                accountId: "acc-test",
                dataType: .email,
                previousSyncState: "e2",
                currentSyncState: "e4",
                deltaRequestStartedAt: 200,
                isFullReconcile: false,
                isFinalPage: true,
                in: db
            )
            let finalCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE id = 'mut-ack-1'") ?? 0
            #expect(finalCount == 0)
        }
    }

    @Test("markThreadRead only patches emails whose $seen state differs and is a zero-write no-op when already read")
    func markThreadReadOnlyPatchesEmailsNeedingChange() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        await backend.putEmail(Email(
            id: "em-read-1",
            threadId: "th-mixed",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-300),
            subject: "Mixed thread"
        ))
        await backend.putEmail(Email(
            id: "em-read-2",
            threadId: "th-mixed",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-200),
            subject: "Mixed thread"
        ))
        await backend.putEmail(Email(
            id: "em-unread-3",
            threadId: "th-mixed",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-100),
            subject: "Mixed thread"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(
            accountId: "acc-test",
            client: client,
            database: db,
            configuration: SyncEngineConfiguration(now: { now })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // 1. Marking read on a 3-message thread with 1 unread email must patch ONLY `em-unread-3`.
        let mutation = try #require(try await engine.outbox.markThreadRead(threadId: "th-mixed", isRead: true))
        let payload = try #require(StorageJSON.decode(EmailPatchPayload.self, from: mutation.payloadJson))
        #expect(payload.emailIds == ["em-unread-3"])

        let allRead = try await db.reader.read { db in
            let rows = try EmailRecord.fetchAll(
                db,
                sql: "SELECT * FROM emails WHERE accountId = 'acc-test' AND threadId = 'th-mixed'"
            )
            return rows.allSatisfy { !$0.isUnread }
        }
        #expect(allRead)

        // 2. Marking read again when all messages are already read must be a zero-write no-op returning nil.
        let beforeCount = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations") ?? 0
        }
        let noOp = try await engine.outbox.markThreadRead(threadId: "th-mixed", isRead: true)
        #expect(noOp == nil)
        let afterCount = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations") ?? 0
        }
        #expect(afterCount == beforeCount)

        // 3. Marking unread patches all 3 currently-read emails.
        let unreadMutation = try #require(try await engine.outbox.markThreadRead(threadId: "th-mixed", isRead: false))
        let unreadPayload = try #require(StorageJSON.decode(EmailPatchPayload.self, from: unreadMutation.payloadJson))
        #expect(Set(unreadPayload.emailIds) == Set(["em-read-1", "em-read-2", "em-unread-3"]))
    }
}
