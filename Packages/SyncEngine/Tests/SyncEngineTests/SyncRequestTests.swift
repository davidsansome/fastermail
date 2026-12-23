import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// How many requests a sync makes, and that fetching every type at once loses none of what one at a time gave.
@Suite("Sync Requests")
struct SyncRequestTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let database: AppGroupDatabase
        let client: JMAPClient
        let engine: SyncEngine
        /// Used alone, so that no background work adds requests.
        let sync: DeltaSyncCoordinator
    }

    private func makeFixture(
        bootstrapped: Bool = true,
        configure: (MockJMAPBackend) async -> Void = { _ in }
    ) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.putEmail(Self.email("em-1"))
        await configure(backend)
        let database = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let engine = SyncEngine(accountId: "acc-test", client: client, database: database)
        let fixture = Fixture(
            backend: backend,
            database: database,
            client: client,
            engine: engine,
            sync: DeltaSyncCoordinator(accountId: "acc-test", client: client, database: database, outbox: engine.outbox)
        )
        if bootstrapped {
            // Not through the engine: what it runs in the background afterwards would be counted too.
            _ = try await fixture.sync.performInitialSync()
            await backend.clearRecordedRequests()
        }
        return fixture
    }

    private static func email(_ id: String, seen: Bool = false) -> Email {
        Email(
            id: id,
            threadId: "th-\(id)",
            mailboxIds: ["mb-inbox": true],
            keywords: seen ? ["$seen": true] : [:],
            receivedAt: Date().addingTimeInterval(-60),
            subject: id
        )
    }

    private func script(
        _ backend: MockJMAPBackend,
        _ type: String,
        from old: String,
        to new: String,
        more: Bool = false,
        created: [String] = [],
        updated: [String] = []
    ) async {
        await backend.scriptChanges(
            method: "\(type)/changes",
            sinceState: old,
            response: ChangesResponse(
                accountId: "acc-test", oldState: old, newState: new, hasMoreChanges: more,
                created: created, updated: updated, destroyed: []
            )
        )
    }

    /// New mail, as one page of changes.
    private func deliver(_ ids: [String], to backend: MockJMAPBackend) async {
        for id in ids {
            await backend.putEmail(Self.email(id))
        }
        await script(backend, "Email", from: "e1", to: "e2", created: ids)
        await backend.setEmailState("e2")
    }

    private func storedEmails(_ database: AppGroupDatabase) async throws -> Set<String> {
        try await database.reader.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM emails"))
        }
    }

    private func token(_ type: SyncDataType, _ database: AppGroupDatabase) async throws -> String? {
        try await database.reader.read { db in
            try FetchGuard.stateToken(type, accountId: "acc-test", in: db)
        }
    }

    private func count(_ table: String, _ database: AppGroupDatabase) async throws -> Int {
        try await database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
        }
    }

    private func calls(_ backend: MockJMAPBackend) async -> [String] {
        await backend.recordedRequests.flatMap(\.methodCalls).map(\.name)
    }

    private func requests(_ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.count
    }

    /// Answers `method` with an error, for as long as `times` lasts.
    private func fail(_ method: String, _ type: String, times: Int = .max, on backend: MockJMAPBackend) async {
        let left = Mutex(times)
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == method, left.withLock({ left in defer { left -= 1 }; return left > 0 }) else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string(type)], callId: call.callId)
        }
    }

    @Test("A sync with nothing changed is one request")
    func nothingChanged() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }

        _ = try await fixture.sync.performDeltaSync()

        #expect(await requests(fixture.backend) == 1)
        #expect(await calls(fixture.backend).filter { $0.hasSuffix("/changes") }.count == 6)
    }

    @Test("Changes of every type arrive in the one request")
    func everythingInOneRequest() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let backend = fixture.backend
        await deliver(["em-new"], to: backend)
        await backend.putMailbox(Mailbox(id: "mb-new", name: "New", sortOrder: 20))
        await script(backend, "Mailbox", from: "m1", to: "m2", created: ["mb-new"])
        await backend.putIdentity(Identity(id: "id-2", name: "Other", email: "other@example.com"))
        await script(backend, "Identity", from: "i1", to: "i2", created: ["id-2"])
        await backend.setContacts(1)
        await script(backend, "ContactCard", from: "c1", to: "c2", created: ["ct-0"])
        await backend.putSubmission(EmailSubmission(id: "sub-1", identityId: "id-1", emailId: "em-1", undoStatus: .final))
        await script(backend, "EmailSubmission", from: "s1", to: "s2", created: ["sub-1"])

        let result = try await fixture.sync.performDeltaSync()

        #expect(await requests(backend) == 1)
        #expect(result.emailsCreatedOrUpdated == 1)
        #expect(try await storedEmails(fixture.database).contains("em-new"))
        #expect(try await count("mailboxes", fixture.database) == 9)
        #expect(try await count("identities", fixture.database) == 2)
        #expect(try await count("contacts_cache", fixture.database) == 1)
        #expect(try await count("email_submissions", fixture.database) == 1)
        #expect(try await token(.email, fixture.database) == "e2")
        #expect(try await token(.contactCard, fixture.database) == "c2")
    }

    @Test(
        "A type the server can't answer for is dealt with on its own",
        arguments: ["cannotCalculateChanges", "serverFail"]
    )
    func transientErrorInOneType(error: String) async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await deliver(["em-new"], to: fixture.backend)
        // Only the first time: the error is what the type's own loop then sees or not.
        await fail("Identity/changes", error, times: error == "serverFail" ? 1 : .max, on: fixture.backend)

        let result = try await fixture.sync.performDeltaSync()

        #expect(result.emailsCreatedOrUpdated == 1)
        #expect(try await storedEmails(fixture.database).contains("em-new"))
        #expect(result.recalculatedTypes == (error == "serverFail" ? [] : [.identity]))
        // The one request, then that type again (and its full list).
        #expect(await requests(fixture.backend) == (error == "serverFail" ? 2 : 3))
    }

    @Test("A type that keeps failing fails the sync, after the mail has been stored")
    func lastingError() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await deliver(["em-new"], to: fixture.backend)
        await fail("Identity/changes", "serverFail", on: fixture.backend)

        await #expect(throws: JMAPError.self) { try await fixture.sync.performDeltaSync() }

        #expect(try await storedEmails(fixture.database).contains("em-new"))
        #expect(try await token(.email, fixture.database) == "e2")
        #expect(try await token(.identity, fixture.database) == "i1")
    }

    @Test("Only the type with more changes is asked again")
    func moreChanges() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        let backend = fixture.backend
        await backend.putEmail(Self.email("em-a"))
        await backend.putEmail(Self.email("em-b"))
        await script(backend, "Email", from: "e1", to: "e2", more: true, created: ["em-a"])
        await script(backend, "Email", from: "e2", to: "e3", created: ["em-b"])

        _ = try await fixture.sync.performDeltaSync()

        #expect(try await storedEmails(fixture.database).isSuperset(of: ["em-a", "em-b"]))
        #expect(try await token(.email, fixture.database) == "e3")
        #expect(await requests(backend) == 3)
        #expect(await calls(backend).filter { $0 == "Mailbox/changes" }.count == 1)
    }

    @Test("More changes than one /get returns are fetched in pieces")
    func moreThanOneGet() async throws {
        let fixture = try await makeFixture { await $0.setMaxObjectsInGet(2) }
        defer { Task { await fixture.backend.teardown() } }
        // A server that ignores `maxChanges`, so the referring `/get` is refused.
        await deliver(["em-a", "em-b", "em-c", "em-d", "em-e"], to: fixture.backend)

        _ = try await fixture.sync.performDeltaSync()

        #expect(try await storedEmails(fixture.database).count == 6)
        #expect(try await token(.email, fixture.database) == "e2")
        #expect(await requests(fixture.backend) == 4)
        let asked = await fixture.backend.recordedRequests.flatMap(\.methodCalls)
            .filter { $0.name.hasSuffix("/changes") }.compactMap { $0.arguments["maxChanges"]?.intValue }
        #expect(asked.allSatisfy { $0 == 2 })
    }

    @Test("A server allowing few calls in a request still gets a whole sync", arguments: [1, 2, 3, 5])
    func fewCallsPerRequest(limit: Int) async throws {
        let fixture = try await makeFixture(bootstrapped: false) { await $0.setMaxCallsInRequest(limit) }
        defer { Task { await fixture.backend.teardown() } }

        _ = try await fixture.sync.performInitialSync()
        #expect(try await storedEmails(fixture.database) == ["em-1"])
        await deliver(["em-new"], to: fixture.backend)
        await fixture.backend.clearRecordedRequests()

        _ = try await fixture.sync.performDeltaSync()

        #expect(try await storedEmails(fixture.database) == ["em-1", "em-new"])
        let sizes = await fixture.backend.recordedRequests.map(\.methodCalls.count)
        #expect(sizes.allSatisfy { $0 <= limit })
    }

    @Test("Without contacts support, they are neither asked for nor named")
    func noContacts() async throws {
        let fixture = try await makeFixture { await $0.setContactsSupported(false) }
        defer { Task { await fixture.backend.teardown() } }

        let result = try await fixture.sync.performDeltaSync()

        #expect(await requests(fixture.backend) == 1)
        #expect(!result.contactsSupported)
        let request = try #require(await fixture.backend.recordedRequests.first)
        #expect(!request.using.contains(JMAPCapability.contacts))
        #expect(!request.methodCalls.contains { $0.name.hasPrefix("ContactCard/") })
    }

    @Test("A change made while the request is out stays on top of what comes back")
    func changeDuringRequest() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await script(fixture.backend, "Email", from: "e1", to: "e2", updated: ["em-1"])
        await fixture.backend.setEmailState("e2")
        let outbox = fixture.engine.outbox
        await fixture.backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { $0.name == "Email/changes" }) else { return }
            var patch = PatchObject()
            patch.setKeyword(EmailKeyword.seen, present: true)
            _ = try await outbox.enqueueEmailPatch(emailIds: ["em-1"], patch: patch)
        }

        _ = try await fixture.sync.performDeltaSync()

        let record = try await fixture.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "em-1", in: db)
        }
        #expect(record?.parsedKeywords[EmailKeyword.seen] == true)
    }

    @Test("The first sync stores the newest mail from its first request, and contacts don't delay the rest")
    func mailFirst() async throws {
        let fixture = try await makeFixture(bootstrapped: false) { backend in
            for i in 2...5 {
                await backend.putEmail(Self.email("em-\(i)"))
            }
            await backend.setMaxObjectsInGet(2)
            await backend.setContacts(2)
        }
        defer { Task { await fixture.backend.teardown() } }
        // Contacts don't answer until all the mail is in.
        let database = fixture.database
        let held = Mutex(false)
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "ContactCard/get" else { return nil }
            for _ in 0..<500 {
                let stored = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM emails") }
                if stored == 5 { return nil }
                try await Task.sleep(for: .milliseconds(10))
            }
            held.withLock { $0 = true }
            return nil
        }

        let result = try await fixture.engine.bootstrap()

        #expect(!held.withLock { $0 })
        #expect(result?.emailCount == 5)
        #expect(result?.contactCount == 2)
        let first = try #require(await fixture.backend.recordedRequests.first).methodCalls.map(\.name)
        #expect(first == ["Mailbox/get", "Identity/get", "Email/get", "Thread/get", "Email/query", "Email/get"])
    }

    @Test("The first page is small; later ones are as large as before")
    func smallFirstPage() async throws {
        let fixture = try await makeFixture { await $0.setMaxObjectsInGet(500) }
        defer { Task { await fixture.backend.teardown() } }
        await script(fixture.backend, "Email", from: "e1", to: "e2", more: true)
        await script(fixture.backend, "Email", from: "e2", to: "e3")

        _ = try await fixture.sync.performDeltaSync()

        let asked = await fixture.backend.recordedRequests.flatMap(\.methodCalls)
            .filter { $0.name == "Email/changes" }.compactMap { $0.arguments["maxChanges"]?.intValue }
        #expect(asked == [100, 500])
    }

    @Test("A referring /get that returns less than was asked, without saying so, is not trusted")
    func truncatedGet() async throws {
        let fixture = try await makeFixture()
        defer { Task { await fixture.backend.teardown() } }
        await deliver(["em-a", "em-b"], to: fixture.backend)
        let left = Mutex(1)
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == "Email/get", call.arguments["ids"]?.arrayValue?.count == 2,
                  left.withLock({ left in defer { left -= 1 }; return left > 0 })
            else { return nil }
            return InvocationResponse(
                name: "Email/get",
                arguments: ["state": .string("e2"), "list": try .from([Self.email("em-a")]), "notFound": .array([])],
                callId: call.callId
            )
        }

        _ = try await fixture.sync.performDeltaSync()

        #expect(try await storedEmails(fixture.database).isSuperset(of: ["em-a", "em-b"]))
    }

    @Test("An empty window, or one call to a request, takes one Email/query", arguments: [1, 16])
    func oneQuery(maxCalls: Int) async throws {
        let fixture = try await makeFixture(bootstrapped: false) { backend in
            await backend.setMaxCallsInRequest(maxCalls)
            if maxCalls > 1 { await backend.destroyEmail("em-1") }
        }
        defer { Task { await fixture.backend.teardown() } }

        _ = try await fixture.sync.performInitialSync()

        // The older mail has queries of its own, which `performInitialSync` doesn't make.
        #expect(await calls(fixture.backend).filter { $0 == "Email/query" }.count == 1)
    }

    @Test("A repeated first sync drops the submissions and contacts that are gone")
    func repeatedBootstrap() async throws {
        let fixture = try await makeFixture(bootstrapped: false) { backend in
            await backend.setContacts(2)
            await backend.putSubmission(EmailSubmission(id: "sub-1", identityId: "id-1", emailId: "em-1", undoStatus: .pending))
        }
        defer { Task { await fixture.backend.teardown() } }
        _ = try await fixture.sync.performInitialSync()
        #expect(try await count("email_submissions", fixture.database) == 1)
        #expect(try await count("contacts_cache", fixture.database) == 2)

        await fixture.backend.removeSubmission("sub-1")
        await fixture.backend.removeContact("ct-0")
        _ = try await fixture.sync.performInitialSync()

        #expect(try await count("email_submissions", fixture.database) == 0)
        #expect(try await count("contacts_cache", fixture.database) == 1)
    }

    // MARK: A first sync and a delta sync never overlap

    /// Holds back `method` until opened.
    private final class Gate: Sendable {
        let isOpen = Mutex(false)
        let arrivals = Mutex(0)
        func open() { isOpen.withLock { $0 = true } }
    }

    private func hold(_ method: String, on backend: MockJMAPBackend) async -> Gate {
        let gate = Gate()
        await backend.setCustomMethodHandler { call, _ in
            guard call.name == method, !gate.isOpen.withLock({ $0 }) else { return nil }
            gate.arrivals.withLock { $0 += 1 }
            while !gate.isOpen.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
        return gate
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// A first sync with its mail stored and its contacts still on the way.
    private func bootstrapHeldAtContacts() async throws -> (Fixture, Gate, Task<SyncBootstrapResult?, Error>) {
        let fixture = try await makeFixture(bootstrapped: false) { await $0.setContacts(2) }
        let gate = await hold("ContactCard/get", on: fixture.backend)
        let engine = fixture.engine
        let bootstrap = Task { try await engine.bootstrap() }
        #expect(try await waitUntil { try await token(.email, fixture.database) != nil })
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        return (fixture, gate, bootstrap)
    }

    @Test("A sync asked for during the first sync waits for it, with the mail already there")
    func syncWaitsForBootstrap() async throws {
        let (fixture, gate, bootstrap) = try await bootstrapHeldAtContacts()
        defer { Task { await fixture.backend.teardown() } }
        let engine = fixture.engine

        let sync = Task { try await engine.syncNow() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !calls(fixture.backend).contains("Email/changes"))
        #expect(try await storedEmails(fixture.database) == ["em-1"])

        gate.open()
        _ = try await bootstrap.value
        _ = try await sync.value
        #expect(await calls(fixture.backend).contains("Email/changes"))
        #expect(try await count("contacts_cache", fixture.database) == 2)
        await engine.stopListening()
    }

    @Test("A sync waiting for the first sync can be cancelled, leaving it running")
    func cancelledWhileWaiting() async throws {
        let (fixture, gate, bootstrap) = try await bootstrapHeldAtContacts()
        defer { Task { await fixture.backend.teardown() } }
        let engine = fixture.engine

        let sync = Task { try await engine.syncNow() }
        try await Task.sleep(for: .milliseconds(50))
        sync.cancel()
        await #expect(throws: CancellationError.self) { try await sync.value }

        gate.open()
        #expect(try await bootstrap.value?.contactCount == 2)
        await engine.stopListening()
    }

    @Test("Stopping while a sync waits for the first sync ends both", arguments: [0, 1, 2])
    func stoppedWhileWaiting(how: Int) async throws {
        let (fixture, gate, bootstrap) = try await bootstrapHeldAtContacts()
        defer { Task { await fixture.backend.teardown() } }
        let engine = fixture.engine
        let sync = Task { try await engine.syncNow() }
        try await Task.sleep(for: .milliseconds(50))

        // The gate stays shut: only cancelling ends the request.
        switch how {
        case 0: await engine.stopListening()
        case 1: _ = await engine.stopForBackground(within: .seconds(2))
        default: await engine.shutDown()
        }

        await #expect(throws: (any Error).self) { try await bootstrap.value }
        await #expect(throws: (any Error).self) { try await sync.value }
        gate.open()
    }

    @Test("A first sync asked for during a delta sync waits for it")
    func bootstrapWaitsForSync() async throws {
        let fixture = try await makeFixture(bootstrapped: false)
        defer { Task { await fixture.backend.teardown() } }
        let gate = await hold("Email/query", on: fixture.backend)
        let engine = fixture.engine
        let sync = Task { try await engine.syncNow() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })

        let bootstrap = Task { try await engine.bootstrap() }
        try await Task.sleep(for: .milliseconds(100))
        // Its first request, the only one with both of these, hasn't gone.
        let early = await fixture.backend.recordedRequests.contains { request in
            Set(request.methodCalls.map(\.name)).isSuperset(of: ["Mailbox/get", "Email/query"])
        }
        #expect(!early)

        gate.open()
        _ = try await sync.value
        _ = try await bootstrap.value
        await engine.stopListening()
    }

    @Test(
        "An interrupted first sync ends with everything loaded",
        arguments: ["Email/query", "EmailSubmission/get", "ContactCard/get"]
    )
    func interruptedBootstrap(failing method: String) async throws {
        let fixture = try await makeFixture(bootstrapped: false) { backend in
            for i in 2...5 {
                await backend.putEmail(Self.email("em-\(i)"))
            }
            await backend.setMaxObjectsInGet(2)
            await backend.setContacts(2)
            await backend.putSubmission(EmailSubmission(id: "sub-1", identityId: "id-1", emailId: "em-1", undoStatus: .final))
        }
        defer { Task { await fixture.backend.teardown() } }
        // For the query, only the one after the first request, which fails that request's mail too.
        let queries = Mutex(0)
        await fixture.backend.setCustomMethodHandler { call, _ in
            guard call.name == method else { return nil }
            if method == "Email/query", queries.withLock({ $0 += 1; return $0 }) == 1 { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("serverFail")], callId: call.callId)
        }
        await #expect(throws: (any Error).self) { try await fixture.engine.bootstrap() }
        // What the first request brought is already there.
        #expect(try await storedEmails(fixture.database).count >= 2)

        await fixture.backend.setCustomMethodHandler(nil)
        _ = try await fixture.engine.bootstrap()
        await fixture.engine.waitForOlderMail()
        await fixture.engine.stopBackgroundFetches()

        #expect(try await storedEmails(fixture.database).count == 5)
        #expect(try await count("identities", fixture.database) == 1)
        #expect(try await count("contacts_cache", fixture.database) == 2)
        #expect(try await count("email_submissions", fixture.database) == 1)
        for type in [SyncDataType.mailbox, .email, .thread, .identity, .emailSubmission, .contactCard] {
            #expect(try await token(type, fixture.database) != nil, "\(type)")
        }
    }
}
