import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

@Suite("Notification announcements", .serialized)
struct NotificationAnnouncementTests {
    private static let start = Date(timeIntervalSince1970: 1_750_000_000)

    /// A bootstrapped phone whose newest mail arrived a minute before `start`.
    private final class Phone: Sendable {
        let backend: MockJMAPBackend
        let client: JMAPClient
        let database: AppGroupDatabase
        let clock = Mutex(NotificationAnnouncementTests.start)

        init() async throws {
            backend = MockJMAPBackend()
            await backend.seedDefaultMailboxes()
            await backend.putEmail(Email(
                id: "old", threadId: "th-old", mailboxIds: ["mb-inbox": true], keywords: [:],
                receivedAt: NotificationAnnouncementTests.start.addingTimeInterval(-60), subject: "Old"
            ))
            // In memory and on its own notification centre, so that this suite and the others can't suspend
            // each other's databases.
            database = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
            client = await backend.makeClient()
            let engine = SyncEngine(
                accountId: "acc-test", client: client, database: database,
                configuration: SyncEngineConfiguration(now: { NotificationAnnouncementTests.start })
            )
            _ = try await engine.bootstrap()
            await engine.waitForOlderMail()
            // On a slow machine its backfill would start before the engine goes, and download bodies meanwhile.
            await engine.stopBackgroundFetches()
        }

        func close() async {
            try? database.close()
            await backend.teardown()
        }

        func deliver(_ id: String, at offset: TimeInterval, read: Bool = false) async {
            await backend.putEmail(Email(
                id: id, threadId: "th-\(id)", mailboxIds: ["mb-inbox": true], keywords: read ? ["$seen": true] : [:],
                size: 1000,
                receivedAt: NotificationAnnouncementTests.start.addingTimeInterval(offset), subject: id
            ))
        }

        func push(
            fetchLimit: Int = 30, shown: ShownNotifications = ShownNotifications()
        ) async throws -> (NSESyncHelper, NotificationPlan) {
            let now = clock.withLock { $0 }
            let helper = NSESyncHelper(
                accountId: "acc-test", client: client,
                configuration: SyncEngineConfiguration(nseFetchLimit: fetchLimit, now: { now })
            )
            return (helper, try await helper.syncNewInboxMessages(using: database, shown: shown).plan)
        }

        /// What the extension does with a plan: the others first, then the push's own notification.
        @discardableResult
        func announce(_ helper: NSESyncHelper, _ plan: NotificationPlan) async -> [String] {
            var posted: [String] = []
            await plan.postEarlier(
                post: { posted += $0.emailIds },
                confirm: { helper.confirm($0) }
            )
            if let newest = plan.individual.first {
                helper.finish(announcing: newest)
                posted.append(newest.id)
            }
            return posted
        }

        func watermark() async throws -> TimeInterval? {
            try await database.reader.read { db in
                try Double.fetchOne(db, sql: "SELECT lastNotifiedReceivedAt FROM accounts")
            }.map { $0 - NotificationAnnouncementTests.start.timeIntervalSince1970 }
        }
    }

    private func withPhone(_ body: (Phone) async throws -> Void) async throws {
        let phone = try await Phone()
        do {
            try await body(phone)
        } catch {
            await phone.close()
            throw error
        }
        await phone.close()
    }

    @Test("Every new email of a batch is announced once, oldest first, and mail already there is not")
    func batchIsAnnouncedOnce() async throws {
        try await withPhone { phone in
            for (index, id) in ["a", "b", "c"].enumerated() { await phone.deliver(id, at: Double(index)) }
            await phone.deliver("seen", at: 5, read: true)

            let (helper, plan) = try await phone.push()
            #expect(plan.individual.map(\.id) == ["c", "b", "a"])
            #expect(await phone.announce(helper, plan) == ["a", "b", "c"])
            #expect(try await phone.watermark() == 2)

            #expect(try await phone.push().1.individual.isEmpty)
        }
    }

    @Test("Beyond the limit the oldest are summarised")
    func overTheLimitIsSummarised() async throws {
        try await withPhone { phone in
            for index in 1...12 { await phone.deliver("m\(index)", at: Double(index)) }
            let (helper, plan) = try await phone.push()
            #expect(plan.individual.map(\.id) == ["m12", "m11", "m10", "m9", "m8"])
            #expect(plan.earlier.first == .more(
                count: 7, emailIds: (1...7).reversed().map { "m\($0)" }, newest: plan.summarised[0]
            ))
            #expect(plan.earlier.count == 5)
            #expect(await phone.announce(helper, plan).count == 12)
            #expect(try await phone.push().1.individual.isEmpty)
        }
    }

    @Test("When the fetch is full the summary doesn't count")
    func truncatedFetchHasNoCount() async throws {
        try await withPhone { phone in
            for index in 1...12 { await phone.deliver("m\(index)", at: Double(index)) }
            let (helper, plan) = try await phone.push(fetchLimit: 8)
            #expect(plan.hasUnknownMore)
            #expect(plan.earlier.first == .more(count: nil, emailIds: ["m7", "m6", "m5"], newest: plan.summarised[0]))
            await phone.announce(helper, plan)
            // What lies beyond the fetch was summarised, so it is not announced later.
            #expect(try await phone.push(fetchLimit: 8).1.individual.isEmpty)
        }
    }

    @Test("An overlapping run leaves alone what another is announcing, unless that one died")
    func overlappingRuns() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.deliver("b", at: 2)
            let (_, first) = try await phone.push()
            #expect(first.individual.count == 2)
            await phone.deliver("c", at: 3)
            let (second, plan) = try await phone.push()
            #expect(plan.individual.map(\.id) == ["c"])
            await phone.announce(second, plan)
            // Still owed, so the watermark goes no further than the oldest of them.
            #expect(try await phone.watermark() == 1)

            phone.clock.withLock { $0 += NotificationLedger.claimLifetime + 1 }
            #expect(try await phone.push().1.individual.map(\.id) == ["b", "a"])
        }
    }

    @Test("Running out of time half way loses nothing and repeats nothing")
    func expiryHalfWay() async throws {
        try await withPhone { phone in
            for index in 1...4 { await phone.deliver("m\(index)", at: Double(index)) }
            let (helper, plan) = try await phone.push()

            let posted = Mutex<[String]>([])
            await Task {
                await plan.postEarlier(
                    post: { announcement in
                        posted.withLock { $0 += announcement.emailIds }
                        withUnsafeCurrentTask { $0?.cancel() }
                    },
                    confirm: { helper.confirm($0) }
                )
            }.value
            #expect(posted.withLock { $0 } == ["m1"])
            helper.finish(announcing: plan.individual[0])
            #expect(try await phone.watermark() == 2)

            let (next, rest) = try await phone.push()
            #expect(rest.individual.map(\.id) == ["m3", "m2"])
            await phone.announce(next, rest)
            // Past all four, although the newest was recorded while older ones were owed.
            #expect(try await phone.watermark() == 4)
        }
    }

    @Test("Once time is up nothing more is written, and what is showing is not announced again")
    func nothingAfterExpiry() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.deliver("b", at: 2)
            let (helper, plan) = try await phone.push()
            helper.handleExpiration()
            helper.confirm(.email(plan.individual[1]))
            helper.finish(announcing: plan.individual[0])
            #expect(try await phone.watermark() == -60)
            let claimed = try await phone.database.reader.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notification_ledger WHERE claimedBy IS NOT NULL")
            }
            #expect(claimed == 2)

            // "b" was delivered all the same.
            phone.clock.withLock { $0 += NotificationLedger.claimLifetime + 1 }
            let shown = ShownNotifications(
                userInfos: [["accountId": "acc-test", "emailId": "b"], ["accountId": "other", "emailId": "a"]],
                accountId: "acc-test"
            )
            #expect(try await phone.push(shown: shown).1.individual.map(\.id) == ["a"])
        }
    }

    @Test("Mail covered by an uncounted summary never comes back")
    func truncatedSummaryIsFinal() async throws {
        try await withPhone { phone in
            for index in 1...12 { await phone.deliver("m\(index)", at: Double(index)) }
            let (helper, plan) = try await phone.push(fetchLimit: 8)
            await phone.announce(helper, plan)
            for index in 5...12 { await phone.deliver("m\(index)", at: Double(index), read: true) }
            #expect(try await phone.push(fetchLimit: 8).1.individual.isEmpty)
            await phone.deliver("new", at: 13)
            #expect(try await phone.push(fetchLimit: 8).1.individual.map(\.id) == ["new"])
        }
    }

    @Test("The watermark catches up once owed mail has been read elsewhere")
    func watermarkCatchesUp() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.deliver("b", at: 2000)
            let (helper, plan) = try await phone.push()
            helper.finish(announcing: plan.individual[0])
            #expect(try await phone.watermark() == 1)

            await phone.deliver("a", at: 1, read: true)
            _ = try await phone.push()
            #expect(try await phone.watermark() == 2000)
        }
    }

    @Test("Owed mail pushed out of the query by newer mail is still announced")
    func owedMailBeyondTheQuery() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            _ = try await phone.push()
            phone.clock.withLock { $0 += NotificationLedger.claimLifetime + 1 }
            for index in 1...4 { await phone.deliver("b\(index)", at: 700 + Double(index)) }

            let (helper, plan) = try await phone.push(fetchLimit: 4)
            #expect(plan.individual.map(\.id) == ["b4", "b3", "b2", "b1", "a"])
            await phone.announce(helper, plan)
            #expect(try await phone.watermark() == 704)
        }
    }

    @Test("Owed mail read meanwhile and beyond the query is dropped")
    func owedMailBeyondTheQueryAndRead() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            _ = try await phone.push()
            phone.clock.withLock { $0 += NotificationLedger.claimLifetime + 1 }
            await phone.deliver("a", at: 1, read: true)
            for index in 1...4 { await phone.deliver("b\(index)", at: 700 + Double(index)) }

            let (helper, plan) = try await phone.push(fetchLimit: 4)
            #expect(plan.individual.map(\.id) == ["b4", "b3", "b2", "b1"])
            await phone.announce(helper, plan)
            #expect(try await phone.watermark() == 704)
        }
    }

    @Test("A full query alone doesn't drop owed mail it didn't reach")
    func truncatedQueryKeepsOwedMail() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            _ = try await phone.push()
            let newer = EmailRecord(accountId: "acc-test", id: "c", threadId: "t", receivedAt: 2_000_000_000, subject: "")
            let owed = try await phone.database.writer.write { db in
                _ = try NotificationLedger.claim(
                    [newer], isTruncated: true, cachedIds: [], shown: ShownNotifications(),
                    accountId: "acc-test", claim: "next",
                    now: NotificationAnnouncementTests.start.timeIntervalSince1970 + 100, in: db
                )
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notification_ledger WHERE emailId = 'a'")
            }
            #expect(owed == 1)
        }
    }

    @Test("The content handler is called once, after the record is written and the database closed")
    func delivery() {
        let events = Events()
        let delivery = events.delivery()
        let improved = delivery.improve(to: "newest", record: { events.write("record") })
        #expect(improved)
        delivery.deliver("newest")
        delivery.timeIsUp()
        delivery.deliver()
        #expect(events.all == ["record", "close", "handler newest", "close"])
        let tooLate = !delivery.improve(to: "late", record: {})
        #expect(tooLate)
    }

    @Test("Time running out before the final write stops it, and still delivers the best content")
    func expiryBeforeDelivery() {
        let events = Events()
        let delivery = events.delivery()
        _ = delivery.improve(to: "newest", record: { events.write("record") })
        delivery.timeIsUp()
        delivery.deliver()
        delivery.deliver("other")
        #expect(events.all == ["close", "close", "handler newest"])
    }

    @Test("Time running out during the final write interrupts it, and delivers once")
    func expiryDuringDelivery() {
        let events = Events()
        let delivery = events.delivery()
        _ = delivery.improve(to: "newest", record: {
            delivery.timeIsUp()
            delivery.deliver()
            events.write("record")
        })
        delivery.deliver()
        #expect(events.all == ["close", "close", "handler newest"])
    }

    @Test("A gate set after time ran out is closed at once")
    func lateGate() {
        let events = Events()
        let delivery = NotificationDelivery<String>(content: "placeholder") { _ in }
        delivery.timeIsUp()
        delivery.setDatabaseGate { events.close() }
        #expect(events.all == ["close"])
    }

    /// Stands in for the database and the content handler.
    private final class Events: Sendable {
        private let state = Mutex((all: [String](), isClosed: false))
        var all: [String] { state.withLock { $0.all } }

        func write(_ name: String) {
            state.withLock { if !$0.isClosed { $0.all.append(name) } }
        }

        func close() {
            state.withLock {
                $0.all.append("close")
                $0.isClosed = true
            }
        }

        func delivery() -> NotificationDelivery<String> {
            let delivery = NotificationDelivery<String>(content: "placeholder") { content in
                self.state.withLock { $0.all.append("handler \(content)") }
            }
            delivery.setDatabaseGate { self.close() }
            return delivery
        }
    }

    @Test("Without the ledger, what is showing or summarised is not announced again")
    func withoutLedger() {
        let emails = (1...8).map {
            EmailRecord(accountId: "acc", id: "m\($0)", threadId: "t\($0)", receivedAt: Double($0), subject: "")
        }
        var userInfos: [[AnyHashable: Any]] = (4...8).map { ["accountId": "acc", "emailId": "m\($0)"] }
        userInfos.append(["accountId": "acc", "openInbox": "1", "cutoff": 3.0])
        let shown = ShownNotifications(userInfos: userInfos, accountId: "acc")
        let newer = EmailRecord(accountId: "acc", id: "m9", threadId: "t9", receivedAt: 9, subject: "")

        let plan = NotificationPlan.withoutLedger(emails + [newer], isTruncated: true, shown: shown)
        #expect(plan.individual.map(\.id) == ["m9"])
        #expect(plan.earlier.isEmpty)
    }

    @Test("Mail announced without the ledger is recorded from what is showing")
    func showingMailIsRecorded() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.deliver("b", at: 2)
            let shown = ShownNotifications(
                userInfos: [
                    ["accountId": "acc-test", "emailId": "b"],
                    ["accountId": "acc-test", "cutoff": NotificationAnnouncementTests.start.timeIntervalSince1970 + 1],
                ],
                accountId: "acc-test"
            )
            let first = try await phone.push(shown: shown).1
            #expect(first.individual.isEmpty)
            // Still so once the notifications are cleared.
            let second = try await phone.push().1
            #expect(second.individual.isEmpty)
        }
    }

    @Test("A summary and an email keep their identifiers from one push to the next")
    func stableIdentifiers() {
        let email = EmailRecord(accountId: "acc", id: "m1", threadId: "t1", receivedAt: 1, subject: "")
        let other = EmailRecord(accountId: "acc", id: "m2", threadId: "t2", receivedAt: 2, subject: "")
        #expect(
            NotificationPlan.identifier(of: .more(count: 1, emailIds: ["m1"], newest: email), accountId: "acc")
                == NotificationPlan.identifier(of: .more(count: 2, emailIds: ["m2", "m1"], newest: other), accountId: "acc")
        )
        #expect(
            NotificationPlan.identifier(of: .email(email), accountId: "acc")
                == NotificationPlan.identifier(emailId: "m1", accountId: "acc")
        )
    }

    @Test("Nothing is announced before the first sync has finished")
    func beforeFirstSync() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            try await phone.database.writer.write { db in
                try db.execute(sql: "UPDATE accounts SET lastNotifiedReceivedAt = NULL, lastFullSyncAt = NULL")
            }
            #expect(try await phone.push().1.individual.isEmpty)
            #expect(try await phone.watermark() == nil)
        }
    }

    @Test("Bodies are downloaded only for mail about to be shown")
    func bodiesOnlyForNewMail() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            let (helper, plan) = try await phone.push()
            await phone.announce(helper, plan)

            await phone.deliver("b", at: 2)
            let asked = Mutex<[JSONValue]>([])
            await phone.backend.setCustomMethodHandler { call, _ in
                if call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil,
                   let ids = call.arguments["ids"] {
                    asked.withLock { $0.append(ids) }
                }
                return nil
            }
            _ = try await phone.push()
            // "old" and "a" are still unread and within reach.
            #expect(asked.withLock { $0 } == [.array([.string("b")])])
        }
    }

    @Test("A post that fails is tried again at the next push")
    func failedPost() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.deliver("b", at: 2)
            let (helper, plan) = try await phone.push()
            await plan.postEarlier(post: { _ in throw CocoaError(.featureUnsupported) }, confirm: { helper.confirm($0) })
            helper.finish(announcing: plan.individual[0])
            #expect(try await phone.push().1.individual.map(\.id) == ["a"])
        }
    }

    @Test("Owed mail that is read before the next push is dropped")
    func owedMailReadMeanwhile() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.deliver("b", at: 2)
            let (helper, plan) = try await phone.push()
            helper.finish(announcing: plan.individual[0])

            await phone.deliver("a", at: 1, read: true)
            #expect(try await phone.push().1.individual.isEmpty)
            await phone.deliver("c", at: 3)
            let (next, later) = try await phone.push()
            #expect(later.individual.map(\.id) == ["c"])
            await phone.announce(next, later)
            #expect(try await phone.watermark() == 3)
        }
    }

    @Test("Equal and slightly older receivedAt are announced; long past mail is not")
    func lateArrivals() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 100)
            let (first, plan) = try await phone.push()
            await phone.announce(first, plan)

            await phone.deliver("same", at: 100)
            await phone.deliver("late", at: 99)
            await phone.deliver("imported", at: 100 - NotificationLedger.lateArrivalGrace - 1)
            let (second, next) = try await phone.push()
            #expect(next.individual.map(\.id) == ["same", "late"])
            await phone.announce(second, next)
            #expect(try await phone.watermark() == 100)
        }
    }

    @Test("Slow bodies don't hold up the announcement")
    func slowBodyFetch() async throws {
        try await withPhone { phone in
            await phone.deliver("a", at: 1)
            await phone.backend.setCustomMethodHandler { call, _ in
                if call.name == "Email/get", call.arguments["fetchHTMLBodyValues"] != nil {
                    try? await Task.sleep(for: .seconds(3))
                }
                return nil
            }
            let now = NotificationAnnouncementTests.start
            let helper = NSESyncHelper(
                accountId: "acc-test", client: phone.client,
                configuration: SyncEngineConfiguration(nseBodyFetchTimeout: .milliseconds(100), now: { now })
            )
            let began = ContinuousClock.now
            let plan = try await helper.syncNewInboxMessages(using: phone.database).plan
            #expect(plan.individual.map(\.id) == ["a"])
            #expect(ContinuousClock.now - began < .seconds(2))
        }
    }
}
