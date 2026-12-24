import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Delta Sync & 90-Day Bootstrap")
struct DeltaSyncAndBootstrapTests {
    @Test("90-day rolling bootstrap syncs in-window emails and excludes older mail")
    func ninetyDayBootstrap() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let recentEmail = Email(
            id: "em-recent",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-10 * 86_400),
            from: [EmailAddress(name: "Alice", email: "alice@example.com")],
            subject: "Recent update",
            preview: "Hello recent"
        )
        let oldEmail = Email(
            id: "em-old",
            threadId: "th-2",
            mailboxIds: ["mb-archive": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-120 * 86_400),
            from: [EmailAddress(name: "Bob", email: "bob@example.com")],
            subject: "Ancient history",
            preview: "Too old for eager sync"
        )
        await backend.putEmail(recentEmail)
        await backend.putEmail(oldEmail)

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)

        let bootstrap = try await engine.bootstrap()
        await engine.waitForOlderMail()
        #expect(bootstrap?.emailCount == 1)
        #expect(bootstrap?.mailboxCount == 8)
        #expect(bootstrap?.identityCount == 1)

        let storedIds = try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM emails ORDER BY id")
        }
        #expect(storedIds == ["em-recent"])

        // Thread summary projected for Inbox + Smart Unread
        let inboxPage = try ThreadSummaryProjector().fetchThreadPage(
            accountId: "acc-test",
            mailboxId: "mb-inbox",
            from: db.reader
        )
        #expect(inboxPage.items.count == 1)
        #expect(inboxPage.items.first?.threadId == "th-1")
        #expect(inboxPage.items.first?.isUnread == true)

        // On-demand pagination fetches the older email outside the 90-day window.
        let older = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 25)
        #expect(older.fetchedCount == 1)
        #expect(older.hasMore == false)

        let allIds = try await db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM emails ORDER BY id")
        }
        #expect(allIds == ["em-old", "em-recent"])
    }

    @Test("hasMoreChanges delta loop iterates all pages and applies out-of-window policy")
    func hasMoreChangesAndOutOfWindowPolicy() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let inWindowEmail = Email(
            id: "em-in-1",
            threadId: "th-in-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-5 * 86_400),
            subject: "In window"
        )
        let cachedOldEmail = Email(
            id: "em-old-cached",
            threadId: "th-old-cached",
            mailboxIds: ["mb-archive": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-150 * 86_400),
            subject: "Old but cached"
        )
        let uncachedOldEmail = Email(
            id: "em-old-uncached",
            threadId: "th-old-uncached",
            mailboxIds: ["mb-archive": true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-160 * 86_400),
            subject: "Old and uncached"
        )

        await backend.putEmail(inWindowEmail)
        await backend.putEmail(cachedOldEmail)
        await backend.putEmail(uncachedOldEmail)

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Cache `em-old-cached` via on-demand pagination (or direct cache simulation).
        _ = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 1)
        // Ensure specifically `em-old-cached` is cached and `em-old-uncached` is NOT cached.
        try await db.writer.write { db in
            _ = try EmailRecord.deleteEmails(accountId: "acc-test", ids: ["em-old-uncached"], in: db)
            try SyncRecordMapper.emailRecord(from: cachedOldEmail, accountId: "acc-test")
                .upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
        }

        // Now simulate server changes across TWO hasMoreChanges pages:
        // Page 1 (e1 -> e2, hasMoreChanges: true): creates em-in-2, updates em-old-cached (mark seen) & em-old-uncached (should be ignored!)
        // Page 2 (e2 -> e3, hasMoreChanges: false): creates em-in-3
        let newEmail2 = Email(
            id: "em-in-2",
            threadId: "th-in-2",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-1 * 86_400),
            subject: "Page 1 new"
        )
        let newEmail3 = Email(
            id: "em-in-3",
            threadId: "th-in-3",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-60),
            subject: "Page 2 new"
        )
        let updatedCachedOld = Email(
            id: "em-old-cached",
            threadId: "th-old-cached",
            mailboxIds: ["mb-archive": true],
            keywords: ["$seen": true, "$flagged": true],
            receivedAt: now.addingTimeInterval(-150 * 86_400),
            subject: "Old but cached"
        )
        await backend.putEmail(newEmail2)
        await backend.putEmail(newEmail3)
        await backend.putEmail(updatedCachedOld)
        await backend.setEmailState("e3")

        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e1",
                newState: "e2",
                hasMoreChanges: true,
                created: ["em-in-2"],
                updated: ["em-old-cached", "em-old-uncached"],
                destroyed: []
            )
        )
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e2",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e2",
                newState: "e3",
                hasMoreChanges: false,
                created: ["em-in-3"],
                updated: [],
                destroyed: []
            )
        )

        let delta = try await engine.syncNow()
        #expect(delta.emailsCreatedOrUpdated == 3) // em-in-2, em-old-cached, em-in-3
        #expect(delta.outOfWindowUpdatesIgnored == 1) // em-old-uncached

        let finalEmails = try await db.reader.read { db in
            try EmailRecord.fetchAll(db, sql: "SELECT * FROM emails ORDER BY id")
        }
        let ids = finalEmails.map(\.id)
        #expect(ids == ["em-in-1", "em-in-2", "em-in-3", "em-old-cached"])
        #expect(!ids.contains("em-old-uncached"))

        let cachedOldRow = finalEmails.first { $0.id == "em-old-cached" }
        #expect(cachedOldRow?.isUnread == false)
        #expect(cachedOldRow?.isPinned == true)

        let emailSyncState = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT stateToken FROM sync_states WHERE accountId = ? AND dataType = 'Email'", arguments: ["acc-test"])
        }
        #expect(emailSyncState == "e3")
    }

    @Test("cannotCalculateChanges reconciles 90-day window without discarding local_drafts or pending_mutations")
    func cannotCalculateChangesPreservesDraftsAndOutbox() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Email(
            id: "em-1",
            threadId: "th-1",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-3600),
            subject: "Keep me"
        ))

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        // Retries and uploads wait in real time, however long this takes.
        let config = SyncEngineConfiguration(
            draftRemoteSyncIdleDelay: 5000, outboxBaseRetryDelay: 5000, outboxMaxRetryDelay: 5000, now: { now }
        )
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Create a local draft AND a queued offline mutation (mark em-1 read).
        _ = try await engine.draftSync.saveLocalDraft(
            LocalDraftRecord(accountId: "acc-test", clientId: "draft-keep", subject: "Unsent work", bodyMarkdown: "Important")
        )
        _ = try await engine.outbox.markRead(emailIds: ["em-1"], isRead: true)

        // Add another email on server and trigger cannotCalculateChanges on Email/changes.
        await backend.putEmail(Email(
            id: "em-2",
            threadId: "th-2",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-1800),
            subject: "Server added"
        ))
        await backend.setEmailState("e99")
        await backend.setCannotCalculateChanges(["Email/changes"])

        // Run delta sync directly (without flushing outbox first) so pending mutation stays queued during reconcile.
        let result = try await engine.deltaSync.performDeltaSync()
        #expect(result.recalculatedTypes.contains(.email))

        let (draftCount, pendingCount, em1, em2) = try await db.reader.read { db in
            let drafts = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_drafts") ?? 0
            let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state = 'queued'") ?? 0
            let e1 = try EmailRecord.fetchOne(accountId: "acc-test", id: "em-1", in: db)
            let e2 = try EmailRecord.fetchOne(accountId: "acc-test", id: "em-2", in: db)
            return (drafts, pending, e1, e2)
        }
        #expect(draftCount == 1)
        // The mark-read and the draft's upload.
        #expect(pendingCount == 2)
        // Rebase kept em-1 marked read even though server returned it unread!
        #expect(em1?.isUnread == false)
        #expect(em2 != nil)
    }

    @Test("Scheduled submission transitioning to final enqueues move out of scheduled into sent and clears $draft")
    func scheduledSubmissionFinalizedMovesToSent() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setContactsSupported(false)

        let scheduledEmail = Email(
            id: "em-sched",
            threadId: "th-sched",
            mailboxIds: ["mb-scheduled": true],
            keywords: ["$seen": true, "$draft": true],
            receivedAt: now.addingTimeInterval(-300),
            subject: "Scheduled email"
        )
        let pendingSub = EmailSubmission(
            id: "sub-sched",
            identityId: "id-1",
            emailId: "em-sched",
            threadId: "th-sched",
            sendAt: now.addingTimeInterval(3600),
            undoStatus: .pending
        )
        await backend.putEmail(scheduledEmail)
        await backend.putSubmission(pendingSub)

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let config = SyncEngineConfiguration(now: { now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: config)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Server transitions submission to `final`
        let finalSub = EmailSubmission(
            id: "sub-sched",
            identityId: "id-1",
            emailId: "em-sched",
            threadId: "th-sched",
            sendAt: now,
            undoStatus: .final
        )
        await backend.putSubmission(finalSub)
        await backend.setSubmissionState("s2")
        await backend.scriptChanges(
            method: "EmailSubmission/changes",
            sinceState: "s1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "s1",
                newState: "s2",
                hasMoreChanges: false,
                created: [],
                updated: ["sub-sched"],
                destroyed: []
            )
        )

        let delta = try await engine.syncNow()
        #expect(delta.scheduledSubmissionsFinalized == 1)
        #expect(delta.contactsSupported == false)

        // Verify local email moved out of scheduled, into sent, and $draft cleared!
        let localEmail = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-sched", in: db)
        }
        #expect(localEmail?.parsedMailboxIds == ["mb-sent"])
        #expect(localEmail?.parsedKeywords[EmailKeyword.draft] != true)

        // And server email was updated via flushed outbox patch!
        let serverEmail = await backend.emails["em-sched"]
        #expect(serverEmail?.mailboxIds?["mb-scheduled"] != true)
        #expect(serverEmail?.mailboxIds?["mb-sent"] == true)
        #expect(serverEmail?.keywords?[EmailKeyword.draft] != true)
    }

    @Test("Pending submissions the server no longer has are removed by sync", arguments: [
        "omittedFromChanges", "updatedButNotFound", "fullRefetch",
    ])
    func staleSubmissionRemoved(scenario: String) async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setContactsSupported(false)
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(
            accountId: "acc-test", client: client, database: db,
            configuration: SyncEngineConfiguration(now: { now })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Overdue and gone from the server, overdue but still on the server, and not due yet.
        func submission(_ id: String, sendAt: Date) -> EmailSubmission {
            EmailSubmission(id: id, identityId: "id-1", emailId: "em-\(id)", threadId: "th", sendAt: sendAt, undoStatus: .pending)
        }
        let stale = submission("sub-stale", sendAt: now.addingTimeInterval(-86_400))
        let late = submission("sub-late", sendAt: now.addingTimeInterval(-5))
        let future = submission("sub-future", sendAt: now.addingTimeInterval(3600))
        await backend.putSubmission(late)
        await backend.putSubmission(future)
        try await db.writer.write { db in
            for sub in [stale, late, future] {
                try SyncRecordMapper.submissionRecord(from: sub, accountId: "acc-test", now: now).save(db)
            }
            if scenario == "fullRefetch" {
                try db.execute(sql: "DELETE FROM sync_states WHERE dataType = 'EmailSubmission'")
            }
        }
        await backend.setSubmissionState("s2")
        await backend.scriptChanges(
            method: "EmailSubmission/changes",
            sinceState: "s1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "s1", newState: "s2", hasMoreChanges: false,
                created: [], updated: scenario == "updatedButNotFound" ? ["sub-stale"] : [], destroyed: []
            )
        )

        _ = try await engine.syncNow()

        let remaining = try await db.reader.read {
            try String.fetchAll($0, sql: "SELECT id FROM email_submissions WHERE undoStatus = 'pending' ORDER BY id")
        }
        #expect(remaining == ["sub-future", "sub-late"])
        let token = try await db.reader.read {
            try String.fetchOne($0, sql: "SELECT stateToken FROM sync_states WHERE dataType = 'EmailSubmission'")
        }
        #expect(token == "s2")
    }

    @Test("Overdue submission found final leaves an email the user has since trashed in Trash")
    func lateFinalSubmissionLeavesTrashedEmail() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setContactsSupported(false)
        await backend.putEmail(Email(
            id: "em-1", threadId: "th-1", mailboxIds: ["mb-trash": true], keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-300), subject: "Trashed"
        ))
        func submission(_ status: UndoStatus) -> EmailSubmission {
            EmailSubmission(
                id: "sub-1", identityId: "id-1", emailId: "em-1", threadId: "th-1",
                sendAt: now.addingTimeInterval(-200), undoStatus: status
            )
        }
        await backend.putSubmission(submission(.pending))
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(
            accountId: "acc-test", client: client, database: db,
            configuration: SyncEngineConfiguration(now: { now })
        )
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        await backend.putSubmission(submission(.final))

        _ = try await engine.syncNow()

        let status = try await db.reader.read {
            try String.fetchOne($0, sql: "SELECT undoStatus FROM email_submissions WHERE id = 'sub-1'")
        }
        #expect(status == "final")
        #expect(await backend.emails["em-1"]?.mailboxIds == ["mb-trash": true])
    }

    @Test("On-demand attachment download caches blobs in AttachmentDiskCache")
    func attachmentDownloadCachesToDisk() async throws {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let payload = Data("PDF-BYTES-12345".utf8)
        await backend.putBlob("blob-pdf-1", data: payload)

        let db = try AppGroupDatabase.openInMemory()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-att-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = try AttachmentDiskCache(rootDirectory: tempDir)

        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, attachmentCache: cache)
        let url1 = try await engine.downloadAttachment(blobId: "blob-pdf-1", filename: "report.pdf", contentType: "application/pdf")
        #expect(try Data(contentsOf: url1) == payload)
        #expect(cache.contains(blobId: "blob-pdf-1"))

        // Second call hits disk cache directly without needing the blob on the server.
        await backend.putBlob("blob-pdf-1", data: Data())
        let url2 = try await engine.downloadAttachment(blobId: "blob-pdf-1", filename: "report.pdf", contentType: "application/pdf")
        #expect(url2 == url1)
        #expect(try Data(contentsOf: url2) == payload)
    }

    @Test("DeltaSyncCoordinator chunks Email/get to session.maxObjectsInGet and captures pre-query Email state during bootstrap")
    func deltaSyncChunkingAndPreQueryStateCapture() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxObjectsInGet(2) // Tight cap to force chunking!

        for i in 1...5 {
            await backend.putEmail(Email(
                id: "em-\(i)",
                threadId: "th-\(i)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: now.addingTimeInterval(TimeInterval(-i * 60)),
                subject: "Chunk \(i)"
            ))
        }

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await backend.clearRecordedRequests()
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Verify pre-query `Email/get ids: []` occurred BEFORE `Email/query`!
        let methodSequence = await backend.recordedRequests.flatMap(\.methodCalls)
        let firstEmptyGetIdx = methodSequence.firstIndex {
            $0.name == "Email/get" && ($0.arguments["ids"]?.arrayValue?.isEmpty == true)
        }
        let firstQueryIdx = methodSequence.firstIndex { $0.name == "Email/query" }
        #expect(firstEmptyGetIdx != nil)
        #expect(firstQueryIdx != nil)
        if let getIdx = firstEmptyGetIdx, let qIdx = firstQueryIdx {
            #expect(getIdx < qIdx, "Email state MUST be captured via Email/get ids:[] BEFORE Email/query")
        }

        // Now script 5 created emails in a single Email/changes response and verify delta sync chunks Email/get to <= 2 IDs per call!
        for i in 6...10 {
            await backend.putEmail(Email(
                id: "em-\(i)",
                threadId: "th-\(i)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: now.addingTimeInterval(TimeInterval(-i * 10)),
                subject: "Delta chunk \(i)"
            ))
        }
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e1",
                newState: "e2",
                hasMoreChanges: false,
                created: ["em-6", "em-7", "em-8", "em-9", "em-10"],
                updated: [],
                destroyed: []
            )
        )
        await backend.clearRecordedRequests()
        let delta = try await engine.syncNow()
        #expect(delta.emailsCreatedOrUpdated == 5)

        // Body backfill also uses Email/get and may already have started.
        let emailGetCalls = await backend.recordedRequests.flatMap(\.methodCalls).filter {
            // Those naming their ids: the ones referring to `Email/changes` are limited by the server.
            $0.name == "Email/get" && $0.arguments["fetchHTMLBodyValues"] == nil && $0.arguments["#ids"] == nil
        }
        #expect(emailGetCalls.count == 3, "5 IDs with maxObjectsInGet=2 must chunk into 3 Email/get calls (2, 2, 1)")
        for call in emailGetCalls {
            let count = call.arguments["ids"]?.arrayValue?.count ?? 0
            #expect(count <= 2)
        }
    }

    @Test("Concurrent SyncEngine.syncNow callers await in-flight sync completion instead of returning an empty result")
    func concurrentSyncNowAwaitsCompletion() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()

        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }

        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // Add a new email and add slight latency on Email/changes so two concurrent syncNow() calls overlap!
        await backend.putEmail(Email(
            id: "em-concurrent",
            threadId: "th-concurrent",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: now,
            subject: "Concurrent sync"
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
                created: ["em-concurrent"],
                updated: [],
                destroyed: []
            )
        )
        await backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/changes" {
                try? await Task.sleep(for: .milliseconds(40))
            }
            return nil
        }

        async let first = engine.syncNow()
        try await Task.sleep(for: .milliseconds(10))
        async let second = engine.syncNow()

        let (r1, r2) = try await (first, second)
        // Both callers waited for actual completion (the email is guaranteed to be cached in SQLite when both return!).
        let cached = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-concurrent", in: db)
        }
        #expect(cached != nil)
        #expect(r1.emailsCreatedOrUpdated == 1 || r2.emailsCreatedOrUpdated == 1)
    }

    @Test("SyncRecordMapper and bootstrap/delta sync preserve local sidebarVisibility preference")
    func syncPreservesLocalSidebarVisibility() async throws {
        // 1. Direct mapper check: new mailbox defaults to .alwaysShow; existing preference is preserved.
        let remote = Mailbox(
            id: "mb-projects",
            name: "Projects",
            parentId: nil,
            role: nil,
            sortOrder: 10,
            totalEmails: 12,
            unreadEmails: 0,
            totalThreads: 8,
            unreadThreads: 0,
            isSubscribed: false
        )
        let fresh = SyncRecordMapper.mailboxRecord(from: remote, accountId: "acc-test", existing: nil)
        #expect(fresh.sidebarVisibility == .alwaysShow)

        var existing = fresh
        existing.sidebarVisibility = .hideIfNoUnread
        existing.localColor = "teal"

        let updatedRemote = Mailbox(
            id: "mb-projects",
            name: "Projects Renamed",
            parentId: nil,
            role: nil,
            sortOrder: 12,
            totalEmails: 15,
            unreadEmails: 2,
            totalThreads: 10,
            unreadThreads: 2,
            isSubscribed: false
        )
        let merged = SyncRecordMapper.mailboxRecord(from: updatedRemote, accountId: "acc-test", existing: existing)
        #expect(merged.name == "Projects Renamed")
        #expect(merged.sidebarVisibility == .hideIfNoUnread)
        #expect(merged.localColor == "teal")

        // 2. End-to-end bootstrap re-sync preserves locally set sidebarVisibility in SQLite.
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putMailbox(remote)

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db)

        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        try await db.writer.write { db in
            try MailboxRecord.updateSidebarVisibility(
                .alwaysHide,
                accountId: "acc-test",
                mailboxId: "mb-projects",
                in: db
            )
        }

        // Re-sync with updated server metadata via cannotCalculateChanges reconciliation
        // must update server fields without clobbering local sidebarVisibility.
        await backend.putMailbox(updatedRemote)
        await backend.setCannotCalculateChanges(["Mailbox/changes"])
        _ = try await engine.syncNow()

        let persisted = try await db.reader.read { db in
            try MailboxRecord.fetchOne(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = 'acc-test' AND id = 'mb-projects'"
            )
        }
        #expect(persisted?.name == "Projects Renamed")
        #expect(persisted?.sidebarVisibility == SidebarVisibility.alwaysHide)
    }

    @Test("DeltaSyncCoordinator emits chunked SyncProgress for >= 10 changes and stays indeterminate for < 10")
    func deltaSyncChunkProgressEmission() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setEmailState("e1")

        let db = try AppGroupDatabase.openInMemory()
        defer { try? db.close() }
        let client = await backend.makeClient()
        defer { Task { await backend.teardown() } }
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()

        // 1. Small sync (3 emails < 10) -> no determinate SyncProgress emitted.
        let smallIds = (1...3).map { "em-small-\($0)" }
        for (i, id) in smallIds.enumerated() {
            await backend.putEmail(Email(
                id: id,
                threadId: "th-small-\(i)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: now.addingTimeInterval(TimeInterval(-i)),
                subject: "Small \(i)"
            ))
        }
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e1",
                newState: "e2",
                hasMoreChanges: false,
                created: smallIds,
                updated: [],
                destroyed: []
            )
        )

        let smallEvents = Mutex<[SyncProgress?]>([])
        _ = try await engine.syncNow { progress in
            smallEvents.withLock { $0.append(progress) }
        }
        #expect(smallEvents.withLock { $0 }.isEmpty)

        // 2. Large sync (65 emails >= 10) -> chunks into 50 + 15 and emits 0/65, 50/65, 65/65.
        let largeIds = (1...65).map { String(format: "em-large-%02d", $0) }
        for (i, id) in largeIds.enumerated() {
            await backend.putEmail(Email(
                id: id,
                threadId: "th-large-\(i)",
                mailboxIds: ["mb-inbox": true],
                keywords: [:],
                receivedAt: now.addingTimeInterval(TimeInterval(-i)),
                subject: "Large \(i)"
            ))
        }
        await backend.setEmailState("e3")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e2",
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: "e2",
                newState: "e3",
                hasMoreChanges: false,
                created: largeIds,
                updated: [],
                destroyed: []
            )
        )

        let stream = await engine.statusUpdates()
        let collectedStatuses = Mutex<[SyncStatus]>([])
        let consumerTask = Task {
            var sawSyncing = false
            for await status in stream {
                collectedStatuses.withLock { $0.append(status) }
                if status.isSyncing {
                    sawSyncing = true
                } else if sawSyncing && status == .idle {
                    break
                }
            }
        }

        let largeEvents = Mutex<[SyncProgress?]>([])
        _ = try await engine.syncNow { progress in
            largeEvents.withLock { $0.append(progress) }
        }
        await consumerTask.value

        let captured = largeEvents.withLock { $0 }
        #expect(captured == [
            SyncProgress(completed: 0, total: 65, hasMore: false),
            SyncProgress(completed: 50, total: 65, hasMore: false),
            SyncProgress(completed: 65, total: 65, hasMore: false),
            nil,
        ])

        // Initial subscribe yields current `.idle`, and final engine status + stream emission MUST be `.idle`.
        let finalStatus = await engine.status
        #expect(finalStatus == .idle)
        let emittedStatuses = collectedStatuses.withLock { $0 }
        #expect(emittedStatuses.first == .idle)
        #expect(emittedStatuses.last == .idle)
        #expect(emittedStatuses == [
            .idle,
            .syncing(nil),
            .syncing(SyncProgress(completed: 0, total: 65, hasMore: false)),
            .syncing(SyncProgress(completed: 50, total: 65, hasMore: false)),
            .syncing(SyncProgress(completed: 65, total: 65, hasMore: false)),
            .syncing(nil),
            .idle,
        ])
    }
}
