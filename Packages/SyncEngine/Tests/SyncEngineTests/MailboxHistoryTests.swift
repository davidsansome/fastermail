import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// "Load older" pages each mailbox back without gaps, whatever older mail is stored already.
@Suite("Mailbox history")
struct MailboxHistoryTests {
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)
    private static let cutoff = now.timeIntervalSince1970 - 90 * 86_400

    private static func email(_ id: String, daysAgo: Double, mailbox: String = "mb-archive", thread: String? = nil) -> Email {
        Email(
            id: id,
            threadId: thread ?? "th-\(id)",
            mailboxIds: [mailbox: true],
            keywords: ["$seen": true],
            receivedAt: now.addingTimeInterval(-daysAgo * 86_400),
            subject: "Subject \(id)"
        )
    }

    private static func makeEngine(
        _ backend: MockJMAPBackend,
        db: AppGroupDatabase,
        cap: Int = 1000
    ) async -> SyncEngine {
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: db,
            configuration: SyncEngineConfiguration(maxOlderEagerEmails: cap, now: { now })
        )
        await engine.setPrefetchEnvironmentOverride(
            PrefetchEnvironmentSnapshot(isLowPowerMode: true, isConstrained: false, isExpensive: false)
        )
        return engine
    }

    private static func bootstrapped(
        _ emails: [Email],
        cap: Int = 1000
    ) async throws -> (MockJMAPBackend, SyncEngine, AppGroupDatabase) {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        for email in emails { await backend.putEmail(email) }
        let db = try AppGroupDatabase.openInMemory()
        let engine = await makeEngine(backend, db: db, cap: cap)
        _ = try await engine.bootstrap()
        await engine.waitForOlderMail()
        return (backend, engine, db)
    }

    /// Stores an email on its own, as a search result or a completed thread does.
    private static func store(_ email: Email, in db: AppGroupDatabase) async throws {
        _ = try await db.writer.write {
            try SyncRecordMapper.emailRecord(from: email, accountId: "acc-test")
                .upsert(in: $0, preserveFetchedBody: true, syncMailboxIndex: true)
        }
    }

    private static func change(_ emails: [Email], on backend: MockJMAPBackend, engine: SyncEngine) async throws {
        for email in emails { await backend.putEmail(email) }
        await backend.setEmailState("e2")
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: "e1",
            response: ChangesResponse(
                accountId: "acc-test", oldState: "e1", newState: "e2",
                hasMoreChanges: false, created: [], updated: emails.map(\.id), destroyed: []
            )
        )
        _ = try await engine.syncNow()
    }

    private static func storedIds(_ db: AppGroupDatabase) async throws -> Set<String> {
        try await db.reader.read { try Set(String.fetchAll($0, sql: "SELECT id FROM emails")) }
    }

    private static func backTo(_ db: AppGroupDatabase, mailbox: String = "mb-archive") async throws -> MailboxHistory.Reach? {
        try await db.reader.read { try MailboxHistory.reach(accountId: "acc-test", mailboxId: mailbox, in: $0) }
    }

    /// Loads until the server has no more, returning the number of pages.
    @discardableResult
    private static func loadAll(_ engine: SyncEngine, limit: Int) async throws -> Int {
        for page in 1...20 {
            if try await !engine.loadOlderMail(inMailbox: "mb-archive", limit: limit).hasMore { return page }
        }
        Issue.record("Paging did not end")
        return 0
    }

    @Test("An isolated old email doesn't cause the mail before it to be skipped")
    func isolatedOldEmail() async throws {
        let emails = [100, 200, 300, 400].map { Self.email("em-\($0)", daysAgo: Double($0)) }
        let (backend, engine, db) = try await Self.bootstrapped(emails)
        try await Self.store(emails[3], in: db)

        _ = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 2)

        #expect(try await Self.storedIds(db) == ["em-100", "em-200", "em-400"])
        #expect(try await Self.backTo(db) == .since(emails[1].receivedAt!.timeIntervalSince1970))
        await backend.teardown()
    }

    @Test("Pages ending within or filled by one timestamp lose nothing", arguments: [1, 2, 3])
    func equalTimestamps(limit: Int) async throws {
        let emails = [Self.email("em-0", daysAgo: 100)]
            + (1...7).map { Self.email("em-\($0)", daysAgo: 200) }
            + [Self.email("em-8", daysAgo: 300)]
        let (backend, engine, db) = try await Self.bootstrapped(emails)

        try await Self.loadAll(engine, limit: limit)

        #expect(try await Self.storedIds(db) == Set(emails.map(\.id)))
        await backend.teardown()
    }

    @Test("Paging continues when the last email loaded has left the mailbox")
    func anchorGone() async throws {
        let emails = (1...6).map { Self.email("em-\($0)", daysAgo: 200) }
        let (backend, engine, db) = try await Self.bootstrapped(emails)
        _ = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 3)
        await backend.destroyEmail("em-3")

        try await Self.loadAll(engine, limit: 3)

        #expect(try await Self.storedIds(db) == Set(emails.map(\.id)))
        await backend.teardown()
    }

    @Test("How far back a mailbox reaches, and its end, survive a restart")
    func survivesRestart() async throws {
        let emails = [100, 200, 300].map { Self.email("em-\($0)", daysAgo: Double($0)) }
        let (backend, engine, db) = try await Self.bootstrapped(emails)
        #expect(try await Self.backTo(db) == .since(Self.cutoff))
        _ = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 1)

        let restarted = await Self.makeEngine(backend, db: db)
        #expect(try await Self.loadAll(restarted, limit: 1) == 2)
        #expect(try await Self.storedIds(db) == ["em-100", "em-200", "em-300"])
        #expect(try await Self.backTo(db) == .everything)

        await backend.clearRecordedRequests()
        let again = try await Self.makeEngine(backend, db: db).loadOlderMail(inMailbox: "mb-archive")
        #expect(!again.hasMore)
        #expect(await !backend.recordedRequests.flatMap(\.methodCalls).contains { $0.name == "Email/query" })
        await backend.teardown()
    }

    @Test("Mail moved into the loaded part of a mailbox appears")
    func movedIntoLoadedHistory() async throws {
        let (backend, engine, db) = try await Self.bootstrapped([
            Self.email("em-100", daysAgo: 100), Self.email("em-300", daysAgo: 300), Self.email("em-400", daysAgo: 400),
            Self.email("em-moved", daysAgo: 200, mailbox: "mb-work"),
        ])
        _ = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 2)

        try await Self.change([Self.email("em-moved", daysAgo: 200)], on: backend, engine: engine)

        #expect(try await Self.storedIds(db).contains("em-moved"))
        await backend.teardown()
    }

    @Test("Mail a bulk move leaves out moves the history back to before it, to be loaded again")
    func bulkMoveRewinds() async throws {
        let moved = [150, 160, 170].map { Self.email("em-\($0)", daysAgo: Double($0), mailbox: "mb-work") }
        let (backend, engine, db) = try await Self.bootstrapped(moved + [Self.email("em-300", daysAgo: 300)], cap: 1)
        try await Self.loadAll(engine, limit: 5)

        try await Self.change(
            [150, 160, 170].map { Self.email("em-\($0)", daysAgo: Double($0)) }, on: backend, engine: engine
        )

        #expect(try await Self.backTo(db) == .since(moved[1].receivedAt!.timeIntervalSince1970))
        try await Self.loadAll(engine, limit: 5)
        #expect(try await Self.storedIds(db) == ["em-150", "em-160", "em-170", "em-300"])
        await backend.teardown()
    }

    @Test("The older-mail fetch records how far the Inbox and Drafts reach")
    func olderFetchRecordsHistory() async throws {
        let inbox = [100, 200, 300].map { Self.email("em-\($0)", daysAgo: Double($0), mailbox: "mb-inbox") }
        let (backend, _, db) = try await Self.bootstrapped(inbox, cap: 2)

        #expect(try await Self.backTo(db, mailbox: "mb-inbox") == .since(inbox[1].receivedAt!.timeIntervalSince1970))
        #expect(try await Self.backTo(db, mailbox: "mb-drafts") == .everything)
        await backend.teardown()
    }

    @Test("A resync after missed changes pages through history again")
    func resyncForgetsHistory() async throws {
        let (backend, engine, db) = try await Self.bootstrapped([
            Self.email("em-100", daysAgo: 100), Self.email("em-200", daysAgo: 200),
        ])
        try await Self.loadAll(engine, limit: 5)

        await backend.setCannotCalculateChanges(["Email/changes"])
        _ = try await engine.syncNow()

        #expect(try await Self.backTo(db) == .since(Self.cutoff))
        await backend.teardown()
    }

    @Test("A server that returns fewer than asked has not reached the end")
    func serverClampsLimit() async throws {
        let emails = (1...5).map { Self.email("em-\($0)", daysAgo: 100 + Double($0)) }
        let (backend, engine, db) = try await Self.bootstrapped(emails)
        await backend.setMaxQueryLimit(2)

        try await Self.loadAll(engine, limit: 50)

        #expect(try await Self.storedIds(db) == Set(emails.map(\.id)))
        await backend.teardown()
    }

    @Test("Many emails within a second of a fractional frontier are all loaded", .timeLimit(.minutes(1)))
    func fractionalFrontier() async throws {
        let (backend, engine, db) = try await Self.bootstrapped([])
        let second = (Self.now.timeIntervalSince1970 - 200 * 86_400).rounded()
        var emails: [Email] = []
        for index in 1...5 {
            var email = Self.email("em-\(index)", daysAgo: 0)
            email = Email(
                id: email.id, threadId: email.threadId, mailboxIds: email.mailboxIds,
                receivedAt: Date(timeIntervalSince1970: second + Double(index) / 10), subject: email.subject
            )
            emails.append(email)
            await backend.putEmail(email)
        }
        // The server's dates keep their fractions.
        let served = emails
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/get", let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue) else {
                return nil
            }
            let list: [JSONValue] = served.filter { ids.contains($0.id) }.map { email in
                let tenth = Int((email.receivedAt!.timeIntervalSince1970 - second) * 10 + 0.5)
                let date = JMAPCoding.formatUTCDate(Date(timeIntervalSince1970: second))
                    .replacingOccurrences(of: "Z", with: ".\(tenth)Z")
                return .object([
                    "id": .string(email.id), "threadId": .string("th-\(email.id)"),
                    "mailboxIds": .object(["mb-archive": .bool(true)]), "receivedAt": .string(date),
                ])
            }
            return InvocationResponse(
                name: "Email/get",
                arguments: ["accountId": .string("acc-test"), "state": .string("e1"), "list": .array(list), "notFound": .array([])],
                callId: call.callId
            )
        }
        // As after a rewind: no email to continue after.
        try await db.writer.write {
            try MailboxHistory.extend(
                accountId: "acc-test", mailboxId: "mb-archive", to: .since(second + 0.05), lastEmailId: nil, in: $0
            )
        }

        try await Self.loadAll(engine, limit: 2)

        #expect(try await Self.storedIds(db) == Set(emails.map(\.id)))
        await backend.teardown()
    }

    @Test("The older-mail fetch asks again if a sync ran meanwhile, rather than claim too much")
    func olderFetchOvertaken() async throws {
        let first = Self.email("em-1", daysAgo: 100, mailbox: "mb-inbox")
        let (backend, engine, db) = try await Self.bootstrapped([first], cap: 2)
        let coordinator = engine.deltaSync
        // As before the fetch first ran.
        try await db.writer.write {
            _ = try EmailRecord.deleteEmails(accountId: "acc-test", ids: ["em-1"], in: $0)
            try MailboxHistory.forgetAll(accountId: "acc-test", in: $0)
            try $0.execute(sql: "DELETE FROM sync_states WHERE dataType = 'OlderEmail'")
        }
        // While it is fetching, more arrives in the Inbox than a sync takes.
        let moved = (2...4).map { Self.email("em-\($0)", daysAgo: 100 + Double($0), mailbox: "mb-inbox") }
        let arrived = Mutex(false)
        await backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/get", arrived.withLock({ done in defer { done = true }; return !done }) else {
                return nil
            }
            for email in moved { await backend.putEmail(email) }
            await backend.setEmailState("e2")
            await backend.scriptChanges(
                method: "Email/changes",
                sinceState: "e1",
                response: ChangesResponse(
                    accountId: "acc-test", oldState: "e1", newState: "e2",
                    hasMoreChanges: false, created: [], updated: moved.map(\.id), destroyed: []
                )
            )
            _ = try await coordinator.performDeltaSync()
            return nil
        }

        try await coordinator.fetchOlderEmailsIfNeeded()

        #expect(try await Self.backTo(db, mailbox: "mb-inbox") != .everything)
        await backend.teardown()
    }

    /// A server whose query still lists emails that `Email/get` no longer returns.
    private static func lose(_ ids: Set<String>, on backend: MockJMAPBackend) async {
        await backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/get", let asked = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue),
                  !ids.isDisjoint(with: asked)
            else { return nil }
            let list = await backend.emails(Set(asked).subtracting(ids))
            return InvocationResponse(
                name: "Email/get",
                arguments: [
                    "accountId": .string("acc-test"), "state": .string("e1"),
                    "list": try JSONValue.from(list), "notFound": .array(ids.map { .string($0) }),
                ],
                callId: call.callId
            )
        }
    }

    @Test("A page of emails the server can't return is stepped over")
    func pageNotFound() async throws {
        let emails = (1...6).map { Self.email("em-\($0)", daysAgo: 100 + Double($0)) }
        let (backend, engine, db) = try await Self.bootstrapped(emails)
        await Self.lose(["em-1", "em-2"], on: backend)

        let result = try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 2)

        #expect(result.fetchedCount == 2)
        #expect(try await Self.storedIds(db) == ["em-3", "em-4"])
        await backend.teardown()
    }

    @Test("Many such pages in a row end in an error, not an endless loop", .timeLimit(.minutes(1)))
    func manyPagesNotFound() async throws {
        let emails = (10...30).map { Self.email("em-\($0)", daysAgo: 100 + Double($0)) }
        let (backend, engine, _) = try await Self.bootstrapped(emails)
        await Self.lose(Set(emails.map(\.id)), on: backend)

        await #expect(throws: SyncEngineError.self) {
            try await engine.loadOlderMail(inMailbox: "mb-archive", limit: 2)
        }
        await backend.teardown()
    }
}
