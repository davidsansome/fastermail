import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// A thread is shown, and acted on, from what is stored, so all of its emails should be.
@Suite("Thread completion")
struct ThreadCompletionTests {
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private static func email(_ id: String, daysAgo: Double, mailbox: String = "mb-archive") -> Email {
        Email(
            id: id,
            threadId: "th-1",
            mailboxIds: [mailbox: true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-daysAgo * 86_400),
            from: [EmailAddress(name: id, email: "\(id)@example.com")],
            subject: "Subject",
            preview: "Preview"
        )
    }

    private static let old = [email("em-old1", daysAgo: 400), email("em-old2", daysAgo: 399)]
    private static let reply = email("em-reply", daysAgo: 0, mailbox: "mb-inbox")

    private static func environment(lowPower: Bool) -> PrefetchEnvironmentSnapshot {
        PrefetchEnvironmentSnapshot(isLowPowerMode: lowPower, isConstrained: false, isExpensive: false)
    }

    private static func makeEngine(
        _ backend: MockJMAPBackend,
        db: AppGroupDatabase? = nil,
        lowPower: Bool = false
    ) async throws -> (SyncEngine, AppGroupDatabase) {
        await backend.seedDefaultMailboxes()
        let db = try db ?? AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: SyncEngineConfiguration(now: { now }))
        await engine.setPrefetchEnvironmentOverride(environment(lowPower: lowPower))
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return (engine, db)
    }

    /// An engine that has only the reply of a thread, as when it was opened from search.
    private static func makeIncompleteThread(_ backend: MockJMAPBackend) async throws -> (SyncEngine, AppGroupDatabase) {
        let (engine, db) = try await makeEngine(backend)
        for email in old + [reply] { await backend.putEmail(email) }
        try await engine.fetchEmailBodies(emailIds: [reply.id])
        await backend.clearRecordedRequests()
        return (engine, db)
    }

    private static func storedIds(_ db: AppGroupDatabase) async throws -> [String] {
        try await db.reader.read { try String.fetchAll($0, sql: "SELECT id FROM emails ORDER BY id") }
    }

    private static func threadGets(_ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.flatMap(\.methodCalls)
            .filter { $0.name == "Thread/get" && $0.arguments["ids"]?.arrayValue?.isEmpty == false }
            .count
    }

    /// Delivers `emails` to the server, as new mail or changes elsewhere, and syncs.
    private static func deliver(_ emails: [Email], on backend: MockJMAPBackend, engine: SyncEngine) async throws {
        for email in emails { await backend.putEmail(email) }
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e1", newState: "e2",
                hasMoreChanges: false, created: emails.map(\.id), updated: [], destroyed: []
            )
        )
        await backend.scriptChanges(
            method: "Thread/changes",
            sinceState: "t1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "t1", newState: "t2",
                hasMoreChanges: false, created: [], updated: ["th-1"], destroyed: []
            )
        )
        _ = try await engine.syncNow()
        await engine.waitForOlderMail()
    }

    @Test("A new reply to an old thread brings the rest of the thread after sync")
    func replyToOldThread() async throws {
        let backend = MockJMAPBackend()
        for email in Self.old { await backend.putEmail(email) }
        let (engine, db) = try await Self.makeEngine(backend)
        #expect(try await Self.storedIds(db).isEmpty)

        try await Self.deliver([Self.reply], on: backend, engine: engine)

        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2", "em-reply"])
        let archive = try ThreadSummaryProjector().fetchThreadPage(accountId: "acc-test", mailboxId: "mb-archive", from: db.reader).items
        #expect(archive.first?.messageCount == 2)
        #expect(archive.first?.parsedParticipants.map(\.email) == ["em-old1@example.com", "em-old2@example.com"])
    }

    @Test("A thread already complete is checked again when it changes on the server")
    func changedThreadIsCheckedAgain() async throws {
        let backend = MockJMAPBackend()
        await backend.putEmail(Self.reply)
        let (engine, db) = try await Self.makeEngine(backend)

        // Imported mail: too old to be stored for its own sake.
        try await Self.deliver(Self.old, on: backend, engine: engine)

        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2", "em-reply"])
    }

    @Test("Opening an incomplete thread completes it, and opening it again makes no request")
    func openingCompletes() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeIncompleteThread(backend)

        try await engine.completeThread(threadId: "th-1")
        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2", "em-reply"])

        await backend.clearRecordedRequests()
        try await engine.completeThread(threadId: "th-1")
        #expect(await backend.recordedRequests.isEmpty)
    }

    @Test("Nothing is marked complete without a Thread state")
    func noMarkerWithoutThreadState() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeIncompleteThread(backend)
        try await db.writer.write { try $0.execute(sql: "DELETE FROM sync_states WHERE dataType = 'Thread'") }

        try await engine.completeThread(threadId: "th-1")

        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2", "em-reply"])
        let rows = try await db.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM thread_completeness") }
        #expect(rows == 0)
    }

    @Test("A sync that touches no thread sweeps nothing")
    func quietSyncDoesNotSweep() async throws {
        let backend = MockJMAPBackend()
        await backend.putEmail(Self.reply)
        let (engine, db) = try await Self.makeEngine(backend)
        // Stored since the sweep, by something that queues nothing.
        for email in Self.old { await backend.putEmail(email) }
        try await db.writer.write { try $0.execute(sql: "DELETE FROM thread_completeness") }
        await backend.clearRecordedRequests()

        _ = try await engine.syncNow()
        await engine.waitForOlderMail()

        #expect(await Self.threadGets(backend) == 0)
    }

    @Test("A sweep put off by Low Power Mode resumes after a restart")
    func sweepSurvivesRestart() async throws {
        let backend = MockJMAPBackend()
        await backend.putEmail(Self.reply)
        for email in Self.old { await backend.putEmail(email) }
        let (engine, db) = try await Self.makeEngine(backend, lowPower: true)
        #expect(try await Self.storedIds(db) == ["em-reply"])
        #expect(await Self.threadGets(backend) == 0)
        await engine.stopListening()

        let (restarted, _) = try await Self.makeEngine(backend, db: db)
        await restarted.waitForOlderMail()

        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2", "em-reply"])
    }

    @Test("Opening a remote search result marks its thread complete")
    func searchResultIsComplete() async throws {
        let backend = MockJMAPBackend()
        let (engine, _) = try await Self.makeEngine(backend)
        for email in Self.old { await backend.putEmail(email) }

        try await engine.fetchAndCacheThread(threadId: "th-1")
        await backend.clearRecordedRequests()
        try await engine.completeThread(threadId: "th-1")

        #expect(await backend.recordedRequests.isEmpty)
    }

    @Test("An old email moved to the Inbox elsewhere brings its thread, without a Thread change")
    func movedOldEmailBringsItsThread() async throws {
        let backend = MockJMAPBackend()
        for email in Self.old { await backend.putEmail(email) }
        // Low Power Mode holds back the sweep, not this.
        let (engine, db) = try await Self.makeEngine(backend, lowPower: true)
        #expect(try await Self.storedIds(db).isEmpty)

        await backend.putEmail(Self.email("em-old1", daysAgo: 400, mailbox: "mb-inbox"))
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e1", newState: "e2",
                hasMoreChanges: false, created: [], updated: ["em-old1"], destroyed: []
            )
        )
        _ = try await engine.syncNow()
        await engine.waitForOlderMail()

        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2"])
    }

    @Test("Loading older mail completes the threads it brings")
    func olderMailPageIsCompleted() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeEngine(backend)
        for email in Self.old { await backend.putEmail(email) }

        _ = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 1)
        await engine.waitForOlderMail()

        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2"])
    }

    @Test("A sync still running when downloads are stopped starts none, and the next one does")
    func stoppedDownloadsStayQueued() async throws {
        let backend = MockJMAPBackend()
        for email in Self.old { await backend.putEmail(email) }
        let (engine, db) = try await Self.makeEngine(backend)
        await backend.setCustomMethodHandler { call, _ in
            // As a silent push does before suspending the database.
            if call.name == "Thread/changes" { await engine.stopBackgroundFetches() }
            return nil
        }

        try await Self.deliver([Self.reply], on: backend, engine: engine)
        #expect(try await Self.storedIds(db) == ["em-reply"])

        await backend.setCustomMethodHandler(nil)
        _ = try await engine.syncNow()
        await engine.waitForOlderMail()
        #expect(try await Self.storedIds(db) == ["em-old1", "em-old2", "em-reply"])
    }

    @Test("An email destroyed while the thread is being completed does not come back")
    func destroyedDuringCompletion() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeIncompleteThread(backend)
        let held = Mutex(false)
        await backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/get",
                  call.arguments["ids"]?.arrayValue?.contains(.string("em-old1")) == true,
                  held.withLock({ done in defer { done = true }; return !done })
            else { return nil }
            let state = await backend.emailState
            let old = await backend.emails
            await backend.destroyEmail("em-old1")
            await backend.setEmailState("e2")
            await backend.scriptChanges(
                method: "Email/changes",
                sinceState: "e1",
                response: ChangesResponse(
                    accountId: "acc-test", oldState: "e1", newState: "e2",
                    hasMoreChanges: false, created: [], updated: [], destroyed: ["em-old1"]
                )
            )
            _ = try await engine.syncNow()
            // Answer with the data from before the destroy.
            return InvocationResponse(
                name: "Email/get",
                arguments: [
                    "accountId": .string("acc-test"),
                    "state": .string(state),
                    "list": try JSONValue.from(["em-old1", "em-old2"].compactMap { old[$0] }),
                    "notFound": .array([]),
                ],
                callId: call.callId
            )
        }

        try await engine.completeThread(threadId: "th-1")
        await engine.waitForOlderMail()

        #expect(try await Self.storedIds(db) == ["em-old2", "em-reply"])
    }

    @Test("An email whose permanent deletion is still queued does not come back")
    func queuedDestroyStays() async throws {
        let backend = MockJMAPBackend()
        let (engine, db) = try await Self.makeIncompleteThread(backend)
        // Only mail in Trash or Spam (or a draft) is deleted permanently.
        await backend.putEmail(Self.email("em-old1", daysAgo: 400, mailbox: "mb-trash"))
        _ = try await engine.outbox.deletePermanently(emailIds: ["em-old1"], from: .trashAndSpam)

        try await engine.completeThread(threadId: "th-1")

        #expect(try await Self.storedIds(db) == ["em-old2", "em-reply"])
    }
}
