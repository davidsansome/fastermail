import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Compose, Undo/Scheduled Send, Hybrid Search & NSE", .serialized)
struct ComposeAndSearchAndNSETests {
    @Test("Draft sync creates the new copy before destroying the old one, and updates serverEmailId")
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
        await engine.waitForOlderMail()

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

        // Second draft sync creates the new copy, and only then removes the old one (`serverId1`).
        var draft2 = draft1
        draft2.subject = "Draft v2"
        draft2.bodyMarkdown = "Updated **draft**"
        _ = try await engine.draftSync.saveLocalDraft(draft2)

        await backend.clearRecordedRequests()
        let serverId2 = try #require(try await engine.draftSync.syncDraftNow(clientId: "local-draft-1"))
        #expect(serverId2 != serverId1)

        let emailSetCalls = await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/set" }
        #expect(emailSetCalls.count == 2)
        #expect(emailSetCalls.first?.arguments["create"]?.objectValue?.count == 1)
        #expect(emailSetCalls.first?.arguments["destroy"] == nil)
        #expect(emailSetCalls.last?.arguments["destroy"]?.arrayValue?.compactMap(\.stringValue) == [serverId1])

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
        await engine.waitForOlderMail()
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
        await engine.waitForOlderMail()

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

    @Test("Canceling a submission the server no longer has removes the local row without touching the email")
    func cancelMissingSubmission() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        try await db.writer.write {
            try EmailSubmissionRecord(
                accountId: "acc-test", id: "sub-gone", identityId: "id-1", emailId: "em-gone",
                undoStatus: SubmissionUndoStatus.pending.rawValue
            ).save($0)
        }
        await backend.clearRecordedRequests()

        let result = try await engine.submissionManager.cancelSubmission(submissionId: "sub-gone")

        #expect(result == .noLongerScheduled)
        let rows = try await db.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email_submissions") }
        #expect(rows == 0)
        let calls = await backend.recordedRequests.flatMap { $0.methodCalls.map(\.name) }
        #expect(calls == ["EmailSubmission/get", "EmailSubmission/set", "EmailSubmission/get"])
    }

    @Test("Two-step cancel sends undoStatus=canceled first, with no change to the email, returns alreadySent on cannotUnsend without touching email")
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
        await engine.waitForOlderMail()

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

        // Only 1 JMAP request (Step 1) was sent; Email/set was NEVER called!
        let reqsA = await backend.recordedRequests
        #expect(reqsA.count == 1)
        #expect(reqsA[0].methodCalls.map(\.name) == ["EmailSubmission/get", "EmailSubmission/set"])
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

        // Verify TWO separate HTTP requests: Step 1 (update undoStatus, and see what it was) then Step 2 (destroy + Email/set patch)!
        let reqsB = await backend.recordedRequests
        #expect(reqsB.count == 2)
        #expect(reqsB[0].methodCalls.map(\.name) == ["EmailSubmission/get", "EmailSubmission/set"])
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
        await engine.waitForOlderMail()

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

        // 2. Offline send with 8s undo window, released 2s after it; online after 3s -> HOLDFOR == 7s.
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
        #expect(partialSub.envelope?.mailFrom.parameters?["HOLDFOR"] == "7")

        // 3. Offline send whose release time passed while offline -> sends immediately with NO HOLDFOR!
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

        // No older pinned mail at bootstrap, so that there is a remote-only result.
        let config = SyncEngineConfiguration(maxOlderEagerEmails: 0, now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.indexAllPendingSearchEntries()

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

    @Test("The server's matches are added to rows already found without moving them or searching for them again")
    func serverMatchesKeepLocalOrder() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        // All of one second.
        for id in ["a", "b", "c", "server"] {
            await backend.putEmail(Email(
                id: id, threadId: "t-\(id)", mailboxIds: ["mb-archive": true], receivedAt: now,
                from: [EmailAddress(email: "alice@example.com")], subject: "Invoice"
            ))
        }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        // Nothing is stored, so what is found again would be missing.
        let coordinator = HybridSearchCoordinator(
            accountId: "acc-test", client: client, database: try AppGroupDatabase.openInMemory()
        )
        let known = ["b", "c", "a"].map { id in
            HybridSearchItem(
                email: SearchResultEmail(EmailRecord(
                    accountId: "acc-test", id: id, threadId: "t-\(id)", receivedAt: now.timeIntervalSince1970
                )),
                source: .local
            )
        }

        let merged = try await coordinator.searchHybrid(query: "invoice", local: known)

        #expect(merged.remoteError == nil)
        #expect(merged.items.map(\.id) == ["b", "c", "a", "server"])
        #expect(merged.items.map(\.source) == [.both, .both, .both, .remote])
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

        let mainDB = try AppGroupDatabase.openMainApp(
            at: dbURL, observesSuspensionNotifications: false, observesDarwinChanges: false
        )
        let client = await backend.makeClient()
        defer {
            try? mainDB.close()
            Task { await backend.teardown() }
        }

        let config = SyncEngineConfiguration(nseMaxBodyValueBytes: 2048, nseFetchLimit: 5, now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: mainDB, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // Its requests would be counted with the extension's.
        await engine.stopBackgroundFetches()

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
        // Far more unread mail than is stored here.
        await backend.setFigures(of: "mb-inbox", unread: 41, total: 90)
        await backend.clearRecordedRequests()

        // Observe resumeNotification & suspendNotification during NSE run.
        let notifState = Mutex<(resumes: Int, suspends: Int)>((0, 0))
        let center = NotificationCenter()
        let resumeToken = center.addObserver(
            forName: Database.resumeNotification,
            object: nil,
            queue: nil
        ) { _ in notifState.withLock { $0.resumes += 1 } }
        let suspendToken = center.addObserver(
            forName: Database.suspendNotification,
            object: nil,
            queue: nil
        ) { _ in notifState.withLock { $0.suspends += 1 } }
        defer {
            center.removeObserver(resumeToken)
            center.removeObserver(suspendToken)
        }

        let nseHelper = NSESyncHelper(accountId: "acc-test", client: client, configuration: config, notificationCenter: center)
        let nseResult = try await nseHelper.syncNewInboxMessages(databaseURL: dbURL)

        #expect(nseResult.wroteToDatabase == true)
        #expect(nseResult.postedDarwinNotification == true)
        #expect(nseResult.fetchedEmails.map(\.id) == ["em-push-1"])
        #expect(nseResult.inboxUnreadCount == 41)

        // Verify resumeNotification & suspendNotification were balanced!
        let counts = notifState.withLock { $0 }
        #expect(counts.resumes >= 1)
        #expect(counts.suspends == counts.resumes)

        // Verify batched metadata request with limit=5, #ids back-reference, and maxBodyValueBytes=2048,
        // followed by the full body of the newest email even though its size is unknown.
        let reqs = await backend.recordedRequests
        try #require(reqs.count == 2)
        #expect(reqs[1].methodCalls.map(\.name) == ["Email/get"])
        #expect(reqs[1].methodCalls[0].arguments["ids"]?.arrayValue?.compactMap(\.stringValue) == ["em-push-1"])
        #expect(reqs[0].methodCalls.count == 3)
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
        #expect(pushedEmail?.bodyFetched == true)
        #expect(account?.lastSuccessfulNSEWriteAt == now.timeIntervalSince1970)
    }

    @Test("Online send persists inFlight row BEFORE execute, catches uncertain drop into needsReconcile, rejects duplicate send, and validates wildcard overrides")
    func onlineSendCrashSafetyAndWildcardValidation() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-wild", name: "Wild", email: "*@example.com"))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(outboxBaseRetryDelay: 0.2, now: { clock.withLock { $0 } })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // 1. Strict wildcard validation: reject literal `*` local part and wrong domain, accept matching domain (case-insensitive).
        #expect(throws: SyncEngineError.self) {
            _ = try ComposeSubmissionManager.validateFromEmailOverride("*@example.com", against: "*@example.com")
        }
        #expect(throws: SyncEngineError.self) {
            _ = try ComposeSubmissionManager.validateFromEmailOverride("bad*alias@example.com", against: "*@example.com")
        }
        #expect(throws: SyncEngineError.self) {
            _ = try ComposeSubmissionManager.validateFromEmailOverride("spoof@evil.com", against: "*@example.com")
        }
        let validWild = try ComposeSubmissionManager.validateFromEmailOverride("billing@EXAMPLE.COM", against: "*@example.com")
        #expect(validWild == "billing@EXAMPLE.COM")

        // 2. Online send hits `commitThenDrop` -> MUST NOT rethrow, MUST persist `needsReconcile`, and MUST reject a second send for same draft!
        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-online-drop",
            identityId: "id-wild",
            subject: "Online drop safety",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Must never double-send",
            fromEmail: "sales@example.com"
        )
        await backend.setCommitThenDropNext(true)
        let sendResult = try await engine.submissionManager.send(draft: draft, mode: .immediate)
        guard case .queuedOffline(let mutId) = sendResult.state else {
            Issue.record("Expected queuedOffline after uncertain online send drop")
            return
        }

        // Duplicate send for same draft must be rejected while pending!
        await #expect(throws: SyncEngineError.self) {
            _ = try await engine.submissionManager.send(draft: draft, mode: .immediate)
        }

        let rowState = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM pending_mutations WHERE id = ?", arguments: [mutId])
        }
        #expect(rowState == PendingMutationState.needsReconcile.rawValue)
        #expect(await backend.submissions.count == 1)

        // Script EmailSubmission/changes and flush -> reconciles without creating a second submission!
        let subId = try #require(await backend.submissions.keys.first)
        let subState = await backend.submissionState
        await backend.scriptChanges(
            method: "EmailSubmission/changes",
            sinceState: "s1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "s1",
                newState: subState,
                hasMoreChanges: false,
                created: [subId],
                updated: [],
                destroyed: []
            )
        )
        await backend.clearRecordedRequests()
        let reconcileFlush = try await engine.flushOutbox()
        #expect(reconcileFlush.reconciledCount == 1)
        #expect(await backend.submissions.count == 1)
    }

    @Test("DraftSyncManager.retireDraft prevents post-send resurrection and saveLocalDraft never overwrites DB serverEmailId")
    func draftRetireAndServerEmailIdPreservation() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(draftAutoSaveDebounce: 0.05, draftRemoteSyncIdleDelay: 60.0, now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        let initialDraft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-protect",
            identityId: "id-1",
            subject: "First",
            toJson: StorageJSON.encode([EmailAddressValue(email: "bob@example.com")]),
            bodyMarkdown: "Body 1",
            fromEmail: "david@example.com"
        )
        _ = try await engine.draftSync.saveLocalDraft(initialDraft)
        let realServerId = try #require(try await engine.draftSync.syncDraftNow(clientId: "draft-protect"))

        // Caller passes a stale non-nil serverEmailId -> saveLocalDraft MUST preserve `realServerId`!
        var staleSnapshot = initialDraft
        staleSnapshot.serverEmailId = "stale-old-id"
        staleSnapshot.subject = "Updated"
        let saved = try await engine.draftSync.saveLocalDraft(staleSnapshot)
        #expect(saved.serverEmailId == realServerId)

        // Schedule debounced auto-save then immediately send (which calls retireDraft) -> auto-save must NOT resurrect local_drafts!
        await engine.draftSync.scheduleAutoSave(staleSnapshot)
        _ = try await engine.submissionManager.send(draft: staleSnapshot, mode: .immediate)
        try await Task.sleep(for: .milliseconds(100))

        let resurrected = try await engine.draftSync.fetchLocalDraft(clientId: "draft-protect")
        #expect(resurrected == nil, "Retired sent draft must never be resurrected by late debounced auto-save")
    }

    @Test("Undo Send with maxDelayedSend == 0 falls back to local outbox hold, and cancelOfflineSubmission handles acked and reconciling rows")
    func undoSendZeroMaxDelayedSendAndOfflineCancelStates() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxDelayedSend(0)

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(defaultUndoSendDelaySeconds: 10, undoWindowBufferSeconds: 2, now: { clock.withLock { $0 } })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // 1. Server reports maxDelayedSend == 0 -> Undo Send holds locally in outbox instead of sending invalid HOLDFOR!
        let draftHold = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-local-hold",
            identityId: "id-1",
            subject: "Local hold undo",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Wait 8s"
        )
        let resHold = try await engine.submissionManager.send(draft: draftHold, mode: .undoSend(holdForSeconds: 10))
        guard case .queuedOffline(let holdMutId) = resHold.state else {
            Issue.record("Expected local outbox hold when maxDelayedSend == 0")
            return
        }
        #expect(resHold.undoWindowExpiresAt != nil)
        #expect(await backend.submissions.isEmpty)

        // Canceling during local hold window removes it cleanly without hitting server.
        let cancelHold = try await engine.submissionManager.cancelOfflineSubmission(mutationId: holdMutId)
        #expect(cancelHold == .canceledOffline)

        // 2. Cancel intent on a `needsReconcile` row prevents reconciliation from resending!
        let draftCancelReconcile = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-cancel-reconcile",
            identityId: "id-1",
            subject: "Cancel while reconciling",
            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
            bodyMarkdown: "Do not resend"
        )
        await backend.setDropNextBeforeCommit(true)
        let uncertainRes = try await engine.submissionManager.send(draft: draftCancelReconcile, mode: .immediate)
        guard case .queuedOffline(let recMutId) = uncertainRes.state else {
            Issue.record("Expected queuedOffline")
            return
        }
        let cancelRec = try await engine.submissionManager.cancelOfflineSubmission(mutationId: recMutId)
        #expect(cancelRec == .cancelPending)

        // Now flush -> reconciliation honors `cancelRequested` and drops the send!
        _ = try await engine.flushOutbox()
        #expect(await backend.submissions.isEmpty)
        let remaining = try await db.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE id = ? AND state != 'failed'", arguments: [recMutId]) ?? 0
        }
        #expect(remaining == 0)
    }

    @Test("HybridSearchCoordinator handles duplicate snippets safely, preserves local optimistic EmailRecord, and fetchAndCacheThread caches remote threads")
    func hybridSearchMergeSafetyAndFetchAndCacheThread() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        await backend.putEmail(Email(
            id: "em-local-opt",
            threadId: "th-opt",
            mailboxIds: ["mb-inbox": true],
            keywords: [:], // unread on server
            receivedAt: now.addingTimeInterval(-600),
            from: [EmailAddress(email: "alice@example.com")],
            subject: "Optimistic search item",
            preview: "Preview"
        ))
        await backend.putEmail(Email(
            id: "em-remote-thread-1",
            threadId: "th-remote-old",
            mailboxIds: ["mb-archive": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-200 * 86_400),
            from: [EmailAddress(email: "bob@example.com")],
            subject: "Ancient remote thread",
            preview: "Old message",
            bodyValues: ["t1": EmailBodyValue(value: "Full remote thread body")],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")]
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await engine.indexAllPendingSearchEntries()

        // Mark `em-local-opt` read optimistically (NOT flushed to server yet).
        _ = try await engine.outbox.markRead(emailIds: ["em-local-opt"], isRead: true)

        // Inject duplicate SearchSnippet entries for the same emailId -> must NOT crash!
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "SearchSnippet/get" {
                return InvocationResponse(
                    name: "SearchSnippet/get",
                    arguments: [
                        "accountId": .string("acc-test"),
                        "list": .array([
                            .object(["emailId": .string("em-local-opt"), "subject": .string("<mark>Optimistic</mark> first")]),
                            .object(["emailId": .string("em-local-opt"), "subject": .string("<mark>Optimistic</mark> duplicate")]),
                        ]),
                    ],
                    callId: call.callId
                )
            }
            return nil
        }

        let snap = try await engine.searchCoordinator.searchHybrid(query: "Optimistic")
        let item = try #require(snap.items.first { $0.email.id == "em-local-opt" })
        #expect(item.source == .both)
        #expect(item.highlightedSubject == "<mark>Optimistic</mark> first")
        #expect(item.email.isUnread == false, "Merge MUST preserve local optimistic EmailRecord rather than overwriting with stale server state")

        // Reset handler and verify fetchAndCacheThread caches remote-only thread into SQLite + summaries!
        await backend.setCustomMethodHandler(nil)
        try await engine.fetchAndCacheThread(threadId: "th-remote-old")

        let (cachedEmail, cachedSummary) = try await db.reader.read { db in
            let em = try EmailRecord.fetchOne(accountId: "acc-test", id: "em-remote-thread-1", in: db)
            let sum = try ThreadMailboxSummaryRecord.fetchOne(
                db,
                sql: "SELECT * FROM thread_mailbox_summaries WHERE accountId = 'acc-test' AND threadId = 'th-remote-old'"
            )
            return (em, sum)
        }
        #expect(cachedEmail?.bodyFetched == true)
        #expect(cachedEmail?.textBody == "Full remote thread body")
        #expect(cachedSummary != nil)
    }

    @Test("NSESyncHelper uses lastNotifiedReceivedAt so SSE race never suppresses real new-mail alerts, and honors handleExpiration")
    func nseLastNotifiedWatermarkAndTerminalExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        await backend.putEmail(Email(
            id: "em-base",
            threadId: "th-base",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-3600),
            subject: "Base"
        ))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nse-race-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("fastermail.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainDB = try AppGroupDatabase.openMainApp(
            at: dbURL, observesSuspensionNotifications: false, observesDarwinChanges: false
        )
        let client = await backend.makeClient()
        defer {
            try? mainDB.close()
            Task { await backend.teardown() }
        }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: mainDB, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // New unread email arrives AND main-app SSE/delta sync writes it to SQLite BEFORE NSE runs!
        let raceEmail = Email(
            id: "em-sse-race",
            threadId: "th-sse-race",
            mailboxIds: ["mb-inbox": true],
            keywords: [:], // unread!
            receivedAt: now.addingTimeInterval(-5),
            from: [EmailAddress(name: "Boss", email: "boss@example.com")],
            subject: "Urgent message"
        )
        await backend.putEmail(raceEmail)
        try await mainDB.writer.write { db in
            _ = try SyncRecordMapper.emailRecord(from: raceEmail, accountId: "acc-test")
                .upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
        }

        // NSE runs: even though `em-sse-race` is ALREADY in SQLite, `receivedAt > lastNotifiedReceivedAt`,
        // so NSE MUST still return it in `fetchedEmails` and advance `lastNotifiedReceivedAt`!
        let nseHelper = NSESyncHelper(
            accountId: "acc-test", client: client, configuration: config, notificationCenter: NotificationCenter()
        )
        let res1 = try await nseHelper.syncNewInboxMessages(databaseURL: dbURL)
        #expect(res1.fetchedEmails.map(\.id) == ["em-sse-race"])
        #expect(res1.wroteToDatabase == false)

        // Second push with no newer mail -> watermark already advanced, so returns empty!
        let nseHelper2 = NSESyncHelper(
            accountId: "acc-test", client: client, configuration: config, notificationCenter: NotificationCenter()
        )
        let res2 = try await nseHelper2.syncNewInboxMessages(databaseURL: dbURL)
        #expect(res2.fetchedEmails.isEmpty)

        // Terminal expiration guard: calling handleExpiration() before sync prevents reopening DB!
        let nseDB = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
        defer { try? nseDB.close() }
        let expiringHelper = NSESyncHelper(
            accountId: "acc-test", client: client, configuration: config, notificationCenter: NotificationCenter()
        )
        expiringHelper.handleExpiration()
        await #expect(throws: CancellationError.self) {
            _ = try await expiringHelper.syncNewInboxMessages(using: nseDB)
        }
        #expect(nseDB.isTerminallyExpired)
    }

    @Test("A push that expires while its database is being opened suspends at once")
    func expiryWhileOpening() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mail.sqlite")
        try AppGroupDatabase.openMainApp(at: url, observesDarwinChanges: false).close()
        // Locks out even readers, so opening waits.
        var lasting = Configuration()
        lasting.allowsUnsafeTransactions = true
        let locker = try DatabaseQueue(path: url.path, configuration: lasting)
        try await locker.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE; CREATE TABLE lock (id)")
        }

        let center = NotificationCenter()
        let isSuspended = Mutex<Bool?>(nil)
        let observers = [(Database.resumeNotification, false), (Database.suspendNotification, true)].map { name, value in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in isSuspended.withLock { $0 = value } }
        }
        defer { observers.forEach(center.removeObserver) }
        let backend = MockJMAPBackend()
        let helper = NSESyncHelper(
            accountId: "acc-test", client: await backend.makeClient(), notificationCenter: center
        )
        defer { Task { await backend.teardown() } }
        let isDone = Mutex(false)
        let sync = Task.detached {
            defer { isDone.withLock { $0 = true } }
            _ = try await helper.syncNewInboxMessages(databaseURL: url)
        }
        while isSuspended.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(1)) }

        helper.handleExpiration()
        #expect(isSuspended.withLock { $0 } == true)
        #expect(!isDone.withLock { $0 })

        try locker.close()
        await #expect(throws: CancellationError.self) { try await sync.value }
        #expect(isSuspended.withLock { $0 } == true)
    }

    @Test("NSESyncHelper caches the newest email's body despite a large attachment and when the main app stored the metadata first")
    func nseCachesNewestBodyWithAttachmentAfterSyncRace() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-base",
            threadId: "th-base",
            mailboxIds: ["mb-inbox": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-3600),
            subject: "Base"
        ))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nse-body-\(UUID().uuidString)")
        let dbURL = tempDir.appendingPathComponent("fastermail.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mainDB = try AppGroupDatabase.openMainApp(
            at: dbURL, observesSuspensionNotifications: false, observesDarwinChanges: false
        )
        let client = await backend.makeClient()
        defer {
            try? mainDB.close()
            Task { await backend.teardown() }
        }
        let config = SyncEngineConfiguration(now: { now })
        _ = try await SyncEngine(accountId: "acc-test", client: client, database: mainDB, configuration: config).bootstrap()

        // Nearly all of the 5 MB is the attachment; the body itself is tiny.
        await backend.putEmail(Email(
            id: "em-photo",
            threadId: "th-photo",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            size: 5_000_000,
            receivedAt: now.addingTimeInterval(-5),
            subject: "Photo",
            hasAttachment: true,
            bodyValues: ["t1": EmailBodyValue(value: "See attached", isTruncated: false)],
            textBody: [EmailBodyPart(partId: "t1", type: "text/plain")],
            attachments: [EmailBodyPart(partId: "a1", blobId: "b-photo", size: 4_900_000, name: "photo.jpg", type: "image/jpeg")]
        ))
        // The silent push made the main app store the metadata before the extension ran.
        let metadataOnly = Email(
            id: "em-photo",
            threadId: "th-photo",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            size: 5_000_000,
            receivedAt: now.addingTimeInterval(-5),
            subject: "Photo",
            hasAttachment: true
        )
        try await mainDB.writer.write { db in
            _ = try SyncRecordMapper.emailRecord(from: metadataOnly, accountId: "acc-test")
                .upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
        }

        let helper = NSESyncHelper(
            accountId: "acc-test", client: client, configuration: config, notificationCenter: NotificationCenter()
        )
        let result = try await helper.syncNewInboxMessages(databaseURL: dbURL)
        #expect(result.fetchedEmails.map(\.id) == ["em-photo"])
        #expect(result.wroteToDatabase)

        let stored = try await mainDB.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-photo", in: db)
        }
        #expect(stored?.bodyFetched == true)
        #expect(stored?.textBody == "See attached")
    }

    @Test("Sending a lazily-synced draft destroys remote server draft, local email, local_drafts, and Drafts thread summary even if caller snapshot has nil serverEmailId or already retired draft")
    func sendDestroysSyncedDraftRemotelyAndLocally() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-1", name: "Alice Example", email: "alice@example.com"))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer {
            db.resume()
            try? db.close()
            Task { await backend.teardown() }
        }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // 1. Save local draft and lazily sync it to the server (sets local_drafts.serverEmailId).
        let clientId = "draft-send-cleanup-1"
        let initialDraft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: clientId,
            serverEmailId: nil,
            identityId: "id-1",
            subject: "Draft to delete on send",
            toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
            ccJson: "[]",
            bccJson: "[]",
            bodyMarkdown: "Hello Bob, testing draft cleanup on send.",
            updatedAt: now.timeIntervalSince1970
        )
        _ = try await engine.draftSync.saveLocalDraft(initialDraft)
        let syncedServerDraftId = try #require(try await engine.draftSync.syncDraftNow(clientId: clientId))

        // Simulate delta sync having materialized the server draft into local `emails` + `thread_mailbox_summaries` in Drafts.
        let draftThreadId = "th-draft-only-\(syncedServerDraftId)"
        try await db.writer.write { db in
            let draftEmail = EmailRecord(
                accountId: "acc-test",
                id: syncedServerDraftId,
                threadId: draftThreadId,
                receivedAt: now.timeIntervalSince1970,
                sentAt: now.timeIntervalSince1970,
                subject: "Draft to delete on send",
                fromJson: StorageJSON.encode([EmailAddressValue(name: "Alice Example", email: "alice@example.com")]),
                toJson: initialDraft.toJson,
                ccJson: "[]",
                bccJson: "[]",
                preview: "Hello Bob",
                size: 128,
                keywordsJson: StorageJSON.encode(["$seen": true, "$draft": true]),
                mailboxIdsJson: StorageJSON.encode(["mb-drafts": true]),
                bodyFetched: true
            )
            try draftEmail.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true)
            let projector = ThreadSummaryProjector()
            try projector.recompute(accountId: "acc-test", threadIds: [draftThreadId], in: db)
        }

        // Verify Drafts summary exists locally before send.
        let draftsSummaryBefore = try await db.reader.read { db in
            try ThreadMailboxSummaryRecord.fetchOne(
                db,
                sql: "SELECT * FROM thread_mailbox_summaries WHERE accountId = 'acc-test' AND mailboxId = 'mb-drafts' AND threadId = ?",
                arguments: [draftThreadId]
            )
        }
        #expect(draftsSummaryBefore != nil)

        // 2. Simulate caller with stale `serverEmailId == nil` AND even pre-calling `retireDraft`.
        await engine.draftSync.retireDraft(clientId: clientId)
        var staleCallerSnapshot = initialDraft
        staleCallerSnapshot.serverEmailId = nil
        staleCallerSnapshot.bodyMarkdown = "Hello Bob, final edited message."

        let result = try await engine.submissionManager.send(
            draft: staleCallerSnapshot,
            mode: .undoSend(holdForSeconds: 10),
            isOffline: false
        )
        guard case .submittedOnline(_, let sentEmailId) = result.state else {
            Issue.record("Expected online submission")
            return
        }
        #expect(sentEmailId != syncedServerDraftId)

        // 3. Remote server draft MUST have been destroyed by Email/set destroy.
        // Its removal is queued by the send and flushed behind it.
        for _ in 0..<200 where await backend.emails[syncedServerDraftId] != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let remoteDraftAfterSend = await backend.emails[syncedServerDraftId]
        #expect(remoteDraftAfterSend == nil, "Synced server draft must be destroyed remotely on send")

        // 4. Local `local_drafts`, `emails`, and Drafts `thread_mailbox_summaries` MUST all be gone.
        let (localDraftRow, localEmailRow, draftsSummaryAfter, sentEmailRow) = try await db.reader.read { db in
            let ld = try LocalDraftRecord.fetchOne(
                db,
                sql: "SELECT * FROM local_drafts WHERE accountId = 'acc-test' AND clientId = ?",
                arguments: [clientId]
            )
            let em = try EmailRecord.fetchOne(accountId: "acc-test", id: syncedServerDraftId, in: db)
            let summary = try ThreadMailboxSummaryRecord.fetchOne(
                db,
                sql: "SELECT * FROM thread_mailbox_summaries WHERE accountId = 'acc-test' AND mailboxId = 'mb-drafts' AND threadId = ?",
                arguments: [draftThreadId]
            )
            let sent = try EmailRecord.fetchOne(accountId: "acc-test", id: sentEmailId, in: db)
            return (ld, em, summary, sent)
        }
        #expect(localDraftRow == nil, "local_drafts row must be deleted after send")
        #expect(localEmailRow == nil, "Old draft EmailRecord must be deleted locally after send")
        #expect(draftsSummaryAfter == nil, "Old draft thread summary in Drafts mailbox must be removed after send")
        #expect(sentEmailRow != nil, "Sent email record must exist locally")
    }

    @Test("Offline send preserves DB local_drafts.serverEmailId in queued SubmitEmailPayload even when caller snapshot has nil serverEmailId")
    func offlineSendPreservesPersistedServerDraftId() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-1", name: "Alice Example", email: "alice@example.com"))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer {
            db.resume()
            try? db.close()
            Task { await backend.teardown() }
        }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        let clientId = "draft-offline-cleanup-1"
        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: clientId,
            serverEmailId: nil,
            identityId: "id-1",
            subject: "Offline send draft",
            toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
            ccJson: "[]",
            bccJson: "[]",
            bodyMarkdown: "Queued while offline.",
            updatedAt: now.timeIntervalSince1970
        )
        _ = try await engine.draftSync.saveLocalDraft(draft)
        let syncedServerDraftId = try #require(try await engine.draftSync.syncDraftNow(clientId: clientId))

        var staleSnapshot = draft
        staleSnapshot.serverEmailId = nil
        let res = try await engine.submissionManager.send(
            draft: staleSnapshot,
            mode: .undoSend(holdForSeconds: 10),
            isOffline: true
        )
        guard case .queuedOffline(let mutationId) = res.state else {
            Issue.record("Expected queuedOffline result")
            return
        }

        let payloadJson = try await db.reader.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT payloadJson FROM pending_mutations WHERE accountId = 'acc-test' AND id = ?",
                arguments: [mutationId]
            )
        }
        let decoded = try #require(payloadJson.flatMap { StorageJSON.decode(SubmitEmailPayload.self, from: $0) })
        #expect(decoded.previousDraftServerEmailId == syncedServerDraftId)
    }

    @Test("Replacing draft D1 with D2 immediately deletes D1 from local emails and recomputes thread summaries")
    func replacedDraftDeletesOldLocalEmailImmediately() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-1", name: "Alice", email: "alice@example.com"))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        let clientId = "draft-replace-local-1"
        var draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: clientId,
            identityId: "id-1",
            subject: "Re: Status",
            toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
            bodyMarkdown: "Half-finished v1",
            updatedAt: now.timeIntervalSince1970
        )
        _ = try await engine.draftSync.saveLocalDraft(draft)
        let d1Id = try #require(try await engine.draftSync.syncDraftNow(clientId: clientId))

        // Simulate SSE/delta sync caching server draft D1 into local `emails` + `thread_mailbox_summaries`.
        let projector = ThreadSummaryProjector()
        try await db.writer.write { db in
            let cachedD1 = EmailRecord(
                accountId: "acc-test",
                id: d1Id,
                threadId: "th-reply-1",
                receivedAt: now.timeIntervalSince1970,
                subject: "Re: Status",
                keywordsJson: StorageJSON.encode(["$draft": true, "$seen": true]),
                mailboxIdsJson: StorageJSON.encode(["mb-drafts": true])
            )
            try cachedD1.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true)
            try projector.recompute(accountId: "acc-test", threadIds: ["th-reply-1"], in: db)
        }

        // Second draft sync replaces D1 with D2 on the server AND must immediately remove D1 locally.
        draft.bodyMarkdown = "Updated v2"
        _ = try await engine.draftSync.saveLocalDraft(draft)
        let d2Id = try #require(try await engine.draftSync.syncDraftNow(clientId: clientId))
        #expect(d2Id != d1Id)

        let (d1Local, summaryExists) = try await db.reader.read { db -> (EmailRecord?, Bool) in
            let row = try EmailRecord.fetchOne(accountId: "acc-test", id: d1Id, in: db)
            let summary = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM thread_mailbox_summaries WHERE accountId = 'acc-test' AND threadId = 'th-reply-1' AND mailboxId = 'mb-drafts'"
            ) != nil
            return (row, summary)
        }
        #expect(d1Local == nil)
        #expect(summaryExists == false)
    }

    @Test("Mid-flight retired draft sync immediately destroys server draft and cleans local cache")
    func midFlightRetiredDraftImmediatelyDestroyed() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-1", name: "Alice", email: "alice@example.com"))

        // Delay the first Email/set (draft create) slightly so retirement lands mid-flight.
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/set", call.arguments["create"] != nil {
                try? await Task.sleep(for: .milliseconds(60))
            }
            return nil
        }

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        let clientId = "draft-midflight-retire-1"
        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: clientId,
            identityId: "id-1",
            subject: "Mid-flight test",
            toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
            bodyMarkdown: "Typing...",
            updatedAt: now.timeIntervalSince1970
        )
        _ = try await engine.draftSync.saveLocalDraft(draft)

        let syncTask = Task {
            try? await engine.draftSync.syncDraftNow(clientId: clientId)
        }
        try await Task.sleep(for: .milliseconds(15))
        await engine.draftSync.retireDraftAndAwaitInFlightSync(clientId: clientId)
        let returnedId = await syncTask.value
        #expect(returnedId == nil)

        // Server must have ZERO lingering drafts (destroyed immediately without waiting for outbox flush).
        let serverDrafts = await backend.emails.values.filter { $0.keywords?["$draft"] == true }
        #expect(serverDrafts.isEmpty)

        // Outbox should not even have a queued deletePermanently fallback because immediate destroy succeeded.
        let pendingDeletes = try await db.reader.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM pending_mutations WHERE accountId = 'acc-test' AND mutationType = ?",
                arguments: [MutationType.emailDestroy.rawValue]
            ) ?? 0
        }
        #expect(pendingDeletes == 0)
    }

    @Test("Offline outbox submit deletes previous server draft locally and clears needsReconcile draftSync rows")
    func offlineOutboxSubmitDeletesLocalDraftAndNeedsReconcileRows() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-1", name: "Alice", email: "alice@example.com"))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        let clientId = "draft-outbox-clean-1"
        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: clientId,
            identityId: "id-1",
            subject: "Re: Offline",
            toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
            bodyMarkdown: "Sent from outbox",
            updatedAt: now.timeIntervalSince1970
        )
        _ = try await engine.draftSync.saveLocalDraft(draft)
        let prevDraftId = try #require(try await engine.draftSync.syncDraftNow(clientId: clientId))

        // Cache prevDraftId locally in `emails` + insert a stale `needsReconcile` draftSync row.
        let projector = ThreadSummaryProjector()
        try await db.writer.write { db in
            let cachedDraft = EmailRecord(
                accountId: "acc-test",
                id: prevDraftId,
                threadId: "th-outbox-1",
                receivedAt: now.timeIntervalSince1970,
                subject: "Re: Offline",
                keywordsJson: StorageJSON.encode(["$draft": true, "$seen": true]),
                mailboxIdsJson: StorageJSON.encode(["mb-drafts": true])
            )
            try cachedDraft.upsert(in: db, preserveFetchedBody: false, syncMailboxIndex: true)
            try projector.recompute(accountId: "acc-test", threadIds: ["th-outbox-1"], in: db)

            let staleDraftSync = PendingMutationRecord(
                accountId: "acc-test",
                mutationType: MutationType.draftSync.rawValue,
                targetId: clientId,
                payloadJson: "{}",
                state: .needsReconcile,
                createdAt: now.timeIntervalSince1970,
                updatedAt: now.timeIntervalSince1970
            )
            try staleDraftSync.insert(db)
        }

        // Send offline (immediate) then flush outbox.
        _ = try await engine.submissionManager.send(
            draft: draft,
            mode: .immediate,
            isOffline: true
        )
        _ = try await engine.outbox.flush()

        let (remainingLocalDraftEmail, remainingDraftSyncMutations) = try await db.reader.read { db -> (EmailRecord?, Int) in
            let emailRow = try EmailRecord.fetchOne(accountId: "acc-test", id: prevDraftId, in: db)
            let mutCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM pending_mutations WHERE accountId = 'acc-test' AND mutationType = ? AND targetId = ?",
                arguments: [MutationType.draftSync.rawValue, clientId]
            ) ?? 0
            return (emailRow, mutCount)
        }
        #expect(remainingLocalDraftEmail == nil)
        #expect(remainingDraftSyncMutations == 0)
    }

    @Test("Rich HTML draft sends clean bodyHtml and plain text verbatim without Markdown compilation")
    func richHTMLDraftSendsCleanHTMLVerbatim() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putIdentity(Identity(id: "id-1", name: "Alice", email: "alice@example.com"))

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        let cleanRichHTML = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title></title></head><body><div>Hello <b>team</b></div><div><br></div><blockquote type="cite" id="qt"><p>Original HTML quote</p></blockquote></body></html>
        """
        let derivedPlainText = "Hello team\n\n> Original HTML quote"

        let draft = LocalDraftRecord(
            accountId: "acc-test",
            clientId: "draft-rich-html-1",
            identityId: "id-1",
            subject: "Re: Rich HTML",
            toJson: StorageJSON.encode([EmailAddressValue(name: "Bob", email: "bob@example.com")]),
            bodyMarkdown: derivedPlainText,
            bodyHtml: cleanRichHTML,
            updatedAt: now.timeIntervalSince1970
        )

        let result = try await engine.submissionManager.send(
            draft: draft,
            mode: .immediate,
            isOffline: false
        )
        guard case .submittedOnline(_, let sentEmailId) = result.state else {
            Issue.record("Expected submittedOnline result")
            return
        }

        // Verify the Email/set create payload sent to JMAP used cleanRichHTML verbatim (zero inline body styles).
        let serverEmail = try #require(await backend.emails[sentEmailId])
        #expect(serverEmail.bodyValues?["html"]?.value == cleanRichHTML)
        #expect(serverEmail.bodyValues?["text"]?.value == derivedPlainText)

        // Verify the optimistic local sent EmailRecord also persisted the exact clean HTML and plain text.
        let localSent = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: sentEmailId, in: db)
        }
        #expect(localSent?.htmlBody == cleanRichHTML)
        #expect(localSent?.textBody == derivedPlainText)
    }
}
