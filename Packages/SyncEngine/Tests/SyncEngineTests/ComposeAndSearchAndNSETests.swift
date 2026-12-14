import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Compose, Undo/Scheduled Send, Hybrid Search & NSE")
struct ComposeAndSearchAndNSETests {
    @Test("Draft sync bundles create-new + destroy-old in one Email/set and updates serverEmailId")
    func draftCreateAndDestroyBatching() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(
            draftAutoSaveDebounce: 0.02,
            draftRemoteSyncIdleDelay: 60.0,
            now: { now }
        )
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()

        // First draft sync creates server draft #1.
        let draft1 = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "local-draft-1",
            identityId: "id-1",
            subject: "Draft v1",
            toJson: StorageJSON.encode([EmailAddressValue(email: "bob@example.com")]),
            bodyMarkdown: "Hello **world**"
        )
        _ = try await engine.draftSync.saveLocalDraft(draft1)
        let serverId1 = try #require(try await engine.draftSync.syncDraftNow(clientId: "local-draft-1"))

        // Second draft sync must bundle create-new AND destroy-old (`serverId1`) in ONE Email/set call!
        var draft2 = draft1
        draft2.subject = "Draft v2"
        draft2.bodyMarkdown = "Updated **draft**"
        _ = try await engine.draftSync.saveLocalDraft(draft2)

        await backend.clearRecordedRequests()
        let serverId2 = try #require(try await engine.draftSync.syncDraftNow(clientId: "local-draft-1"))
        #expect(serverId2 != serverId1)

        let emailSetCalls = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/set" }
        #expect(emailSetCalls.count == 1)
        let call = try #require(emailSetCalls.first)
        #expect(call.arguments["create"]?.objectValue?.count == 1)
        #expect(call.arguments["destroy"]?.arrayValue?.compactMap(\.stringValue) == [serverId1])

        // Old server draft destroyed, local_drafts updated to new serverId2.
        #expect(await backend.emails[serverId1] == nil)
        #expect(await backend.emails[serverId2] != nil)
        let storedDraft = try await engine.draftSync.fetchLocalDraft(clientId: "local-draft-1")
        #expect(storedDraft?.serverEmailId == serverId2)
    }

    @Test("Undo Send populates full RFC 8621 Envelope with HOLDFOR, strips Bcc, and sets UI window to HOLDFOR - 2s")
    func undoSendFullEnvelopeAndBccStripping() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        // Seed parent email for reply threading + forwarded attachment blobId reuse.
        await backend.putEmail(Email(
            id: "em-parent",
            threadId: "th-reply",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-3600),
            messageId: ["<parent-123@example.com>"],
            subject: "Original thread"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(defaultUndoSendDelaySeconds: 10, undoWindowBufferSeconds: 2, now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await backend.clearRecordedRequests()

        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-undo",
            identityId: "id-1",
            inReplyToEmailId: "em-parent",
            subject: "Re: Original thread",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            ccJson: StorageJSON.encode([
                EmailAddressValue(email: "ALICE@example.com"), // duplicate to verify case-insensitive dedup
                EmailAddressValue(email: "bob@example.com"),
            ]),
            bccJson: StorageJSON.encode([EmailAddressValue(email: "secret@example.com")]),
            bodyMarkdown: "Looks great!",
            attachmentsJson: StorageJSON.encode([
                EmailAttachmentValue(blobId: "existing-blob-99", name: "fwd.pdf", type: "application/pdf", size: 4096),
            ])
        )

        let result = try await engine.submissionManager.send(draft: draft, mode: .undoSend(holdForSeconds: 10))
        guard case .submittedOnline(let subId, let emailId) = result.state else {
            Issue.record("Expected submittedOnline")
            return
        }

        // UI undo window = HOLDFOR - 2s = 8s.
        #expect(result.undoWindowExpiresAt == now.addingTimeInterval(8))

        // Verify full RFC 8621 Envelope on server submission.
        let sub = try #require(await backend.submissions[subId])
        let env = try #require(sub.envelope)
        #expect(env.mailFrom.email == "david@example.com")
        #expect(env.mailFrom.parameters?["HOLDFOR"] == "10")
        #expect(env.rcptTo.map(\.email) == ["alice@example.com", "bob@example.com", "secret@example.com"])

        // Verify Bcc was stripped from stored/transmitted Email, reply headers set, and attachment blobId reused!
        let sentEmail = try #require(await backend.emails[emailId])
        #expect(sentEmail.bcc == nil)
        #expect(sentEmail.inReplyTo == ["parent-123@example.com"])
        #expect(sentEmail.references == ["parent-123@example.com"])
        #expect(sentEmail.attachments?.first?.blobId == "existing-blob-99")
        // onSuccessUpdateEmail moved to sent and cleared $draft.
        #expect(sentEmail.mailboxIds?["mb-sent"] == true)
        #expect(sentEmail.mailboxIds?["mb-drafts"] != true)
        #expect(sentEmail.keywords?[EmailKeyword.draft] != true)
    }

    @Test("Scheduled Send clamps to maxDelayedSend, uses HOLDUNTIL, and moves to scheduled (or keeps in drafts)")
    func scheduledSendClampingAndMailboxRouting() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxDelayedSend(3600) // Max 1 hour

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()

        // Request 5 hours from now -> must be clamped to 1 hour (3600s)!
        let requested = now.addingTimeInterval(5 * 3600)
        let expectedClamped = now.addingTimeInterval(3600)

        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-sched",
            identityId: "id-1",
            subject: "Scheduled ping",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "See you soon"
        )

        let res = try await engine.submissionManager.send(draft: draft, mode: .scheduled(sendAt: requested))
        #expect(res.effectiveScheduledSendAt == expectedClamped)

        guard case .submittedOnline(let subId, let emailId) = res.state else {
            Issue.record("Expected submittedOnline")
            return
        }
        let sub = try #require(await backend.submissions[subId])
        #expect(sub.envelope?.mailFrom.parameters?["HOLDUNTIL"] == JMAPCoding.formatUTCDate(expectedClamped))

        let schedEmail = try #require(await backend.emails[emailId])
        #expect(schedEmail.mailboxIds?["mb-scheduled"] == true)
        #expect(schedEmail.mailboxIds?["mb-drafts"] != true)

        // Now remove `scheduled` role mailbox and verify scheduled send keeps email in `drafts`!
        try await db.writer.write { db in
            try db.execute(sql: "DELETE FROM mailboxes WHERE id = 'mb-scheduled'")
        }
        let draftNoSched = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-sched-2",
            identityId: "id-1",
            subject: "Scheduled without role",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Fallback to drafts"
        )
        let res2 = try await engine.submissionManager.send(draft: draftNoSched, mode: .scheduled(sendAt: now.addingTimeInterval(1800)))
        guard case .submittedOnline(_, let emailId2) = res2.state else {
            Issue.record("Expected submittedOnline")
            return
        }
        let keptInDrafts = try #require(await backend.emails[emailId2])
        #expect(keptInDrafts.mailboxIds?["mb-drafts"] == true)
        #expect(keptInDrafts.keywords?[EmailKeyword.draft] == true)
    }

    @Test("Two-step cancel sends undoStatus=canceled ALONE first, returns alreadySent on cannotUnsend without touching email")
    func twoStepCancelSuccessAndCannotUnsend() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()

        // Case A: cannotUnsend on Step 1 -> MUST return .alreadySent and NOT send Step 2!
        let draftA = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-a",
            identityId: "id-1",
            subject: "Too late",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Already gone"
        )
        let sentA = try await engine.submissionManager.send(draft: draftA, mode: .undoSend(holdForSeconds: 10))
        guard case .submittedOnline(let subIdA, let emailIdA) = sentA.state else {
            Issue.record("Expected submittedOnline")
            return
        }

        await backend.setCannotUnsend([subIdA])
        await backend.clearRecordedRequests()

        let cancelA = try await engine.submissionManager.cancelSubmission(submissionId: subIdA)
        #expect(cancelA == .alreadySent)

        // Only 1 JMAP request (Step 1 ALONE) was sent; Email/set was NEVER called!
        let reqsA = await backend.recordedRequests
        #expect(reqsA.count == 1)
        #expect(reqsA[0].methodCalls.map(\.name) == ["EmailSubmission/set"])
        #expect(await backend.emails[emailIdA]?.mailboxIds?["mb-sent"] == true)

        // Case B: Step 1 succeeds -> Step 2 destroys submission and moves email back to drafts with $draft: true!
        let draftB = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-b",
            identityId: "id-1",
            subject: "Catch in time",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Oops wait"
        )
        let sentB = try await engine.submissionManager.send(draft: draftB, mode: .undoSend(holdForSeconds: 10))
        guard case .submittedOnline(let subIdB, let emailIdB) = sentB.state else {
            Issue.record("Expected submittedOnline")
            return
        }

        await backend.clearRecordedRequests()
        let cancelB = try await engine.submissionManager.cancelSubmission(submissionId: subIdB)
        #expect(cancelB == .canceled(restoredEmailId: emailIdB))

        // Verify TWO separate HTTP requests: Step 1 (update undoStatus ALONE) then Step 2 (destroy + Email/set patch)!
        let reqsB = await backend.recordedRequests
        #expect(reqsB.count == 2)
        #expect(reqsB[0].methodCalls.map(\.name) == ["EmailSubmission/set"])
        #expect(reqsB[1].methodCalls.map(\.name) == ["EmailSubmission/set", "Email/set"])

        let restoredEmail = try #require(await backend.emails[emailIdB])
        #expect(restoredEmail.mailboxIds?["mb-drafts"] == true)
        #expect(restoredEmail.mailboxIds?["mb-sent"] != true)
        #expect(restoredEmail.keywords?[EmailKeyword.draft] == true)
        #expect(await backend.submissions[subIdB] == nil)
    }

    @Test("Offline send holds locally during undo window, uses remaining HOLDFOR when back online or immediate if elapsed")
    func offlineSendPolicy() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(defaultUndoSendDelaySeconds: 10, undoWindowBufferSeconds: 2, now: { clock.withLock { $0 } })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()

        // 1. Offline send canceled locally before network flush -> zero network calls.
        let draftCancel = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "offline-1",
            identityId: "id-1",
            subject: "Cancel offline",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Nevermind"
        )
        let resCancel = try await engine.submissionManager.send(draft: draftCancel, mode: .undoSend(holdForSeconds: 10), isOffline: true)
        guard case .queuedOffline(let mutId1) = resCancel.state else {
            Issue.record("Expected queuedOffline")
            return
        }
        let canceled = try await engine.submissionManager.cancelOfflineSubmission(mutationId: mutId1)
        #expect(canceled == .canceledOffline)

        // 2. Offline send with 8s undo window; come back online after 3s -> remaining HOLDFOR == 5s!
        let draftRemaining = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "offline-2",
            identityId: "id-1",
            subject: "Partial window",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Mid window"
        )
        _ = try await engine.submissionManager.send(draft: draftRemaining, mode: .undoSend(holdForSeconds: 10), isOffline: true)
        clock.withLock { $0 = $0.addingTimeInterval(3) }
        _ = try await engine.flushOutbox()

        let partialSub = try #require(await backend.submissions.values.first)
        #expect(partialSub.envelope?.mailFrom.parameters?["HOLDFOR"] == "5")

        // 3. Offline send whose undo window elapsed while offline -> sends immediately with NO HOLDFOR!
        let draftElapsed = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "offline-3",
            identityId: "id-1",
            subject: "Elapsed window",
            toJson: StorageJSON.encode([EmailAddressValue(email: "bob@example.com")]),
            bodyMarkdown: "Send right away"
        )
        _ = try await engine.submissionManager.send(draft: draftElapsed, mode: .undoSend(holdForSeconds: 10), isOffline: true)
        clock.withLock { $0 = $0.addingTimeInterval(30) }
        _ = try await engine.flushOutbox()

        let subs = await backend.submissions.values
        let immediateSub = try #require(subs.first { $0.id != partialSub.id })
        #expect(immediateSub.envelope?.mailFrom.parameters == nil)
    }

    @Test("HybridSearchCoordinator yields instant local FTS5 results then merges deduplicated remote SearchSnippets")
    func hybridSearchMergeAndOperators() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        // Local + remote match (within 90 days)
        await backend.putEmail(Email(
            id: "em-local-both",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$flagged": true],
            receivedAt: now.addingTimeInterval(-3600),
            from: [EmailAddress(name: "Alice", email: "alice@example.com")],
            subject: "Quarterly invoice",
            hasAttachment: true,
            preview: "Attached invoice for Q3"
        ))
        // Remote-only match (older than 90 days, not cached locally!)
        await backend.putEmail(Email(
            id: "em-remote-only",
            threadId: "th-2",
            mailboxIds: ["mb-archive": true],
            keywords: ["$flagged": true],
            receivedAt: now.addingTimeInterval(-200 * 86_400),
            from: [EmailAddress(name: "Alice", email: "alice@example.com")],
            subject: "Old invoice 2024",
            hasAttachment: true,
            preview: "Historical invoice"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        _ = try await engine.indexAllPendingSearchEntries()

        var snapshots: [HybridSearchSnapshot] = []
        for await snap in engine.searchCoordinator.searchStream(
            query: "from:alice subject:invoice has:attachment is:unread is:pinned"
        ) {
            snapshots.append(snap)
        }

        #expect(snapshots.count == 2)
        // Snapshot 1: instant local FTS5 result only.
        #expect(snapshots[0].isRemotePending == true)
        #expect(snapshots[0].items.map(\.email.id) == ["em-local-both"])
        #expect(snapshots[0].items.first?.source == .local)

        // Snapshot 2: merged + deduplicated local & remote with <mark> SearchSnippets!
        #expect(snapshots[1].isRemotePending == false)
        #expect(snapshots[1].items.map(\.email.id) == ["em-local-both", "em-remote-only"])
        let mergedBoth = snapshots[1].items.first { $0.email.id == "em-local-both" }
        #expect(mergedBoth?.source == .both)
        #expect(mergedBoth?.highlightedSubject?.contains("<mark>") == true)
        let remoteOnly = snapshots[1].items.first { $0.email.id == "em-remote-only" }
        #expect(remoteOnly?.source == .remote)
        #expect(remoteOnly?.highlightedPreview?.contains("<mark>") == true)
    }

    @Test("NSESyncHelper fetches bounded inbox emails via openForExtension without advancing sync_states")
    func nseSyncHelperBoundedFetchWithoutAdvancingSyncStates() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        await backend.putEmail(Email(
            id: "em-initial",
            threadId: "th-initial",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-3600),
            from: [EmailAddress(email: "old@example.com")],
            subject: "Initial"
        ))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nse-test-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("fastermail.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainDB = try AppGroupDatabase.openMainApp(at: dbURL, observesDarwinChanges: false)
        let client = await backend.makeClient()
        defer {
            try? mainDB.close()
            Task { await backend.teardown() }
        }

        let config = SyncEngineConfiguration(nseMaxBodyValueBytes: 2048, nseFetchLimit: 5, now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: mainDB, configuration: config)
        _ = try await engine.bootstrap()

        // Capture sync_states before NSE runs.
        let beforeSyncState = try await mainDB.reader.read { db in
            try SyncStateRecord.fetchOne(db, sql: "SELECT * FROM sync_states WHERE accountId = 'acc-test' AND dataType = 'Email'")
        }
        #expect(beforeSyncState?.stateToken == "e1")

        // New email arrives on server after initial sync.
        await backend.putEmail(Email(
            id: "em-push-1",
            threadId: "th-push-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-10),
            from: [EmailAddress(name: "Push Sender", email: "push@example.com")],
            subject: "New push notification",
            preview: "Preview text",
            bodyValues: ["t1": EmailBodyValue(value: "Body snippet")],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")]
        ))
        await backend.setEmailState("e2")
        await backend.clearRecordedRequests()

        // Observe resumeNotification & suspendNotification during NSE run.
        let notifState = Mutex<(resumes: Int, suspends: Int)>((0, 0))
        let resumeToken = NotificationCenter.default.addObserver(
            forName: Database.resumeNotification,
            object: nil,
            queue: nil
        ) { _ in notifState.withLock { $0.resumes += 1 } }
        let suspendToken = NotificationCenter.default.addObserver(
            forName: Database.suspendNotification,
            object: nil,
            queue: nil
        ) { _ in notifState.withLock { $0.suspends += 1 } }
        defer {
            NotificationCenter.default.removeObserver(resumeToken)
            NotificationCenter.default.removeObserver(suspendToken)
        }

        let nseHelper = NSESyncHelper(accountId: "acc-test", client: client, configuration: config)
        let nseResult = try await nseHelper.syncNewInboxMessages(databaseURL: dbURL)

        #expect(nseResult.wroteToDatabase == true)
        #expect(nseResult.postedDarwinNotification == true)
        #expect(nseResult.fetchedEmails.map(\.id) == ["em-push-1"])

        // Verify resumeNotification & suspendNotification were balanced!
        let counts = notifState.withLock { $0 }
        #expect(counts.resumes >= 1)
        #expect(counts.suspends >= 1)

        // Verify single batched JMAP request with limit=5, #ids back-reference, and maxBodyValueBytes=2048!
        let reqs = await backend.recordedRequests
        #expect(reqs.count == 1)
        #expect(reqs[0].methodCalls.count == 2)
        #expect(reqs[0].methodCalls[0].name == "Email/query")
        #expect(reqs[0].methodCalls[0].arguments["limit"]?.intValue == 5)
        #expect(reqs[0].methodCalls[1].name == "Email/get")
        #expect(reqs[0].methodCalls[1].arguments["maxBodyValueBytes"]?.intValue == 2048)
        #expect(reqs[0].methodCalls[1].arguments["#ids"] != nil)

        // CRITICAL: `sync_states` MUST NOT have advanced, `needsFtsIndex == true`, and `lastSuccessfulNSEWriteAt` is set!
        let (afterSyncState, pushedEmail, account) = try await mainDB.reader.read { db in
            let state = try SyncStateRecord.fetchOne(db, sql: "SELECT * FROM sync_states WHERE accountId = 'acc-test' AND dataType = 'Email'")
            let email = try EmailRecord.fetchOne(accountId: "acc-test", id: "em-push-1", in: db)
            let acc = try AccountRecord.fetchOne(db, sql: "SELECT * FROM accounts WHERE accountId = 'acc-test'")
            return (state, email, acc)
        }
        #expect(afterSyncState?.stateToken == "e1")
        #expect(pushedEmail?.needsFtsIndex == true)
        #expect(account?.lastSuccessfulNSEWriteAt == now.timeIntervalSince1970)
    }
}
