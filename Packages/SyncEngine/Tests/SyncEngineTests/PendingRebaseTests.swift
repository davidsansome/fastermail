import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// Everything done over: all pending changes applied to all their mail one after another, and every thread
/// summary deleted and inserted again. What is stored must always be what this makes of it.
private enum FromScratch {
    static let account = "acc-test"

    /// `outdone`: by mutation id, the emails and mailboxes for which it no longer holds.
    static func redo(except outdone: [String: Set<String>], in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM pending_mutations WHERE state <> 'failed' ORDER BY rowid")
        for (index, row) in rows.enumerated() {
            // Mail that a deletion spared, as it was also elsewhere, and that was then moved to where it was being
            // deleted from: done over, the deletion would take it.
            let sources = StorageJSON.decode(EmailDestroyPayload.self, from: row["payloadJson"])?.fromMailboxIds ?? []
            let movedLater = Set(rows[index...].compactMap { StorageJSON.decode(EmailPatchPayload.self, from: $0["payloadJson"]) }
                .filter { patch in sources.contains { patch.patches["mailboxIds/\($0)"] == .bool(true) } }
                .flatMap(\.emailIds))
            try reapply(
                MutationType(rawValue: row["mutationType"]), payload: row["payloadJson"],
                without: outdone[row["id"]] ?? [], sparing: movedLater, in: db
            )
        }
        try db.execute(sql: "DELETE FROM thread_mailbox_summaries")
        for thread in try String.fetchAll(db, sql: "SELECT DISTINCT threadId FROM emails") {
            try summarize(thread, in: db)
        }
    }

    private static func mapped(_ id: String, _ type: String, in db: Database) throws -> String {
        try String.fetchOne(
            db, sql: "SELECT serverId FROM id_mappings WHERE entityType = ? AND clientId = ?", arguments: [type, id]
        ) ?? id
    }

    private static func reapply(_ type: MutationType?, payload: String, without outdone: Set<String>, sparing spared: Set<String>, in db: Database) throws {
        func email(_ rawId: String, _ change: (inout [String: Bool], inout Set<String>) -> Bool) throws {
            let id = try mapped(rawId, "Email", in: db)
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM emails WHERE id = ?", arguments: [id]) else { return }
            var keywords = StorageJSON.parseKeywords(from: row["keywordsJson"])
            var boxes = StorageJSON.parseMailboxIDs(from: row["mailboxIdsJson"])
            let stays = change(&keywords, &boxes)
            try db.execute(sql: "DELETE FROM email_mailboxes WHERE emailId = ?", arguments: [id])
            guard stays else {
                try db.execute(sql: "DELETE FROM emails WHERE id = ?", arguments: [id])
                return
            }
            try db.execute(sql: "UPDATE emails SET keywordsJson = ?, mailboxIdsJson = ? WHERE id = ?", arguments: [
                StorageJSON.encode(keywords), StorageJSON.encode(Dictionary(uniqueKeysWithValues: boxes.map { ($0, true) })), id,
            ])
            for box in boxes {
                try db.execute(
                    sql: "INSERT INTO email_mailboxes VALUES (?, ?, ?, ?)",
                    arguments: [account, id, box, row["receivedAt"] as Double]
                )
            }
        }

        switch type {
        case .emailPatch:
            let payload = try #require(StorageJSON.decode(EmailPatchPayload.self, from: payload))
            for id in payload.emailIds where !outdone.contains(id) {
                try email(id) { keywords, boxes in
                    for (path, value) in payload.patches {
                        let name = String(path.split(separator: "/")[1])
                        if path.hasPrefix("keywords/") {
                            keywords[name] = value == .bool(true) ? true : nil
                        } else {
                            let box = (try? mapped(name, "Mailbox", in: db)) ?? name
                            if value == .bool(true) { boxes.insert(box) } else { boxes.remove(box) }
                        }
                    }
                    return true
                }
            }
        case .emailDestroy:
            let payload = try #require(StorageJSON.decode(EmailDestroyPayload.self, from: payload))
            for id in payload.emailIds where !outdone.contains(id) && !spared.contains(id) {
                try email(id) { _, boxes in
                    defer { boxes.subtract(payload.fromMailboxIds ?? []) }
                    return boxes.isEmpty || !boxes.isSubset(of: payload.fromMailboxIds ?? [])
                }
            }
            for id in payload.sparedIds ?? [] where !outdone.contains(id) {
                try email(id) { _, boxes in
                    boxes.subtract(payload.fromMailboxIds ?? [])
                    return true
                }
            }
        case .mailboxCreate:
            let payload = try #require(StorageJSON.decode(MailboxCreatePayload.self, from: payload))
            if try mapped(payload.clientId, "Mailbox", in: db) == payload.clientId {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO mailboxes (accountId, id, name, parentId) VALUES (?, ?, ?, ?)",
                    arguments: [account, payload.clientId, payload.name, payload.parentId]
                )
            }
        case .mailboxUpdate:
            let payload = try #require(StorageJSON.decode(MailboxUpdatePayload.self, from: payload))
            let id = try mapped(payload.mailboxId, "Mailbox", in: db)
            if outdone.contains(id) { return }
            if case .string(let name) = payload.patches["name"] {
                try db.execute(sql: "UPDATE mailboxes SET name = ? WHERE id = ?", arguments: [name, id])
            }
            if let parent = payload.patches["parentId"] {
                let parentId = try parent.stringValue.map { try mapped($0, "Mailbox", in: db) }
                try db.execute(sql: "UPDATE mailboxes SET parentId = ? WHERE id = ?", arguments: [parentId, id])
            }
        case .mailboxDestroy:
            let payload = try #require(StorageJSON.decode(MailboxDestroyPayload.self, from: payload))
            try db.execute(
                sql: "DELETE FROM mailboxes WHERE id = ?", arguments: [try mapped(payload.mailboxId, "Mailbox", in: db)]
            )
        default:
            break
        }
    }

    private static func summarize(_ threadId: String, in db: Database) throws {
        let bins = try Set(String.fetchAll(db, sql: "SELECT id FROM mailboxes WHERE LOWER(role) IN ('trash', 'junk')"))
        let emails = try EmailRecord.fetchAll(
            db, sql: "SELECT * FROM emails WHERE threadId = ? ORDER BY receivedAt, rowid", arguments: [threadId]
        )
        let active = emails.filter { $0.parsedMailboxIds.isDisjoint(with: bins) }
        let labels = Set(active.flatMap(\.parsedMailboxIds)).sorted()
        func insert(_ mailboxId: String, _ subset: [EmailRecord], labels: [String]) throws {
            guard let latest = subset.last else { return }
            var senders: [EmailAddressValue] = []
            for sender in subset.flatMap({ StorageJSON.parseAddresses(from: $0.fromJson) })
            where !senders.contains(where: { $0.email.lowercased() == sender.email.lowercased() }) {
                senders.append(sender)
            }
            let unread = subset.count { $0.parsedKeywords["$seen"] != true }
            try ThreadMailboxSummaryRecord(
                accountId: account, mailboxId: mailboxId, threadId: threadId, latestReceivedAt: latest.receivedAt,
                latestEmailId: latest.id, subject: latest.subject, preview: latest.preview,
                participantsJson: StorageJSON.encode(senders), messageCount: subset.count, unreadCount: unread,
                isUnread: unread > 0, isPinned: subset.contains { $0.parsedKeywords["$flagged"] == true },
                hasAttachment: subset.contains(where: \.hasAttachment), mailboxIdsJson: StorageJSON.encode(labels)
            ).insert(db)
        }
        for mailboxId in Set(emails.flatMap(\.parsedMailboxIds)) {
            let isBin = bins.contains(mailboxId)
            try insert(
                mailboxId, (isBin ? emails : active).filter { $0.parsedMailboxIds.contains(mailboxId) },
                labels: isBin ? [mailboxId] : labels
            )
        }
        if active.contains(where: { $0.parsedKeywords["$seen"] != true }) { try insert("smart:unread", active, labels: labels) }
        if active.contains(where: { $0.parsedKeywords["$flagged"] == true }) { try insert("smart:pinned", active, labels: labels) }
        if active.contains(where: \.hasAttachment) { try insert("smart:attachments", active, labels: labels) }
    }

    /// All rows of the tables that pending changes reach.
    static func contents(of db: Database) throws -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for table in ["emails", "email_mailboxes", "thread_mailbox_summaries", "mailboxes", "pending_mutations"] {
            result[table] = try Set(Row.fetchAll(db, sql: "SELECT * FROM \(table)").map(\.description))
        }
        return result
    }
}

/// After each commit, copies the database and does everything over there.
private final class EveryCommit: TransactionObserver, Sendable {
    let differences = Mutex<[String]>([])
    /// The emails or mailbox of each pending change, in order, as of the last commit.
    private let pending = Mutex<[(id: String, objects: Set<String>)]>([])
    /// Once a later change to an email or mailbox is done with (refused, say), the earlier one that the server is known to
    /// have doesn't come back by itself: it waits for the server's version. Doing everything over
    /// would show the older state meanwhile.
    private let outdone = Mutex<[String: Set<String>]>([:])

    private func noteOutdone(in db: Database) throws -> [String: Set<String>] {
        let now = try Row.fetchAll(db, sql: "SELECT * FROM pending_mutations WHERE state <> 'failed' ORDER BY rowid").map {
            let named = StorageJSON.decode(Named.self, from: $0["payloadJson"])
            let mailboxIds = try MutationOutbox.resolveMappedIds(
                accountId: FromScratch.account, entityType: .mailbox, ids: [named?.mailboxId].compactMap(\.self), in: db
            )
            return (id: $0["id"] as String, objects: Set((named?.emailIds ?? []) + (named?.sparedIds ?? [])).union(mailboxIds))
        }
        let before = pending.withLock { old in
            defer { old = now }
            return old
        }
        let current = Dictionary(uniqueKeysWithValues: now.map { ($0.id, $0.objects) })
        return outdone.withLock { outdone in
            for (index, change) in before.enumerated() {
                let finished = change.objects.subtracting(current[change.id] ?? [])
                for earlier in before[..<index] {
                    outdone[earlier.id, default: []].formUnion(earlier.objects.intersection(finished))
                }
            }
            return outdone
        }
    }

    private struct Named: Decodable {
        let emailIds: [String]?
        let sparedIds: [String]?
        let mailboxId: String?
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidRollback(_ db: Database) {}
    func databaseDidCommit(_ db: Database) {
        do {
            let outdone = try noteOutdone(in: db)
            let copy = try DatabaseQueue()
            try copy.inDatabase { try db.backup(to: $0) }
            try copy.write { db in
                let stored = try FromScratch.contents(of: db)
                try FromScratch.redo(except: outdone, in: db)
                let redone = try FromScratch.contents(of: db)
                for (table, rows) in stored where rows != redone[table] {
                    let missing = (redone[table] ?? []).subtracting(rows), extra = rows.subtracting(redone[table] ?? [])
                    let pending = try String.fetchAll(db, sql: """
                        SELECT state || ' ' || ifnull(ackedNewState, '') || ' ' || updatedAt || ' ' || payloadJson
                        FROM pending_mutations ORDER BY rowid
                    """)
                    let brief: (String) -> String = { row in
                        row.split(separator: " ").filter { !$0.hasSuffix(":NULL") && !$0.hasSuffix("\"[]\"") }.joined(separator: " ")
                    }
                    differences.withLock {
                        $0.append("""
                            \(table) has \(extra.map(brief))
                            from scratch \(missing.map(brief))
                            pending:\n\(pending.joined(separator: "\n"))
                            """)
                    }
                }
            }
        } catch {
            differences.withLock { $0.append("\(error)") }
        }
    }
}

@Suite("Pending changes stay on top of what syncs write")
struct PendingRebaseTests {
    private typealias Fixture = CountingFixture

    /// Counts the rows written to what lists and the sidebar show.
    private final class Writes: TransactionObserver, Sendable {
        let count = Mutex<[String: Int]>([:])

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            ["emails", "email_mailboxes", "thread_mailbox_summaries", "mailboxes"].contains(eventKind.tableName)
        }
        func databaseDidChange(with event: DatabaseEvent) { count.withLock { $0[event.tableName, default: 0] += 1 } }
        func databaseDidCommit(_ db: Database) {}
        func databaseDidRollback(_ db: Database) {}
        func reset() -> [String: Int] {
            count.withLock { count in
                defer { count = [:] }
                return count
            }
        }
    }

    @Test("With changes pending, a sync writes the mail it brings and nothing else", arguments: [false, true])
    func syncWritesOnlyWhatItBrings(isSent: Bool) async throws {
        let fixture = try await Fixture((0..<10).map {
            Fixture.email("e\($0)", thread: "t\($0)", in: ["mb-inbox"], isRead: false, age: Double(60 + $0))
        })
        let outbox = fixture.engine.outbox
        _ = try await outbox.archive(emailIds: ["e0", "e1", "e2"])
        _ = try await outbox.setPinned(emailIds: ["e3"], isPinned: true)
        // There and back: put back on top one after the other, these would write twice.
        _ = try await outbox.markRead(emailIds: ["e4"], isRead: true)
        _ = try await outbox.markRead(emailIds: ["e4"], isRead: false)
        _ = try await outbox.renameMailbox(mailboxId: "mb-work", newName: "Play")
        if isSent {
            // Accepted, in a state that no sync has reached.
            try await fixture.database.writer.write { db in
                try db.execute(sql: "UPDATE pending_mutations SET state = 'acked', ackedNewState = 'later', updatedAt = 1e12")
            }
        }
        // Its body fetches and indexing write to `emails` as well.
        await fixture.engine.stopBackgroundFetches()
        let writes = Writes()
        fixture.database.writer.add(transactionObserver: writes, extent: .databaseLifetime)

        try await fixture.sync()
        #expect(writes.reset() == [:])

        await fixture.backend.patchElsewhere("e9", ["keywords/$flagged": .bool(true)])
        try await fixture.sync()
        let written = writes.reset()
        #expect(written["emails"] == 1)
        #expect(written["thread_mailbox_summaries"] == 3) // Inbox and Unread changed, Pinned added
    }

    @Test("Mail that arrives after the change to it was queued arrives changed")
    func lateArrival() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-inbox"], isRead: false, age: 60)])
        _ = try await fixture.engine.outbox.archive(emailIds: ["e0"])
        try await fixture.database.writer.write { db in
            _ = try EmailRecord.deleteEmails(accountId: "acc-test", ids: ["e0"], in: db)
            try ThreadSummaryProjector().recompute(accountId: "acc-test", threadIds: ["t0"], in: db)
        }
        _ = try await fixture.engine.fetchEmailBody(emailId: "e0")
        let (email, listed) = try await fixture.database.reader.read { db in
            (
                try EmailRecord.fetchOne(db, sql: "SELECT * FROM emails WHERE id = 'e0'"),
                try String.fetchSet(db, sql: "SELECT mailboxId FROM thread_mailbox_summaries")
            )
        }
        #expect(email?.parsedMailboxIds.contains("mb-inbox") == false)
        #expect(!listed.contains("mb-inbox"))
        await fixture.engine.stopBackgroundFetches()
    }

    /// Runs a sync that asks for what `method` lists only after `work` is done.
    private func sync(
        _ fixture: Fixture, askingFor method: String = "Email/changes",
        after work: @escaping @Sendable (MockJMAPBackend) async throws -> Void
    ) async throws {
        await fixture.backend.setCustomMethodHandler { call, mock in
            guard call.name == method else { return nil }
            await mock.setCustomMethodHandler(nil)
            try await work(mock)
            return nil
        }
        try await fixture.sync()
    }

    private func stored(_ id: String, in fixture: Fixture) async throws -> [Set<String>] {
        let email = try await fixture.database.reader.read { db in
            try EmailRecord.fetchOne(db, sql: "SELECT * FROM emails WHERE id = ?", arguments: [id])
        }
        return [Set((email?.parsedKeywords ?? [:]).keys), email?.parsedMailboxIds ?? []]
    }

    private func mailboxName(_ id: String, in fixture: Fixture) async throws -> String? {
        try await fixture.database.reader.read { db in
            try String.fetchOne(db, sql: "SELECT name FROM mailboxes WHERE id = ?", arguments: [id])
        }
    }

    @Test("A sync that has the later of two sent changes doesn't bring the earlier one back")
    func earlierChangeGoesWithLater() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-inbox"], isRead: false, age: 60)])
        let outbox = fixture.engine.outbox
        try await sync(fixture) { _ in
            for isRead in [true, false] {
                _ = try await outbox.markRead(emailIds: ["e0"], isRead: isRead)
                try await fixture.flush()
            }
        }
        #expect(try await stored("e0", in: fixture) == [[], ["mb-inbox"]])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Nor when the later one was a deletion that spared the mail")
    func earlierChangeGoesWithSparingDeletion() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-work"], isRead: true, age: 60)])
        let outbox = fixture.engine.outbox
        try await sync(fixture) { _ in
            _ = try await outbox.addLabel(emailIds: ["e0"], mailboxId: "mb-trash")
            try await fixture.flush()
            _ = try await outbox.deletePermanently(emailIds: ["e0"], from: .mailbox("mb-trash"))
            try await fixture.flush()
        }
        #expect(try await stored("e0", in: fixture) == [["$seen"], ["mb-work"]])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Nor when the earlier one names a label by the ID it had before the server gave it one")
    func earlierChangeGoesWithLaterByOtherId() async throws {
        let fixture = try await Fixture([])
        let outbox = fixture.engine.outbox
        let made = try await outbox.createMailbox(name: "A", parentId: nil).mailbox.id
        _ = try await outbox.renameMailbox(mailboxId: made, newName: "B")
        let serverId = Mutex(made)
        try await sync(fixture, askingFor: "Mailbox/changes") { _ in
            try await fixture.flush()
            let id = try await fixture.database.reader.read { db in
                try MutationOutbox.resolveMappedId(accountId: "acc-test", entityType: .mailbox, id: made, in: db)
            }
            serverId.withLock { $0 = id }
            _ = try await outbox.renameMailbox(mailboxId: id, newName: "C")
            try await fixture.flush()
        }
        let id = serverId.withLock { $0 }
        #expect(id != made)
        #expect(try await mailboxName(id, in: fixture) == "C")
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("A change acknowledged without a state says nothing about earlier ones")
    func changeWithoutStateCarriesNothing() async throws {
        let database = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
        let left = try await database.writer.write { db in
            for (id, state, order) in [("earlier", "s1", 1), ("later", nil, 2)] as [(String, String?, Int64)] {
                var row = PendingMutationRecord(
                    accountId: "acc-test", id: id, mutationType: MutationType.emailPatch.rawValue, targetId: nil,
                    payloadJson: "{}", preRequestState: "s0", ackedNewState: state, state: .acked,
                    createdAt: 100, updatedAt: 100
                )
                row.ackedOrder = order
                row.sentAfter = order - 1
                try row.insert(db)
            }
            // Answered as before the earlier one.
            try MutationOutbox.pruneCaughtUpAckedMutations(
                accountId: "acc-test", dataType: .email, previousSyncState: "s0", currentSyncState: "s0",
                deltaRequestStartedAt: 200, in: db
            )
            return try String.fetchAll(db, sql: "SELECT id FROM pending_mutations")
        }
        #expect(left == ["earlier"])
    }

    @Test("What another client did after a sent change wins, though a sync heard of both before the change was confirmed")
    func laterChangeElsewhereWins() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-inbox"], isRead: false, age: 60)])
        let outbox = fixture.engine.outbox
        for method in ["Email/changes", "Mailbox/changes"] {
            try await sync(fixture, askingFor: method) { mock in
                _ = try await outbox.markRead(emailIds: ["e0"], isRead: true)
                _ = try await outbox.renameMailbox(mailboxId: "mb-work", newName: "Ours")
                try await fixture.flush()
                await mock.patchElsewhere("e0", ["keywords/$seen": .null])
                await mock.changeMailboxElsewhere("mb-work", name: "Theirs")
            }
            try await fixture.sync()
            try await fixture.engine.deltaSync.refreshStaleEmails()
            #expect(try await stored("e0", in: fixture) == [[], ["mb-inbox"]])
            #expect(try await mailboxName("mb-work", in: fixture) == "Theirs")
        }
        await fixture.engine.stopBackgroundFetches()
    }

    /// Sends what is queued. While the answer is on its way, `elsewhere` is done and a first sync brings both. A
    /// second one is answered before the changes are confirmed, but written after.
    private func flushConfirmedDuringSync(
        _ fixture: Fixture, after elsewhere: @escaping @Sendable (MockJMAPBackend) async throws -> Void
    ) async throws {
        let backend = fixture.backend
        let second = Mutex<Task<Void, any Error>?>(nil)
        await backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { $0.name.hasSuffix("/set") }) else { return }
            await backend.setResponseGate(nil)
            try await elsewhere(backend)
            try await fixture.sync()
            let isAnswered = Mutex(false)
            await backend.setResponseGate { request in
                guard request.methodCalls.contains(where: { $0.name == "Mailbox/changes" }) else { return }
                await backend.setResponseGate(nil)
                isAnswered.withLock { $0 = true }
                for _ in 0..<400 {
                    let unconfirmed = try await fixture.database.reader.read { db in
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state = 'inFlight'")
                    }
                    if unconfirmed == 0 { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            second.withLock { $0 = Task { try await fixture.sync() } }
            for _ in 0..<400 where !isAnswered.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await fixture.flush()
        await backend.setResponseGate(nil)
        try await second.withLock { $0 }?.value
    }

    @Test("Nor does a mailbox stay ours when the change is dropped on a page before the last, which doesn't list it")
    func laterChangeElsewhereWinsOverPages() async throws {
        let fixture = try await Fixture([])
        let outbox = fixture.engine.outbox
        await fixture.backend.listChangesExactly()
        await fixture.backend.setMostChanges(1)
        try await sync(fixture, askingFor: "Mailbox/changes") { mock in
            _ = try await outbox.renameMailbox(mailboxId: "mb-work", newName: "Ours")
            try await fixture.flush()
            await mock.changeMailboxElsewhere("mb-work", name: "Theirs")
            // Has the state of the second page, and so takes the first change with it.
            _ = try await outbox.renameMailbox(mailboxId: "mb-sent", newName: "Out")
            try await fixture.flush()
            await mock.changeMailboxElsewhere("mb-junk", name: "Third")
        }
        #expect(try await mailboxName("mb-work", in: fixture) == "Theirs")
        #expect(try await mailboxName("mb-sent", in: fixture) == "Out")
        #expect(try await mailboxName("mb-junk", in: fixture) == "Third")
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Nor when the change is confirmed between a sync's answer and its write")
    func laterChangeElsewhereWinsOverLateConfirmation() async throws {
        let fixture = try await Fixture([])
        await fixture.backend.listChangesExactly()
        _ = try await fixture.engine.outbox.renameMailbox(mailboxId: "mb-work", newName: "Ours")
        try await flushConfirmedDuringSync(fixture) { mock in
            await mock.changeMailboxElsewhere("mb-work", name: "Theirs")
        }
        let left = try await fixture.database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations")
        }
        #expect(left == 0, "Dropped by the second sync")
        #expect(try await mailboxName("mb-work", in: fixture) == "Theirs")
        await fixture.engine.stopBackgroundFetches()
    }

    /// Sends what is queued, with `elsewhere` done and synced before the answer is heard.
    private func flush(_ fixture: Fixture, hearingAfter elsewhere: @escaping @Sendable (MockJMAPBackend) async throws -> Void) async throws {
        let backend = fixture.backend
        await backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { $0.name.hasSuffix("/set") }) else { return }
            await backend.setResponseGate(nil)
            try await elsewhere(backend)
            try await fixture.sync()
        }
        try await fixture.flush()
        await backend.setResponseGate(nil)
    }

    @Test("A mailbox made here and deleted by another client goes, though no sync says so", arguments: [false, true])
    func mailboxMadeHereDeletedElsewhere(isRenamed: Bool) async throws {
        let fixture = try await Fixture([])
        await fixture.backend.listChangesExactly()
        let outbox = fixture.engine.outbox
        let made = try await outbox.createMailbox(name: "A", parentId: nil).mailbox.id
        try await fixture.flush()
        let id = try await fixture.database.reader.read { db in
            try MutationOutbox.resolveMappedId(accountId: "acc-test", entityType: .mailbox, id: made, in: db)
        }
        #expect(try await mailboxName(id, in: fixture) == "A")
        if isRenamed {
            _ = try await outbox.renameMailbox(mailboxId: id, newName: "B")
            try await flush(fixture) { mock in await mock.destroyMailboxElsewhere(id) }
        } else {
            await fixture.backend.destroyMailboxElsewhere(id)
        }
        try await fixture.sync()
        #expect(try await mailboxName(id, in: fixture) == nil)
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("A deletion put on top again leaves mail that a later change took out of its last mailbox")
    func deletionTwice() {
        var (keywords, boxes) = ([String: Bool](), Set(["mb-trash", "mb-work"]))
        let changes: [MutationOutbox.FlagChange] = [
            .leave(["mb-trash"]), .patch(keywords: [:], mailboxIds: ["mb-work": false]),
        ]
        for change in changes + changes {
            #expect(change.apply(to: &keywords, &boxes))
        }
        #expect(boxes == [])
    }

    @Test("Mail spared by a deletion is where another client then put it", arguments: [["mb-trash", "mb-work"], ["mb-trash"]])
    func sparedMailMovedElsewhere(to boxes: Set<String>) async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-trash", "mb-work"], isRead: true, age: 60)])
        _ = try await fixture.engine.outbox.deletePermanently(emailIds: ["e0"], from: .mailbox("mb-trash"))
        try await flush(fixture) { mock in
            await mock.patchElsewhere("e0", [
                "mailboxIds/mb-trash": .bool(true), "mailboxIds/mb-work": boxes.contains("mb-work") ? .bool(true) : .null,
            ])
        }
        try await fixture.sync()
        try await fixture.engine.deltaSync.refreshStaleEmails()
        #expect(try await stored("e0", in: fixture) == [["$seen"], boxes])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Also when the deletion goes on after that, in another request")
    func sparedMailMovedElsewhereBetweenRequests() async throws {
        let fixture = try await Fixture((0..<2).map {
            Fixture.email("e\($0)", thread: "t\($0)", in: ["mb-trash", "mb-work"], isRead: true, age: 60)
        }, maxObjectsInGet: 1)
        _ = try await fixture.engine.outbox.deletePermanently(emailIds: ["e0", "e1"], from: .mailbox("mb-trash"))
        let first = Mutex<String?>(nil)
        try await flush(fixture) { mock in
            let id = await mock.emails.values.first { $0.mailboxIds?["mb-trash"] != true }!.id
            first.withLock { $0 = id }
            await mock.patchElsewhere(id, ["mailboxIds/mb-trash": .bool(true)])
        }
        try await fixture.sync()
        try await fixture.engine.deltaSync.refreshStaleEmails()
        let id = try #require(first.withLock { $0 })
        #expect(try await stored(id, in: fixture) == [["$seen"], ["mb-trash", "mb-work"]])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("What is gone from the server goes when a refused change to it has it fetched again")
    func refusedChangeToWhatIsGone() async throws {
        let fixture = try await Fixture([])
        let (backend, outbox) = (fixture.backend, fixture.engine.outbox)
        await backend.listChangesExactly()
        let made = try await outbox.createMailbox(name: "A", parentId: nil).mailbox.id
        try await fixture.flush()
        let id = try await fixture.database.reader.read { db in
            try MutationOutbox.resolveMappedId(accountId: "acc-test", entityType: .mailbox, id: made, in: db)
        }
        // Stored ahead of any sync, like the mailbox.
        await backend.deliver(Fixture.email("n0", thread: "t0", in: ["mb-inbox"], age: 1))
        _ = try await fixture.engine.fetchEmailBody(emailId: "n0")
        await backend.destroyMailboxElsewhere(id)
        await backend.destroyElsewhere("n0")

        _ = try await outbox.renameMailbox(mailboxId: id, newName: "B")
        await backend.refuseNextChange()
        try await fixture.flush()
        #expect(try await mailboxName(id, in: fixture) == nil)

        _ = try await outbox.markRead(emailIds: ["n0"], isRead: true)
        await backend.refuseNextChange()
        try await fixture.flush()
        let isStored = try await fixture.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: "n0", in: db) != nil
        }
        #expect(!isStored)
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Mail spared by a deletion doesn't show up again in what it left")
    func sparedMailStaysOut() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-trash", "mb-work"], isRead: false, age: 60)])
        let backend = fixture.backend
        await backend.patchElsewhere("e0", ["keywords/$seen": .bool(true)])
        // The sync has the email from before the deletion, and writes it after.
        await backend.setResponseGate { request in
            guard request.methodCalls.contains(where: { $0.name == "Email/get" }) else { return }
            await backend.setResponseGate(nil)
            _ = try await fixture.engine.outbox.deletePermanently(emailIds: ["e0"], from: .mailbox("mb-trash"))
            try await fixture.flush()
        }
        let check = EveryCommit()
        fixture.database.writer.add(transactionObserver: check, extent: .databaseLifetime)
        try await fixture.sync()
        #expect(try await stored("e0", in: fixture) == [["$seen"], ["mb-work"]])
        #expect(check.differences.withLock { $0 } == [])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("A mailbox fetched again after a refused change, and Trash by now, has its mail listed anew")
    func refusedChangeBringsNewBin() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-work", "mb-archive"], isRead: false, age: 60)])
        let check = EveryCommit()
        fixture.database.writer.add(transactionObserver: check, extent: .databaseLifetime)
        await fixture.backend.moveRoleElsewhere(.trash, to: "mb-work")
        _ = try await fixture.engine.outbox.renameMailbox(mailboxId: "mb-work", newName: "Refused")
        await fixture.backend.refuseNextChange()
        try await fixture.flush()
        let role = try await fixture.database.reader.read { db in
            try String.fetchOne(db, sql: "SELECT role FROM mailboxes WHERE id = 'mb-work'")
        }
        #expect(role == "trash", "Not fetched again")
        #expect(check.differences.withLock { $0 } == [])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("A change naming mail by the ID it had before the server gave it one updates the lists")
    func mappedIdUpdatesLists() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-inbox"], isRead: false, age: 60)])
        try await fixture.database.writer.write { db in
            try IDMappingRecord(
                accountId: "acc-test", entityType: IDMappingEntityType.email.rawValue, clientId: "c-e0", serverId: "e0",
                createdAt: 0
            ).insert(db)
        }
        let check = EveryCommit()
        fixture.database.writer.add(transactionObserver: check, extent: .databaseLifetime)
        _ = try await fixture.engine.outbox.markRead(emailIds: ["c-e0"], isRead: true)
        _ = try await fixture.engine.outbox.moveToMailbox(emailIds: ["c-e0"], toMailboxId: "mb-work", fromMailboxId: "mb-inbox")
        #expect(try await stored("e0", in: fixture) == [["$seen"], ["mb-work"]])
        #expect(check.differences.withLock { $0 } == [])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Deleting a label that has become Trash elsewhere lists its mail anew")
    func binDeletedHere() async throws {
        let fixture = try await Fixture([Fixture.email("e0", thread: "t0", in: ["mb-work", "mb-archive"], isRead: false, age: 60)])
        await fixture.backend.moveRoleElsewhere(.trash, to: "mb-work")
        try await fixture.sync()
        let check = EveryCommit()
        fixture.database.writer.add(transactionObserver: check, extent: .databaseLifetime)
        _ = try await fixture.engine.outbox.deleteMailbox(mailboxId: "mb-work")
        #expect(check.differences.withLock { $0 } == [])
        await fixture.engine.stopBackgroundFetches()
    }

    enum BinChange: CaseIterable { case moved, taken, destroyed, given }

    @Test("When Trash or Spam becomes another mailbox, all mail in either is listed anew", arguments: BinChange.allCases, [false, true])
    func binsChange(_ change: BinChange, isResync: Bool) async throws {
        let fixture = try await Fixture(["mb-trash", "mb-work"].enumerated().map { i, box in
            Fixture.email("e\(i)", thread: "t\(i)", in: [box, "mb-archive"], isRead: false, age: 60)
        })
        let backend = fixture.backend
        await backend.listChangesExactly()
        if change == .given {
            await backend.moveRoleElsewhere(.trash, to: nil)
            try await fixture.sync()
        }
        let summaries = { @Sendable in
            try await fixture.database.reader.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM thread_mailbox_summaries ORDER BY mailboxId, threadId").map(\.description)
            }
        }
        let before = try await summaries()
        let check = EveryCommit()
        fixture.database.writer.add(transactionObserver: check, extent: .databaseLifetime)
        switch change {
        case .moved, .given: await backend.moveRoleElsewhere(.trash, to: "mb-work")
        case .taken: await backend.moveRoleElsewhere(.trash, to: nil)
        case .destroyed:
            await backend.removeMailbox("mb-trash")
            await backend.changeMailboxElsewhere("mb-sent", name: "Out")
        }
        if isResync {
            await backend.setCannotCalculateChanges(["Mailbox/changes"])
        }
        try await fixture.sync()
        #expect(try await summaries() != before)
        #expect(check.differences.withLock { $0 } == [])
        await fixture.engine.stopBackgroundFetches()
    }

    @Test("Every commit of any history leaves what doing everything over would", arguments: seeds)
    func randomHistory(seed: Int) async throws {
        var random = SeededGenerator(seed: UInt64(seed))
        let fixture = try await Fixture((0..<24).map { i in
            Fixture.email(
                "e\(i)", thread: "t\(Int.random(in: 0..<12, using: &random))",
                in: [Fixture.mailboxIds.randomElement(using: &random)!], isRead: Bool.random(using: &random),
                age: Int.random(in: 0..<4, using: &random) == 0 ? 200 * 86_400 : Double(60 + i)
            )
        }, maxObjectsInGet: seed % 4 == 0 ? 2 : 50)
        let (backend, outbox) = (fixture.backend, fixture.engine.outbox)
        await backend.listChangesExactly()
        await backend.setMostChanges([1, 2, 100].randomElement(using: &random)!)
        let check = EveryCommit()
        fixture.database.writer.add(transactionObserver: check, extent: .databaseLifetime)
        var history: [String] = []
        var labels = ["mb-work"]
        var count = 0

        for _ in 0..<35 {
            count += 1
            let ids = Array(try await fixture.stored().shuffled(using: &random).prefix(Int.random(in: 1...3, using: &random)))
            // By the server's ID once there is one, as the app names them.
            labels = try await fixture.database.reader.read { [labels] db in
                try MutationOutbox.resolveMappedIds(accountId: "acc-test", entityType: .mailbox, ids: labels, in: db)
            }
            let boxes = try await fixture.database.reader.read { db in
                try String.fetchAll(db, sql: "SELECT id FROM mailboxes ORDER BY name, id")
            }
            let box = boxes.randomElement(using: &random)!
            let serverBoxes = await backend.mailboxes.keys.sorted()
            let serverBox = serverBoxes.randomElement(using: &random)!
            let label = labels.randomElement(using: &random)!
            let on = Bool.random(using: &random)
            let onServer = await backend.emails.keys.sorted().randomElement(using: &random)!
            let step = Int.random(in: 0..<43, using: &random)
            history.append("\(step) \(ids) \(box) \(label) \(on) \(onServer)")
            // Actions the app refuses are part of a history too.
            switch step {
            case 0: _ = try? await outbox.markRead(emailIds: ids, isRead: on)
            case 1: _ = try? await outbox.setPinned(emailIds: ids, isPinned: on)
            case 2: _ = try? await outbox.archive(emailIds: ids)
            case 3: _ = try? await outbox.moveToMailbox(emailIds: ids, toMailboxId: box, fromMailboxId: nil)
            case 4: _ = on
                ? try? await outbox.addLabel(emailIds: ids, mailboxId: label)
                : try? await outbox.removeLabel(emailIds: ids, mailboxId: label).first
            case 5: _ = try? await outbox.reportSpam(emailIds: ids)
            case 6: _ = try? await outbox.deletePermanently(emailIds: ids, from: .trashAndSpam)
            case 7: _ = try? await outbox.emptyMailbox(mailboxId: "mb-trash")
            case 8:
                labels.append(try await outbox.createMailbox(name: "L\(count)", parentId: on ? label : nil).mailbox.id)
            case 9: _ = try? await outbox.renameMailbox(mailboxId: label, newName: "R\(count)")
            case 10:
                let parent = labels.randomElement(using: &random)!
                _ = try? await outbox.updateMailboxParent(mailboxId: label, parentId: on && parent != label ? parent : nil)
            case 11:
                if labels.count > 1, label != "mb-work" {
                    _ = try? await outbox.deleteMailbox(mailboxId: label)
                    labels.removeAll { $0 == label }
                }
            case 12, 13, 14: try await fixture.flush()
            case 15, 16: _ = try? await fixture.sync()
            case 17:
                switch Int.random(in: 0..<3, using: &random) {
                case 0: await backend.setCommitThenDropNext(true)
                case 1: await backend.setDropNextBeforeCommit(true)
                default: await backend.refuseNextChange()
                }
                _ = try? await fixture.flush()
            case 18:
                await backend.deliver(Fixture.email(
                    "n\(count)", thread: "t\(Int.random(in: 0..<16, using: &random))",
                    in: [serverBox], age: 1
                ))
            case 19: await backend.patchElsewhere(onServer, ["keywords/$seen": on ? .bool(true) : .null])
            case 20:
                let old = await backend.emails[onServer]?.mailboxIds ?? [:]
                var patches = Dictionary(uniqueKeysWithValues: old.keys.map { ("mailboxIds/\($0)", JSONValue.null) })
                patches["mailboxIds/\(serverBox)"] = .bool(true)
                await backend.patchElsewhere(onServer, patches)
            case 21: await backend.destroyElsewhere(onServer)
            case 22: await backend.changeMailboxElsewhere("mb-work", name: "S\(count)")
            case 23:
                // Mail the phone doesn't have: opened from a search, or by scrolling down.
                if on {
                    _ = try? await fixture.engine.fetchEmailBody(emailId: onServer)
                } else {
                    _ = try? await fixture.engine.deltaSync.loadOlderMail(inMailbox: box)
                }
            case 24:
                await backend.setCannotCalculateChanges(["Email/changes", "Mailbox/changes"])
                _ = try? await fixture.sync()
                await backend.setCannotCalculateChanges([])
                _ = try? await fixture.engine.deltaSync.refreshStaleEmails()
            case 25:
                // Another client gives Trash's or Spam's role to another mailbox, takes it away, or deletes the mailbox.
                let role: MailboxRole = on ? .trash : .junk
                switch Int.random(in: 0..<4, using: &random) {
                case 0: await backend.moveRoleElsewhere(role, to: nil)
                case 1:
                    if let old = await backend.mailboxes.values.first(where: { $0.role == role })?.id {
                        await backend.destroyMailboxElsewhere(old)
                    }
                case 2 where !["mb-inbox", "mb-archive", "mb-sent"].contains(serverBox):
                    await backend.moveRoleElsewhere(role, to: serverBox)
                default: await backend.moveRoleElsewhere(role, to: "mb-\(role.rawValue)")
                }
            case 26: await push(to: fixture)
            case 27, 28, 29, 30, 31, 32:
                // A sync whose answer already has what is done and sent while it is on its way, several times over.
                let trash = await backend.mailboxes.values.first { $0.role == .trash }?.id ?? box
                let method = Int.random(in: 0..<3, using: &random) == 0 ? "Mailbox/changes" : "Email/changes"
                let (pushes, reverts) = (Int.random(in: 0..<4, using: &random) == 0, Int.random(in: 0..<3, using: &random) == 0)
                let isDone = Mutex(false), isFinished = Mutex(false)
                await backend.setCustomMethodHandler { [labels] call, mock in
                    guard call.name == method, !isDone.withLock({ $0 }) else { return nil }
                    isDone.withLock { $0 = true }
                    defer { isFinished.withLock { $0 = true } }
                    await mock.setCustomMethodHandler(nil)
                    try? await fixture.flush()
                    switch step {
                    case 27: break
                    case 28:
                        _ = try? await outbox.markRead(emailIds: ids, isRead: on)
                        try? await fixture.flush()
                        _ = try? await outbox.markRead(emailIds: Array(ids.prefix(2)), isRead: !on)
                    case 29:
                        // Filed in Trash as well, and spared for it when deleted from there.
                        _ = try? await outbox.addLabel(emailIds: ids, mailboxId: trash)
                        try? await fixture.flush()
                        _ = try? await outbox.deletePermanently(emailIds: ids, from: .mailbox(trash))
                    case 30:
                        // Spared for what another client did.
                        _ = try? await outbox.moveToMailbox(emailIds: ids, toMailboxId: trash, fromMailboxId: nil)
                        try? await fixture.flush()
                        await mock.patchElsewhere(ids.first ?? "", ["mailboxIds/mb-work": .bool(true)])
                        _ = try? await outbox.deletePermanently(emailIds: ids, from: .mailbox(trash))
                    case 31:
                        // By the ID it had when it was made, then by the server's.
                        guard let made = try? await outbox.createMailbox(name: "O\(ids)", parentId: nil).mailbox.id else { break }
                        _ = try? await outbox.renameMailbox(mailboxId: made, newName: "P")
                        _ = try? await outbox.addLabel(emailIds: ids, mailboxId: made)
                        try? await fixture.flush()
                        let id = (try? await fixture.database.reader.read { db in
                            try MutationOutbox.resolveMappedId(accountId: "acc-test", entityType: .mailbox, id: made, in: db)
                        }) ?? made
                        _ = try? await outbox.renameMailbox(mailboxId: id, newName: "Q")
                        _ = try? await outbox.removeLabel(emailIds: Array(ids.prefix(1)), mailboxId: on ? id : made)
                    default:
                        _ = try? await outbox.renameMailbox(mailboxId: label, newName: "T")
                        try? await fixture.flush()
                        _ = try? await outbox.updateMailboxParent(mailboxId: label, parentId: nil)
                        _ = try? await outbox.renameMailbox(mailboxId: label, newName: "U\(labels.count)")
                    }
                    try? await fixture.flush()
                    if reverts, let id = ids.first {
                        await mock.patchElsewhere(id, ["keywords/$seen": on ? .null : .bool(true)])
                        await mock.changeMailboxElsewhere(label, name: "V\(labels.count)")
                    }
                    if pushes { await push(to: fixture) }
                    return nil
                }
                _ = try? await fixture.sync()
                await backend.setCustomMethodHandler(nil)
                // It goes on if the sync's request times out, as with many of these at once.
                while isDone.withLock({ $0 }), !isFinished.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(5))
                }
            case 35, 36:
                // Done and confirmed between a sync's answer and its write.
                let part = on ? "Mailbox/changes" : "Email/get"
                await backend.setResponseGate { request in
                    guard request.methodCalls.contains(where: { $0.name == part }) else { return }
                    await backend.setResponseGate(nil)
                    _ = try? await outbox.renameMailbox(mailboxId: label, newName: "W\(ids.count)")
                    _ = try? await outbox.markRead(emailIds: ids, isRead: on)
                    try? await fixture.flush()
                    await backend.changeMailboxElsewhere(label, name: "X\(ids.count)")
                    await backend.patchElsewhere(ids.first ?? "", ["keywords/$seen": on ? .null : .bool(true)])
                }
                _ = try? await fixture.sync()
                await backend.setResponseGate(nil)
            case 37:
                _ = try? await outbox.renameMailbox(mailboxId: label, newName: "Y\(ids.count)")
                _ = try? await outbox.markRead(emailIds: ids, isRead: on)
                try? await flushConfirmedDuringSync(fixture) { mock in
                    await mock.changeMailboxElsewhere(label, name: "Z\(ids.count)")
                    await mock.patchElsewhere(ids.first ?? "", ["keywords/$seen": on ? .null : .bool(true)])
                }
            case 38, 39, 40, 41, 42:
                // Another client makes, deletes and puts back the same things while our answers are on their way.
                let trash = await backend.mailboxes.values.first { $0.role == .trash }?.id ?? box
                if step < 41 {
                    // Mail to be spared by the deletion, or not.
                    _ = try? await outbox.addLabel(emailIds: ids, mailboxId: trash)
                    if on { _ = try? await outbox.addLabel(emailIds: Array(ids.prefix(2)), mailboxId: label) }
                    try? await fixture.flush()
                    _ = try? await outbox.deletePermanently(emailIds: ids, from: .mailbox(trash))
                }
                if step > 39 {
                    let made = try await outbox.createMailbox(name: "M\(count)", parentId: on ? label : nil).mailbox.id
                    if Bool.random(using: &random) { try? await fixture.flush() }
                    _ = try? await outbox.renameMailbox(mailboxId: made, newName: "N\(count)")
                    _ = try? await outbox.addLabel(emailIds: ids, mailboxId: made)
                    labels.append(made)
                }
                let deeds = Mutex((0..<6).map { _ in (0..<3).map { _ in Int.random(in: 0..<1000, using: &random) } })
                let syncs = Int.random(in: 0..<4, using: &random) > 0
                await backend.setResponseGate { [count] request in
                    guard request.methodCalls.contains(where: { $0.name.hasSuffix("/set") }),
                          let deed = deeds.withLock({ $0.popLast() }) else { return }
                    for number in deed {
                        await actElsewhere(number, on: ids, trash: trash, name: "E\(count)", in: backend)
                    }
                    if syncs { try? await fixture.sync() }
                }
                _ = try? await fixture.flush()
                await backend.setResponseGate(nil)
            default:
                // Sent with a sync landing before the answer is heard.
                await backend.setResponseGate { request in
                    guard request.methodCalls.contains(where: { $0.name.hasSuffix("/set") }) else { return }
                    await backend.setResponseGate(nil)
                    try await fixture.sync()
                }
                _ = try? await fixture.flush()
                await backend.setResponseGate(nil)
            }
            let differences = check.differences.withLock { $0 }
            try #require(differences.isEmpty, "\(differences.joined(separator: "\n"))\nafter\n\(history.joined(separator: "\n"))")
        }

        await backend.setCustomMethodHandler(nil)
        await backend.setCommitThenDropNext(false)
        await backend.setDropNextBeforeCommit(false)
        for _ in 0..<40 {
            fixture.clock.advance(3600)
            try await fixture.flush()
            try await fixture.sync()
            // As the engine does after each sync.
            try await fixture.engine.deltaSync.refreshStaleEmails()
            let unsent = try await fixture.database.reader.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state != 'failed'")
            }
            if unsent == 0 { break }
        }
        let differences = check.differences.withLock { $0 }
        #expect(differences.isEmpty, "\(differences.first ?? "")\nafter\n\(history.joined(separator: "\n"))")
        // And in the end, what the server has.
        let server = await backend.emails.mapValues { email in
            [Set((email.keywords ?? [:]).keys), Set((email.mailboxIds ?? [:]).keys)]
        }
        let stored = try await fixture.database.reader.read { db in try EmailRecord.fetchAll(db) }
        let missing = await backend.emails.values.filter { email in
            email.receivedAt! > fixture.clock.read().addingTimeInterval(-30 * 86_400) && !stored.contains { $0.id == email.id }
        }
        #expect(missing.isEmpty, "\(missing.map(\.id)) after\n\(history.joined(separator: "\n"))")
        let mailboxes = try await fixture.database.reader.read { db in
            try MailboxRecord.fetchAll(db).map { "\($0.id) \($0.name) \($0.parentId ?? "-") \($0.role ?? "-")" }
        }
        let serverMailboxes = await backend.mailboxes.values.map {
            "\($0.id) \($0.name ?? "") \($0.parentId ?? "-") \($0.role?.rawValue ?? "-")"
        }
        #expect(
            Set(mailboxes).symmetricDifference(serverMailboxes).isEmpty,
            "\(Set(mailboxes).subtracting(serverMailboxes)) for \(Set(serverMailboxes).subtracting(mailboxes)) after\n\(history.joined(separator: "\n"))"
        )
        for email in stored {
            #expect(
                [Set(email.parsedKeywords.keys), email.parsedMailboxIds] == server[email.id],
                "\(email.id) is \(email.keywordsJson) \(email.mailboxIdsJson), not \(server[email.id] ?? []) after\n\(history.joined(separator: "\n"))"
            )
        }
        await fixture.engine.stopBackgroundFetches()
    }

    /// One thing that another client does to `ids`, their mailboxes, or a mailbox made after the start, by `number`.
    private func actElsewhere(_ number: Int, on ids: [String], trash: String, name: String, in backend: MockJMAPBackend) async {
        let id = ids.isEmpty ? "" : ids[number / 10 % ids.count]
        let made = await backend.mailboxes.keys.filter { $0.hasPrefix("mb-srv") || $0.hasPrefix("mb-else") }.sorted()
        let label = made.isEmpty ? "mb-work" : made[number / 30 % made.count]
        switch number % 10 {
        case 0, 1: await backend.patchElsewhere(id, ["mailboxIds/\(trash)": .bool(true)])
        case 2 where trash != "mb-work":
            await backend.patchElsewhere(id, ["mailboxIds/\(trash)": .bool(true), "mailboxIds/mb-work": .null])
        case 3: await backend.patchElsewhere(id, ["mailboxIds/\(label)": .bool(true)])
        case 4 where label != "mb-work":
            await backend.patchElsewhere(id, ["mailboxIds/mb-work": .bool(true), "mailboxIds/\(label)": .null])
        case 5: await backend.destroyElsewhere(id)
        case 6: await backend.createMailboxElsewhere("mb-else\(number % 3)", name: name)
        case 7: await backend.changeMailboxElsewhere(label, name: name)
        default: if !made.isEmpty { await backend.destroyMailboxElsewhere(made.last!) }
        }
    }

    /// The notification extension, as another process would run it: at any time.
    private func push(to fixture: Fixture) async {
        let helper = NSESyncHelper(
            accountId: "acc-test", client: await fixture.backend.makeClient(),
            configuration: SyncEngineConfiguration(now: { fixture.clock.read() })
        )
        _ = try? await helper.syncNewInboxMessages(using: fixture.database)
    }

    /// `REBASE_SEEDS=1000` for a long run, after a change to any of this.
    private static let seeds = (ProcessInfo.processInfo.environment["REBASE_FROM"].flatMap(Int.init) ?? 0)..<(ProcessInfo.processInfo.environment["REBASE_SEEDS"].flatMap(Int.init) ?? 6)
}
