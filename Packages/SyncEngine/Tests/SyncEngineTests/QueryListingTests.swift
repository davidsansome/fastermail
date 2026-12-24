import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// Long lists are listed whole, whatever the server's limits and whatever changes between two pages.
@Suite("Listing a whole query")
struct QueryListingTests {
    // MARK: The listing itself

    /// A server's list of IDs, in the order of their numbers.
    private final class List {
        var numbers: Set<Int>
        var limit: Int
        var statesTotal: Bool
        var requests = 0
        private(set) var version = 0

        init(_ numbers: some Sequence<Int>, limit: Int, statesTotal: Bool = true) {
            (self.numbers, self.limit, self.statesTotal) = (Set(numbers), limit, statesTotal)
        }

        var ids: [String] { numbers.sorted().map(String.init) }

        func change(_ edit: (inout Set<Int>) -> Void) {
            edit(&numbers)
            version += 1
        }

        func page(after anchor: String?) throws -> QueryResponse {
            requests += 1
            let ids = ids
            var start = 0
            if let anchor {
                guard let index = ids.firstIndex(of: anchor) else {
                    throw JMAPError.methodError(try JSONDecoder().decode(JMAPMethodError.self, from: Data(#"{"type":"anchorNotFound"}"#.utf8)))
                }
                start = index + 1
            }
            return QueryResponse(
                accountId: "acc", queryState: "\(version)", canCalculateChanges: false, position: start,
                ids: Array(ids.dropFirst(start).prefix(limit)), total: statesTotal ? ids.count : nil
            )
        }
    }

    @Test("An unchanged list takes no more requests than it has pages", arguments: 0...7)
    func requests(count: Int) async throws {
        for statesTotal in [true, false] {
            let list = List(0..<count, limit: 3, statesTotal: statesTotal)
            let listing = try await QueryListing.complete { try list.page(after: $0) }
            #expect(listing.ids == list.ids)
            #expect(listing.isUnchanged)
            // Without a total, only an empty page shows the end.
            let pages = max(1, (count + 2) / 3)
            #expect(list.requests == (statesTotal || count == 0 ? pages : pages + 1))
        }
    }

    @Test("What stays in the list is listed, wherever and whenever something goes, comes or moves", arguments: [true, false])
    func oneChange(statesTotal: Bool) async throws {
        // Even numbers are there from the start, so that there is room for more between any two.
        let numbers = (0..<10).map { $0 * 2 }
        for pageNumber in 2...4 {
            for position in -1...20 {
                for gone in 0...3 {
                    let list = List(numbers, limit: 3, statesTotal: statesTotal)
                    var changedIds = Set<Int>()
                    let listing = try await QueryListing.complete { anchor in
                        if list.requests == pageNumber - 1 {
                            // Some in a row go, or one comes, or one goes to another place.
                            changedIds = gone == 0 ? [position] : Set(position..<(position + gone * 2))
                            if gone == 3 { changedIds.insert(19 - position) }
                            list.change { $0.formSymmetricDifference(changedIds) }
                        }
                        return try list.page(after: anchor)
                    }
                    let stayed = Set(numbers).subtracting(changedIds)
                    #expect(Set(listing.ids).isSuperset(of: stayed.map(String.init)))
                    #expect(Set(listing.ids).count == listing.ids.count)
                    #expect(Set(listing.ids).isSubset(of: list.numbers.union(numbers).map(String.init)))
                }
            }
        }
    }

    @Test("Any history of changes between pages", arguments: 0..<300)
    func randomHistory(seed: Int) async throws {
        var random = SeededGenerator(seed: UInt64(seed))
        let initial = (0..<60).filter { _ in Bool.random(using: &random) }
        let list = List(initial, limit: Int.random(in: 2...8, using: &random), statesTotal: Bool.random(using: &random))
        let maxCount = Int.random(in: 0..<3, using: &random) == 0 ? Int.random(in: 0...20, using: &random) : Int.max
        var stayed = Set(initial)
        var everThere = Set(initial)
        var changesAfterFirstPage = false

        let listing = try await QueryListing.complete(maxCount: maxCount) { anchor in
            if list.requests > 0, Int.random(in: 0..<3, using: &random) > 0 {
                changesAfterFirstPage = true
                list.change { numbers in
                    for _ in 0..<Int.random(in: 1...6, using: &random) {
                        numbers.formSymmetricDifference([Int.random(in: 0..<60, using: &random)])
                    }
                    // Often the very one to continue after.
                    if let last = anchor.flatMap(Int.init), Bool.random(using: &random) { numbers.remove(last) }
                }
            }
            stayed.formIntersection(list.numbers)
            everThere.formUnion(list.numbers)
            return try list.page(after: anchor)
        }

        #expect(Set(listing.ids).isSubset(of: everThere.map(String.init)))
        #expect(Set(listing.ids).count == listing.ids.count)
        #expect(listing.ids.count <= maxCount)
        if listing.ids.count < maxCount {
            #expect(Set(listing.ids).isSuperset(of: stayed.map(String.init)))
        }
        if !changesAfterFirstPage {
            #expect(listing.isUnchanged)
            #expect(listing.ids == Array(list.ids.prefix(maxCount)))
        }
    }

    @Test("A list that loses what was just listed at every page is still listed to its end")
    func changesOnEveryPage() async throws {
        let list = List(0..<40, limit: 4)
        let listing = try await QueryListing.complete { anchor in
            if let last = anchor.flatMap(Int.init) { list.change { $0 = $0.filter { $0 > last } } }
            return try list.page(after: anchor)
        }
        #expect(listing.ids == (0..<40).map(String.init))
        #expect(!listing.isUnchanged)
    }

    @Test("A list that never gets anywhere ends in an error, not a part of it or an endless loop")
    func neverEnds() async throws {
        let list = List(0..<10, limit: 3)
        await #expect(throws: SyncEngineError.self) {
            // As from a server that ignores the anchor.
            _ = try await QueryListing.complete { _ in try list.page(after: nil) }
        }
        #expect(list.requests < 50)
    }

    @Test("Cancelled between two pages, it throws and asks for no more")
    func cancelled() async throws {
        let requests = Mutex(0)
        let task = Task {
            try await QueryListing.complete { _ in
                requests.withLock { $0 += 1 }
                withUnsafeCurrentTask { $0?.cancel() }
                return QueryResponse(
                    accountId: "acc", queryState: "q", canCalculateChanges: false, position: 0, ids: ["a"], total: 9
                )
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(requests.withLock { $0 } == 1)
    }

    // MARK: Syncing

    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    /// Sorted by `number`, or by `place` if given.
    private static func email(_ number: Int, daysAgo: Double = 1, mailbox: String = "mb-inbox", place: Int? = nil) -> Email {
        let id = String(format: "em-%03d", number)
        return Email(
            id: id,
            threadId: "th-\(id)",
            mailboxIds: [mailbox: true],
            keywords: [:],
            receivedAt: now.addingTimeInterval(-daysAgo * 86_400 - Double(place ?? number)),
            subject: id
        )
    }

    private struct Fixture {
        let backend: MockJMAPBackend
        let db: AppGroupDatabase
        let engine: SyncEngine
        /// Used alone, so that what happens is only what the test asks for.
        let sync: DeltaSyncCoordinator

        /// The mailboxes of each stored email.
        func stored() async throws -> [String: Set<String>] {
            try await db.reader.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT id, mailboxIdsJson FROM emails")
                return Dictionary(uniqueKeysWithValues: rows.map {
                    ($0["id"], StorageJSON.parseMailboxIDs(from: $0["mailboxIdsJson"]))
                })
            }
        }

        func server() async -> [String: Set<String>] {
            await backend.emails.mapValues { Set(($0.mailboxIds ?? [:]).keys) }
        }

        func requests() async -> Int { await backend.recordedRequests.count }
    }

    private func makeFixture(_ emails: [Email], maxObjectsInGet: Int = 5, pageSize: Int = 5) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        await backend.setMaxObjectsInGet(maxObjectsInGet)
        await backend.setContactsSupported(false)
        for email in emails { await backend.putEmail(email) }
        await backend.countsMail()
        let db = try AppGroupDatabase.openInMemory()
        let client = await backend.makeClient()
        let configuration = SyncEngineConfiguration(bootstrapQueryPageSize: pageSize, now: { Self.now })
        let engine = SyncEngine(accountId: "acc-test", client: client, database: db, configuration: configuration)
        return Fixture(
            backend: backend, db: db, engine: engine,
            sync: DeltaSyncCoordinator(
                accountId: "acc-test", client: client, database: db, outbox: engine.outbox, configuration: configuration
            )
        )
    }

    /// Runs `change` just before the `number`th `Email/query` is answered.
    private func beforeQuery(
        _ number: Int, on backend: MockJMAPBackend, _ change: @escaping @Sendable (MockJMAPBackend) async -> Void
    ) async {
        let queries = Mutex(0)
        await backend.setCustomMethodHandler { call, backend in
            if call.name == "Email/query", queries.withLock({ $0 += 1; return $0 }) == number { await change(backend) }
            return nil
        }
    }

    @Test("Mail deleted while a first sync lists the rest makes it miss none", arguments: 2...4, [0, 4, 7, 12, 19])
    func firstSyncMissesNone(query: Int, deleted: Int) async throws {
        let f = try await makeFixture((0..<20).map { Self.email($0) })
        defer { Task { await f.backend.teardown() } }
        await beforeQuery(query, on: f.backend) { await $0.destroyElsewhere(Self.email(deleted).id) }

        _ = try await f.sync.performInitialSync()
        _ = try await f.sync.performDeltaSync()

        #expect(try await f.stored() == f.server())
    }

    @Test("Mail deleted while a resync lists the window makes it miss none", arguments: 2...4, [0, 4, 7, 12, 19])
    func resyncMissesNone(query: Int, deleted: Int) async throws {
        let f = try await makeFixture([])
        defer { Task { await f.backend.teardown() } }
        _ = try await f.sync.performInitialSync()
        for number in 0..<20 { await f.backend.deliver(Self.email(number)) }
        await f.backend.setCannotCalculateChanges(["Email/changes"])
        await beforeQuery(query, on: f.backend) { await $0.destroyElsewhere(Self.email(deleted).id) }
        _ = try await f.sync.performDeltaSync()
        await f.backend.setCannotCalculateChanges([])

        _ = try await f.sync.performDeltaSync()

        #expect(try await f.stored() == f.server())
    }

    @Test("Old Inbox mail is all there though some left the Inbox while it was listed")
    func olderMailMissesNone() async throws {
        let f = try await makeFixture((0..<20).map { Self.email($0, daysAgo: 200) })
        defer { Task { await f.backend.teardown() } }
        _ = try await f.sync.performInitialSync()
        await f.backend.setMaxQueryLimit(5)
        // The first two queries are for Drafts and Scheduled.
        await beforeQuery(4, on: f.backend) {
            await $0.patchElsewhere("em-001", ["mailboxIds/mb-inbox": .null, "mailboxIds/mb-work": .bool(true)])
        }

        try await f.sync.fetchOlderEmailsIfNeeded()
        _ = try await f.sync.performDeltaSync()

        let inbox = await f.server().filter { $0.value == ["mb-inbox"] }
        #expect(inbox.count == 19)
        #expect(try await f.stored().filter { $0.value == ["mb-inbox"] } == inbox)
    }

    @Test("Whatever happens during a first sync or a resync, the next sync leaves what the server has", arguments: 0..<40)
    func randomSync(seed: Int) async throws {
        var random = SeededGenerator(seed: UInt64(seed))
        let f = try await makeFixture(
            (0..<30).filter { _ in Bool.random(using: &random) }.map { Self.email($0) },
            maxObjectsInGet: Int.random(in: 1...6, using: &random), pageSize: Int.random(in: 1...8, using: &random)
        )
        defer { Task { await f.backend.teardown() } }
        await f.backend.setStatesQuery(limit: Bool.random(using: &random), total: Bool.random(using: &random))
        if Bool.random(using: &random) { await f.backend.setMaxQueryLimit(Int.random(in: 1...5, using: &random)) }
        let generator = Mutex(random)
        // Servers never use an ID twice.
        let arrivals = Mutex(100)
        await f.backend.setCustomMethodHandler { call, backend in
            guard call.name == "Email/query" || call.name == "Email/get" else { return nil }
            let (kind, number) = generator.withLock { (Int.random(in: 0..<6, using: &$0), Int.random(in: 0..<30, using: &$0)) }
            let email = Self.email(number)
            switch kind {
            case 0, 1: await backend.destroyElsewhere(email.id)
            case 2: await backend.deliver(Self.email(arrivals.withLock { $0 += 1; return $0 }, place: number))
            case 3: await backend.patchElsewhere(email.id, ["mailboxIds/mb-inbox": .null, "mailboxIds/mb-work": .bool(true)])
            default: break
            }
            return nil
        }

        _ = try await f.sync.performInitialSync()
        await f.backend.setCannotCalculateChanges(["Email/changes"])
        _ = try await f.sync.performDeltaSync()
        await f.backend.setCannotCalculateChanges([])
        await f.backend.setCustomMethodHandler(nil)
        _ = try await f.sync.performDeltaSync()
        try await f.sync.refreshStaleEmails()

        #expect(try await f.stored() == f.server())
    }

    @Test("A first sync asks for the list no more often than it has pages")
    func firstSyncRequests() async throws {
        let f = try await makeFixture((0..<12).map { Self.email($0) })
        defer { Task { await f.backend.teardown() } }

        _ = try await f.sync.performInitialSync()

        let queries = await f.backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/query" }
        #expect(queries.count == 3)
    }

    @Test("Mail stored by a first sync that was cut off, and changed or deleted before the next, is put right", arguments: [2, 3, 4])
    func interruptedFirstSync(failingGet: Int) async throws {
        let f = try await makeFixture((0..<20).map { Self.email($0) })
        defer { Task { await f.backend.teardown() } }
        // The first gets the state only, the second the newest mail.
        let gets = Mutex(0)
        await f.backend.setCustomMethodHandler { call, _ in
            if call.name == "Email/get", gets.withLock({ $0 += 1; return $0 }) > failingGet {
                throw URLError(.networkConnectionLost)
            }
            return nil
        }
        await #expect(throws: (any Error).self) { try await f.sync.performInitialSync() }
        #expect(try await f.stored().count == (failingGet - 1) * 5)
        await f.backend.setCustomMethodHandler(nil)
        await f.backend.destroyElsewhere("em-000")
        await f.backend.destroyElsewhere("em-004")
        await f.backend.patchElsewhere("em-002", ["mailboxIds/mb-inbox": .null, "mailboxIds/mb-work": .bool(true)])
        await f.backend.deliver(Self.email(30))

        _ = try await f.engine.bootstrap()
        await f.engine.waitForOlderMail()

        #expect(try await f.stored() == f.server())
    }

    @Test("Loading older mail goes on after a short page, whatever the server says of it", arguments: [true, false], [true, false])
    func olderPages(statesLimit: Bool, statesTotal: Bool) async throws {
        let f = try await makeFixture((0..<7).map { Self.email($0, daysAgo: 200, mailbox: "mb-archive") })
        defer { Task { await f.backend.teardown() } }
        _ = try await f.sync.performInitialSync()
        await f.backend.setMaxQueryLimit(3)
        await f.backend.setStatesQuery(limit: statesLimit, total: statesTotal)

        for _ in 0..<10 {
            if try await !f.sync.loadOlderMail(inMailbox: "mb-archive", limit: 50).hasMore { break }
        }

        #expect(try await f.stored() == f.server())
        let reach = try await f.db.reader.read {
            try MailboxHistory.reach(accountId: "acc-test", mailboxId: "mb-archive", in: $0)
        }
        #expect(reach == .everything)
    }

    @Test("All submissions are fetched from a server that won't return them unasked")
    func submissions() async throws {
        let f = try await makeFixture([])
        defer { Task { await f.backend.teardown() } }
        for number in 0..<230 {
            await f.backend.putSubmission(EmailSubmission(
                id: "sub-\(number)", identityId: "id-1", emailId: "em-\(number)",
                sendAt: Self.now.addingTimeInterval(Double(number)), undoStatus: .pending
            ))
        }
        await f.backend.setCustomMethodHandler { call, _ in
            guard call.name == "EmailSubmission/get", call.arguments["ids"]?.arrayValue == nil else { return nil }
            return InvocationResponse(name: "error", arguments: ["type": .string("requestTooLarge")], callId: call.callId)
        }

        let result = try await f.sync.performInitialSync()

        #expect(result.submissionCount == 230)
    }

    // MARK: Emptying Trash

    /// Old mail in Trash, which only the server has.
    private func makeTrash(_ count: Int) async throws -> Fixture {
        let f = try await makeFixture(
            (0..<count).map { Self.email($0, daysAgo: 200, mailbox: "mb-trash") }, maxObjectsInGet: 500, pageSize: 50
        )
        _ = try await f.sync.performInitialSync()
        return f
    }

    private func emptyTrash(_ f: Fixture) async throws {
        _ = try await f.engine.outbox.emptyMailbox(role: "trash")
        await f.backend.setCustomMethodHandler(nil)
        for _ in 0..<3 { _ = try await f.engine.flushOutbox() }
    }

    @Test("All of a large Trash is emptied, whatever the server's limit", arguments: [true, false], [true, false])
    func emptiesAll(statesLimit: Bool, statesTotal: Bool) async throws {
        let f = try await makeTrash(120)
        defer { Task { await f.backend.teardown() } }
        await f.backend.setMaxQueryLimit(30)
        await f.backend.setStatesQuery(limit: statesLimit, total: statesTotal)

        try await emptyTrash(f)

        #expect(await f.server().isEmpty)
    }

    @Test("Trash that fits in one page is listed with one request")
    func emptyingTakesOneRequest() async throws {
        let f = try await makeTrash(20)
        defer { Task { await f.backend.teardown() } }
        await f.backend.clearRecordedRequests()

        _ = try await f.engine.outbox.emptyMailbox(role: "trash")

        #expect(await f.requests() == 1)
    }

    @Test("Mail deleted elsewhere while Trash is listed leaves none behind", arguments: [0, 49, 50, 99])
    func emptiesAllDespiteDeletions(deleted: Int) async throws {
        let f = try await makeTrash(120)
        defer { Task { await f.backend.teardown() } }
        await beforeQuery(2, on: f.backend) { await $0.destroyElsewhere(Self.email(deleted).id) }

        try await emptyTrash(f)

        #expect(await f.server().isEmpty)
    }

    @Test("Old mail moved to Trash after the user asked, while it is being listed, stays", arguments: [2, 3])
    func movedInMeanwhileStays(query: Int) async throws {
        let f = try await makeTrash(120)
        defer { Task { await f.backend.teardown() } }
        // It sorts last, so the last page lists it.
        await f.backend.putEmail(Self.email(200, daysAgo: 200, mailbox: "mb-archive"))
        await beforeQuery(query, on: f.backend) {
            await $0.patchElsewhere("em-200", ["mailboxIds/mb-archive": .null, "mailboxIds/mb-trash": .bool(true)])
        }

        try await emptyTrash(f)

        #expect(await f.server() == ["em-200": ["mb-trash"]])
    }

    @Test("If what was moved to Trash meanwhile can't be told, nothing that only the server has is destroyed")
    func unknownChangesDestroyNothing() async throws {
        let f = try await makeTrash(120)
        defer { Task { await f.backend.teardown() } }
        await f.backend.setCannotCalculateChanges(["Email/changes"])
        await beforeQuery(2, on: f.backend) { await $0.destroyElsewhere("em-000") }

        try await emptyTrash(f)

        #expect(await f.server().count == 119)
    }
}
