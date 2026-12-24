import Foundation
import GRDB
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// The same history lived with and without `removeLeftovers` at any point of it must end the same. Whatever
/// the history, each mail that wasn't sent is told of once, and none that was; one that was canceled never goes
/// out, none does twice, and none stays among the scheduled or sent ones with nothing to send it.
@Suite("Removing what nothing needs changes nothing else")
struct LeftoversRandomTests {
    /// Of a change: the request is lost, or its answer, or that and the connection. Or all is well until the
    /// second step of a cancel.
    private enum Fault: CaseIterable { case none, lost, unanswered, cutOff, secondLost, secondUnanswered }

    /// When the app ends: before a canceled send is sent again, or before or after the user hears that a send
    /// was refused.
    private enum Death: CaseIterable { case canceled, untold, told }

    private enum Step {
        case save(draft: Int, text: Int), upload(draft: Int, Fault), discard(draft: Int)
        case send(draft: Int, ComposeSendMode, isOffline: Bool, closes: Bool, dies: Death?, Fault)
        /// Cancels a scheduled send and sends it again, as `ScheduledSubmissionsView` does.
        case reschedule(Int, uploads: Bool, reports: Bool, dies: Death?, Fault)
        /// Cancels a scheduled send for good.
        case cancel(Int, Fault)
        /// Opens a draft from the list, such as one of a canceled send, and sends it.
        case sendStored(Int, Fault)
        case undo, flush(Fault), sync, tell, restart, wait(TimeInterval)
        case refuse(Bool), refuseDrafts(Bool)
        case markRead(Int), archive(Int), label(Int)
        /// By another client, or the server itself.
        case editElsewhere(Int), deleteElsewhere(Int), release(Int), forgetSubmission(Int), cancelElsewhere(Int)
    }

    private static func history(_ random: inout SeededGenerator, length: Int) -> [Step] {
        (0..<length).map { n in
            let fault: Fault = Int.random(in: 0..<3, using: &random) == 0 ? .allCases.randomElement(using: &random)! : .none
            let draft = Int.random(in: 0..<4, using: &random)
            let any = Int.random(in: 0..<100, using: &random)
            let death = Int.random(in: 0..<3, using: &random) == 0 ? Death.allCases.randomElement(using: &random) : nil
            return switch Int.random(in: 0..<41, using: &random) {
            case 0...3: .save(draft: draft, text: n)
            case 4: .upload(draft: draft, fault)
            case 5: .discard(draft: draft)
            case 6...10:
                .send(
                    draft: draft,
                    [.immediate, .undoSend(holdForSeconds: 60), .scheduled(sendAt: .distantFuture)][any % 3],
                    isOffline: any % 2 == 0, closes: any % 5 < 3, dies: death, fault
                )
            case 11, 12: .undo
            case 13...15: .flush(fault)
            case 16, 17: .sync
            case 18: .tell
            case 19: .restart
            case 20: .wait(60)
            case 21: .wait(Double(any % 40 + 1) * 24 * 60 * 60)
            case 22: .refuse(any % 3 == 0)
            case 23: .refuseDrafts(any % 3 == 0)
            case 24: .markRead(any)
            case 25: any % 2 == 0 ? .archive(any) : .label(any)
            case 26: .editElsewhere(any)
            case 27: .deleteElsewhere(any)
            case 28: .release(any)
            case 29: .forgetSubmission(any)
            case 30...32: .cancel(any, fault)
            case 33: .cancelElsewhere(any)
            case 34...36: .sendStored(any, fault)
            default: .reschedule(any, uploads: any % 2 == 0, reports: any % 3 == 0, dies: death, fault)
            }
        }
    }

    /// What `/changes` says, as the mock itself reports none.
    private final class Log: Sendable {
        private struct Snapshot { var emails: [String: String] = [:]; var submissions: [String: String] = [:] }
        private struct State {
            var byState: [String: Snapshot] = [:]
            /// Of the next request to change something; others may be made at any time.
            var fault = Fault.none
            var isCutOff = false
            /// The submissions the server ever had of each message.
            var accepted: [String: Set<String>] = [:]
            /// By subject, those never seen canceled.
            var standing: [String: Set<String>] = [:]
            /// The same by message.
            var standingOfMessage: [String: Set<String>] = [:]
            /// Messages the user was told are canceled.
            var canceled: Set<String> = []
            var refusesSends = false
            var refusesDrafts = false
        }
        private let state = Mutex(State())

        var refusesSends: Bool { get { state.withLock { $0.refusesSends } } set { state.withLock { $0.refusesSends = newValue } } }
        var refusesDrafts: Bool { get { state.withLock { $0.refusesDrafts } } set { state.withLock { $0.refusesDrafts = newValue } } }

        var sentTwice: [String] { state.withLock { $0.accepted.filter { $0.value.count > 1 }.keys.sorted() } }

        func cancel(_ message: String) { state.withLock { _ = $0.canceled.insert(message) } }

        /// Of the messages canceled, those the server still had, or has since been given, to send.
        func sentThoughCanceled(_ mock: isolated MockJMAPBackend) -> [String] {
            let standing = Set(mock.submissions.values.filter { $0.undoStatus != .canceled }.compactMap { submission in
                submission.emailId.flatMap { mock.emails[$0]?.messageId?.first }
            })
            return state.withLock { $0.canceled.intersection(standing).sorted() }
        }

        func standing(_ subject: String) -> Set<String> { state.withLock { $0.standing[subject] ?? [] } }

        /// Mail in Scheduled or Sent that nothing sends, or has sent.
        func stranded(_ mock: isolated MockJMAPBackend) -> [String] {
            let shown = mock.emails.values.filter { email in
                email.subject?.hasPrefix("draft-") == true
                    && ["mb-scheduled", "mb-sent"].contains { email.mailboxIds?[$0] == true }
            }
            return state.withLock { state in
                shown.filter { state.standingOfMessage[$0.messageId?.first ?? ""]?.isEmpty != false }.compactMap(\.subject).sorted()
            }
        }

        func set(_ fault: Fault) { state.withLock { ($0.fault, $0.isCutOff) = (fault, false) } }

        func fail(on faults: [Fault], _ calls: [MethodInvocation]) throws {
            let isChange = calls.contains { $0.name.hasSuffix("/set") }
            let isSecondStep = calls.contains { $0.name == "EmailSubmission/set" && $0.arguments["destroy"] != nil }
            let isFailing = state.withLock { state in
                if state.isCutOff { return true }
                let isMet = switch state.fault {
                case .none: false
                case .lost, .unanswered, .cutOff: isChange
                case .secondLost, .secondUnanswered: isSecondStep
                }
                guard isMet, faults.contains(state.fault) else { return false }
                state.isCutOff = state.fault == .cutOff
                state.fault = .none
                return true
            }
            if isFailing { throw URLError(.networkConnectionLost) }
        }

        func note(_ mock: isolated MockJMAPBackend) {
            let emails = mock.emails.mapValues { "\(($0.mailboxIds ?? [:]).keys.sorted()) \(($0.keywords ?? [:]).keys.sorted())" }
            let submissions = mock.submissions.mapValues { "\($0.undoStatus?.rawValue ?? "")" }
            let sent = mock.submissions.values.compactMap { submission in
                submission.emailId.flatMap { mock.emails[$0]?.messageId?.first }.map { ($0, submission) }
            }
            let ofSubject = mock.submissions.values.compactMap { submission in
                submission.emailId.flatMap { mock.emails[$0]?.subject }.map { ($0, submission) }
            }
            state.withLock {
                for (subject, submission) in ofSubject {
                    if submission.undoStatus == .canceled {
                        $0.standing[subject]?.remove(submission.id)
                    } else {
                        $0.standing[subject, default: []].insert(submission.id)
                    }
                }
                for (message, submission) in sent {
                    $0.accepted[message, default: []].insert(submission.id)
                    if submission.undoStatus == .canceled {
                        $0.standingOfMessage[message]?.remove(submission.id)
                    } else {
                        $0.standingOfMessage[message, default: []].insert(submission.id)
                    }
                }
                $0.byState[mock.emailState, default: Snapshot()].emails = emails
                $0.byState[mock.submissionState, default: Snapshot()].submissions = submissions
            }
        }

        func answer(_ call: MethodInvocation, _ mock: isolated MockJMAPBackend) throws -> InvocationResponse? {
            note(mock)
            try fail(on: [.lost, .secondLost], [call])
            func forbidden(_ kind: String, _ notDone: String) -> InvocationResponse {
                let ids = call.arguments[kind]?.objectValue?.keys.map { $0 } ?? []
                return InvocationResponse(name: call.name, arguments: [
                    "accountId": .string("acc-test"),
                    notDone: .object(Dictionary(uniqueKeysWithValues: ids.map { ($0, .object(["type": .string("forbidden")])) })),
                ], callId: call.callId)
            }
            switch call.name {
            case "EmailSubmission/set" where refusesSends && call.arguments["create"] != nil:
                return forbidden("create", "notCreated")
            case "Email/set" where refusesDrafts && call.arguments["create"] != nil:
                return forbidden("create", "notCreated")
            case "Email/changes", "EmailSubmission/changes":
                let isEmail = call.name == "Email/changes"
                let since = call.arguments["sinceState"]?.stringValue ?? ""
                let newState = isEmail ? mock.emailState : mock.submissionState
                return state.withLock { state in
                    guard let old = state.byState[since], let new = state.byState[newState] else {
                        return InvocationResponse(name: "error", arguments: ["type": .string("cannotCalculateChanges")], callId: call.callId)
                    }
                    let (before, after) = isEmail ? (old.emails, new.emails) : (old.submissions, new.submissions)
                    let ids = Set(before.keys).union(after.keys).sorted()
                    func list(_ isIncluded: (String) -> Bool) -> JSONValue { .array(ids.filter(isIncluded).map { .string($0) }) }
                    return InvocationResponse(name: call.name, arguments: [
                        "accountId": .string("acc-test"), "oldState": .string(since), "newState": .string(newState),
                        "hasMoreChanges": .bool(false),
                        "created": list { before[$0] == nil },
                        "updated": list { before[$0] != nil && after[$0] != nil && before[$0] != after[$0] },
                        "destroyed": list { after[$0] == nil },
                    ], callId: call.callId)
                }
            default:
                return nil
            }
        }
    }

    private final class Life {
        let backend = MockJMAPBackend()
        let database: AppGroupDatabase
        let clock = TestClock(CountingFixture.start)
        let log = Log()
        var engine: SyncEngine
        /// The Undo on offer: a queued send, or a submission.
        var undo: (subject: String, mutationId: String?, submissionId: String?)?
        /// The last send of a mail, by subject: what the user has heard of it, and what the server had before.
        struct Attempt {
            var before: Set<String>
            var timesCalledUnsent = 0
            /// The app ended just after telling it.
            var mayRepeat = false
            /// Undone, or known to be in doubt.
            var isSettled = false
        }
        var attempts: [String: Attempt] = [:]
        /// Copies that have taken the place of the draft in Compose.
        var copies: [Int: String] = [:]
        var copyCount = 0
        /// The drafts in Compose. One sent or discarded is followed by a new one.
        var generation = [0, 0, 0, 0]
        var told: [String] = []
        /// Drafts saved, and neither discarded nor deleted elsewhere.
        var kept: Set<String> = []
        /// With the email and the submission both deleted elsewhere before a lost answer is looked into,
        /// `/changes` need not mention either, and nothing shows that it was sent, or canceled.
        var deletedMessages: Set<String> = []
        var deletedSubjects: Set<String> = []
        var cleaned = 0

        init() async throws {
            await backend.seedDefaultMailboxes()
            for n in 0..<4 {
                await backend.putEmail(CountingFixture.email("in-\(n)", thread: "t-\(n)", in: ["mb-inbox"]))
            }
            database = try AppGroupDatabase.openInMemory(notificationCenter: NotificationCenter())
            engine = Self.engine(await backend.makeClient(), database, clock)
            _ = try await engine.bootstrap()
            // Its tasks (bodies, retries, search) would make requests whenever they like.
            await engine.stopListening()
            engine = Self.engine(await backend.makeClient(), database, clock)
            let log = self.log
            // Before anything changes elsewhere: from a state it doesn't know, the phone would have to resync.
            await log.note(backend)
            await backend.setCustomMethodHandler { call, mock in try await log.answer(call, mock) }
            await backend.setResponseGate { try log.fail(on: [.unanswered, .cutOff, .secondUnanswered], $0.methodCalls) }
        }

        static func engine(_ client: JMAPClient, _ database: AppGroupDatabase, _ clock: TestClock) -> SyncEngine {
            // Nothing by itself: retries and uploads are the history's to make.
            SyncEngine(
                accountId: "acc-test", client: client, database: database,
                configuration: SyncEngineConfiguration(
                    draftAutoSaveDebounce: 1e6, draftRemoteSyncIdleDelay: 5000, outboxBaseRetryDelay: 5000,
                    outboxMaxRetryDelay: 5000, now: { clock.now() }
                )
            )
        }

        func clientId(_ draft: Int) -> String { copies[draft] ?? "draft-\(draft)-\(generation[draft])" }

        func close(_ draft: Int) {
            copies[draft] = nil
            generation[draft] += 1
        }

        /// The draft as its sender stores it once a send has failed.
        func copy(_ record: LocalDraftRecord, of draft: Int) async throws {
            var copy = record
            copyCount += 1
            copy.clientId = "copy-\(copyCount)"
            copy.revision = nil
            _ = try await engine.draftSync.saveLocalDraft(copy, replacing: record.clientId)
            copies[draft] = copy.clientId
        }

        /// Sends as Compose and `ScheduledSubmissionsView` do. `hold` ends with this.
        func send(
            _ record: LocalDraftRecord, of draft: Int, _ mode: ComposeSendMode, isOffline: Bool, closes: Bool,
            dies: Death?, hold: OutcomeHold
        ) async throws {
            let isPending = try await database.reader.read {
                try MutationOutbox.hasUnresolvedSend(accountId: "acc-test", localDraftId: record.clientId, in: $0)
            }
            if !isPending {
                await log.note(backend)
                attempts[record.subject] = Attempt(before: log.standing(record.subject))
            }
            do {
                let sent = try await engine.submissionManager.send(
                    draft: record, mode: mode, isOffline: isOffline, hold: hold
                )
                undo = switch sent.state {
                case .queuedOffline(let id): (record.subject, id, nil)
                case .submittedOnline(let id, _): (record.subject, nil, id)
                }
                if closes { close(draft) }
            } catch {
                guard !isPending else { return }
                try await copy(record, of: draft)
                // Not the banner's yet.
                try await apply(.tell)
                if dies == .untold { return try await apply(.restart) }
                #expect(try await hold.isAnythingUntold())
                told.append("refused \(record.subject)")
                attempts[record.subject]?.timesCalledUnsent += 1
                if dies == .told {
                    attempts[record.subject]?.mayRepeat = true
                    return try await apply(.restart)
                }
                try await hold.callerHasTold()
            }
        }

        /// Also those a send or an undo has begun, which would otherwise run into a later step: an undo's does so
        /// a whole second later.
        func finishFlush() async {
            await engine.submissionManager.waitForOwnFlushes()
            _ = try? await engine.flushOutbox()
            await engine.outbox.waitForFlush()
        }

        func stored(_ clientId: String) async throws -> LocalDraftRecord? {
            try await database.reader.read { try LocalDraftRecord.fetchOne(accountId: "acc-test", clientId: clientId, in: $0) }
        }

        func apply(_ step: Step) async throws {
            log.set(.none)
            // Before this can remove what was accepted since the last request.
            await log.note(backend)
            switch step {
            case .save(let draft, let text):
                // Sent meanwhile, or gone with a send: that was another mail.
                if try await stored(clientId(draft)) == nil,
                   copies[draft] != nil || attempts[clientId(draft)] != nil { close(draft) }
                var record = try await stored(clientId(draft)) ?? LocalDraftRecord(
                    accountId: "acc-test", clientId: clientId(draft), identityId: "id-1", subject: clientId(draft),
                    toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
                    bccJson: StorageJSON.encode([EmailAddressValue(email: "hidden@example.com")]), bodyMarkdown: ""
                )
                record.bodyMarkdown = "text \(text)"
                _ = try await engine.draftSync.saveLocalDraft(record)
                let isBeingSent = try await database.reader.read { [clientId = record.clientId] in
                    try MutationOutbox.hasUnresolvedSend(accountId: "acc-test", localDraftId: clientId, in: $0)
                }
                // One being sent is kept already, unless its sent copy has been deleted.
                if !isBeingSent, try await stored(record.clientId) != nil { kept.insert(record.subject) }
            case .upload(let draft, let fault):
                log.set(fault)
                _ = try? await engine.draftSync.syncDraftNow(clientId: clientId(draft))
            case .discard(let draft):
                let subject = try await stored(clientId(draft))?.subject
                try await engine.draftSync.discardDraft(clientId: clientId(draft))
                if let subject { kept.remove(subject) }
                close(draft)
            case .send(let draft, let mode, let isOffline, let closes, let dies, let fault):
                guard let record = try await stored(clientId(draft)) else { return }
                log.set(fault)
                var mode = mode
                if case .scheduled = mode { mode = .scheduled(sendAt: clock.now().addingTimeInterval(20 * 60 * 60)) }
                try await send(
                    record, of: draft, mode, isOffline: isOffline, closes: closes, dies: dies,
                    hold: OutcomeHold(on: engine.outbox)
                )
                await finishFlush()
            case .reschedule(let n, let uploads, let reports, let dies, let fault):
                guard let (submissionId, emailId, subject, text) = try await scheduled(n) else { return }
                let message = await backend.emails[emailId]?.messageId?.first
                undo = nil
                let hold = OutcomeHold(on: engine.outbox)
                log.set(fault)
                do {
                    let result = try await engine.submissionManager.cancelToReschedule(
                        submissionId: submissionId, identityId: "id-1", address: "david@example.com", hold: hold
                    )
                    guard case .canceled = result else { return told.append("not rescheduled \(result)") }
                } catch {
                    // The user is told of the error, and later if it was canceled all the same.
                    attempts[subject]?.isSettled = true
                    if let message, await backend.submissions[submissionId]?.undoStatus == .canceled {
                        log.cancel(message)
                        await log.note(backend)
                        attempts[subject] = Attempt(before: log.standing(subject))
                    }
                    return told.append("not rescheduled")
                }
                if let message { log.cancel(message) }
                if reports { try await apply(.tell) }
                await log.note(backend)
                attempts[subject] = Attempt(before: log.standing(subject))
                if dies == .canceled {
                    try await apply(.restart)
                    return await finishFlush()
                }
                copyCount += 1
                let record = LocalDraftRecord(
                    accountId: "acc-test", clientId: "copy-\(copyCount)", serverEmailId: emailId, identityId: "id-1",
                    subject: subject, toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
                    bccJson: StorageJSON.encode([EmailAddressValue(email: "hidden@example.com")]),
                    bodyMarkdown: text
                )
                if uploads {
                    _ = try await engine.draftSync.saveLocalDraft(record)
                    _ = try? await engine.draftSync.syncDraftNow(clientId: record.clientId)
                }
                if reports { try await apply(.tell) }
                let draft = n % 4
                close(draft)
                copies[draft] = record.clientId
                log.set([.lost, .unanswered, .cutOff, .none, .none][n % 5])
                try await send(
                    record, of: draft, .scheduled(sendAt: clock.now().addingTimeInterval(30 * 60 * 60)),
                    isOffline: false, closes: true, dies: dies, hold: hold
                )
                await finishFlush()
            case .cancel(let n, let fault):
                guard let (submissionId, emailId, subject, _) = try await scheduled(n) else { return }
                let message = await backend.emails[emailId]?.messageId?.first
                undo = nil
                log.set(fault)
                attempts[subject]?.isSettled = true
                do {
                    let result = try await engine.submissionManager.cancelSubmission(submissionId: submissionId)
                    if case .canceled = result, let message { log.cancel(message) }
                    told.append("cancel \(result)")
                } catch {
                    told.append("not canceled")
                    if let message, await backend.submissions[submissionId]?.undoStatus == .canceled { log.cancel(message) }
                }
                await finishFlush()
            case .sendStored(let n, let fault):
                let open = (0..<4).map(clientId)
                // Two sends of the same mail, each told of, would be counted as one. A send that couldn't be
                // confirmed can leave two copies, and one of them may be scheduled.
                let scheduled = try await database.reader.read {
                    try String.fetchSet($0, sql: "SELECT emailId FROM email_submissions WHERE undoStatus = 'pending'")
                }
                let scheduledSubjects = await Set(backend.emails(scheduled).compactMap(\.subject))
                let records = try await database.reader.read { db in
                    let local = try LocalDraftRecord.fetchAll(db)
                    let stored = try Row.fetchAll(db, sql: """
                        SELECT e.id, e.subject, e.textBody FROM emails e
                        WHERE e.subject LIKE 'draft-%' AND json_extract(e.mailboxIdsJson, '$."mb-drafts"') = 1
                            AND NOT EXISTS (SELECT 1 FROM local_drafts d WHERE d.serverEmailId = e.id)
                            AND NOT EXISTS (
                                SELECT 1 FROM email_submissions s WHERE s.emailId = e.id AND s.undoStatus != 'canceled'
                            )
                    """).map { row in
                        LocalDraftRecord(
                            accountId: "acc-test", clientId: "", serverEmailId: row["id"], identityId: "id-1",
                            subject: row["subject"],
                            toJson: StorageJSON.encode([EmailAddressValue(email: "alice@example.com")]),
                            bodyMarkdown: row["textBody"] ?? ""
                        )
                    }
                    let sending = try Set(String.fetchAll(db, sql: """
                        SELECT json_extract(payloadJson, '$.draft.subject') FROM pending_mutations
                        WHERE mutationType = 'submitEmail' AND state NOT IN ('failed', 'acked')
                    """)).union(scheduledSubjects)
                    let copies = Dictionary(grouping: local + stored, by: \.subject).filter { $0.value.count == 1 }
                    return copies.values.joined().filter { !sending.contains($0.subject) }.sorted { ($0.subject, $0.clientId) < ($1.subject, $1.clientId) }
                }.filter { !open.contains($0.clientId) }
                guard !records.isEmpty else { return }
                var record = records[n % records.count]
                if record.clientId.isEmpty {
                    copyCount += 1
                    record.clientId = "copy-\(copyCount)"
                }
                let draft = n % 4
                close(draft)
                copies[draft] = record.clientId
                log.set(fault)
                try await send(
                    record, of: draft, .scheduled(sendAt: clock.now().addingTimeInterval(20 * 60 * 60)),
                    isOffline: false, closes: true, dies: nil, hold: OutcomeHold(on: engine.outbox)
                )
                await finishFlush()
            case .undo:
                guard let undo else { return }
                self.undo = nil
                let result: String
                attempts[undo.subject]?.isSettled = true
                do {
                    let hold = OutcomeHold(on: engine.outbox)
                    let outcome = if let id = undo.mutationId {
                        try await engine.submissionManager.cancelOfflineSubmission(mutationId: id, hold: hold)
                    } else {
                        try await engine.submissionManager.cancelSubmission(submissionId: undo.submissionId!)
                    }
                    try await hold.callerHasTold()
                    result = if case .canceled = outcome { "canceled" } else { "\(outcome)" }
                } catch { result = "error" }
                told.append("undo \(result)")
                await finishFlush()
            case .flush(let fault):
                log.set(fault)
                await finishFlush()
            case .sync:
                log.set(.none)
                _ = try? await engine.deltaSync.performDeltaSync()
            case .tell:
                let failures = try await engine.unreportedFailures()
                for failure in failures where failure.isUnsentEmail || failure.unconfirmedSubject != nil {
                    let subject = try await database.reader.read {
                        try String.fetchOne($0, sql: """
                            SELECT subject FROM local_drafts WHERE clientId = :id
                            UNION ALL SELECT subject FROM emails WHERE id = :id
                        """, arguments: ["id": failure.draftId])
                    }
                    guard let subject else { Issue.record("Tells of an unknown mail"); continue }
                    if failure.isUnsentEmail {
                        attempts[subject]?.timesCalledUnsent += 1
                    } else {
                        attempts[subject]?.isSettled = true
                    }
                }
                told += failures.map {
                    "\($0.isUnsentEmail) \($0.draftId ?? "") \($0.isLocalOnly) \($0.unconfirmedSubject ?? "") "
                        + "\($0.unavailableSender ?? "") \($0.undo?.rawValue ?? "")"
                }.sorted()
                try await engine.acknowledgeFailures(ids: failures.flatMap(\.ids))
            case .restart:
                undo = nil
                _ = await engine.stopForBackground(within: .seconds(5))
                engine = Self.engine(await backend.makeClient(), database, clock)
            case .wait(let seconds):
                if seconds > 3600 { undo = nil }
                clock.advance(seconds)
            case .refuse(let refuses): log.refusesSends = refuses
            case .refuseDrafts(let refuses): log.refusesDrafts = refuses
            case .markRead(let n): try await change(n) { _ = try await $0.markRead(emailIds: [$1], isRead: n % 2 == 0) }
            case .archive(let n): try await change(n) { _ = try await $0.archive(emailIds: [$1]) }
            case .label(let n):
                try await change(n) { outbox, id in
                    let label = try await outbox.createMailbox(name: "Label \(n)")
                    _ = try await outbox.addLabel(emailIds: [id], mailboxId: label.mailbox.id)
                }
            case .editElsewhere(let n):
                guard let id = pick(n, await backend.emails.keys) else { return }
                await backend.changeElsewhere { $0.patchElsewhere(id, ["keywords/$flagged": .bool(n % 2 == 0)]) }
            case .deleteElsewhere(let n):
                guard let id = pick(n, await backend.emails.keys) else { return }
                let email = await backend.emails[id]
                if let subject = email?.subject {
                    kept.remove(subject)
                    deletedSubjects.insert(subject)
                }
                deletedMessages.formUnion(email?.messageId ?? [])
                await backend.changeElsewhere { $0.destroyElsewhere(id) }
            case .release(let n):
                let pending = await backend.submissions.values.filter { $0.undoStatus == .pending }.map(\.id)
                guard let id = pick(n, pending), let held = await backend.submissions[id] else { return }
                await backend.changeElsewhere {
                    $0.putSubmission(EmailSubmission(
                        id: id, identityId: held.identityId, emailId: held.emailId, threadId: held.threadId,
                        envelope: held.envelope, sendAt: held.sendAt, undoStatus: .final
                    ))
                }
            case .cancelElsewhere(let n):
                let pending = await backend.submissions.values.filter { $0.undoStatus == .pending }.map(\.id)
                guard let id = pick(n, pending), let held = await backend.submissions[id], let emailId = held.emailId,
                      let email = await backend.emails[emailId]
                else { return }
                if let message = email.messageId?.first { log.cancel(message) }
                if let subject = email.subject { attempts[subject]?.isSettled = true }
                await backend.changeElsewhere {
                    if n % 2 == 0 {
                        $0.removeSubmission(id)
                    } else {
                        $0.putSubmission(EmailSubmission(
                            id: id, identityId: held.identityId, emailId: emailId, threadId: held.threadId,
                            envelope: held.envelope, sendAt: held.sendAt, undoStatus: .canceled
                        ))
                    }
                    $0.patchElsewhere(emailId, [
                        "mailboxIds/mb-scheduled": .null, "mailboxIds/mb-sent": .null,
                        "mailboxIds/mb-drafts": .bool(true), "keywords/$draft": .bool(true),
                    ])
                }
            case .forgetSubmission(let n):
                let final = await backend.submissions.values.filter { $0.undoStatus == .final }.map(\.id)
                guard let id = pick(n, final) else { return }
                await backend.changeElsewhere { $0.removeSubmission(id) }
            }
        }

        /// One of those the Scheduled list shows. Its send may still wait to hear how it went.
        private func scheduled(_ n: Int) async throws -> (id: String, emailId: String, subject: String, text: String)? {
            let shown = try await database.reader.read {
                try Row.fetchAll($0, sql: """
                    SELECT s.id, s.emailId, e.subject, e.textBody FROM email_submissions s
                    JOIN emails e ON e.accountId = s.accountId AND e.id = s.emailId
                    WHERE s.undoStatus = 'pending' ORDER BY e.subject, s.id
                """).map { row -> (id: String, emailId: String, subject: String, text: String) in
                    (row["id"], row["emailId"], row["subject"], row["textBody"] ?? "")
                }
            }
            return shown.isEmpty ? nil : shown[n % shown.count]
        }

        private func pick(_ n: Int, _ ids: some Collection<String>) -> String? {
            ids.isEmpty ? nil : ids.sorted { ($0.count, $0) < ($1.count, $1) }[n % ids.count]
        }

        private func change(_ n: Int, _ make: (MutationOutbox, String) async throws -> Void) async throws {
            let ids = try await database.reader.read { try String.fetchAll($0, sql: "SELECT id FROM emails WHERE id LIKE 'in-%'") }
            guard let id = pick(n, ids) else { return }
            try await make(engine.outbox, id)
        }

        func clean() async throws {
            func count() async throws -> Int {
                try await database.reader.read {
                    try Int.fetchOne($0, sql: "SELECT (SELECT COUNT(*) FROM pending_mutations) + (SELECT COUNT(*) FROM id_mappings)") ?? 0
                }
            }
            let before = try await count()
            try await engine.deltaSync.removeLeftovers()
            cleaned += before - (try await count())
        }

        /// Everything goes through, and is told.
        func settle() async throws {
            log.refusesSends = false
            log.refusesDrafts = false
            for _ in 0..<4 {
                try await apply(.wait(3 * 60 * 60))
                try await apply(.flush(.none))
                try await apply(.sync)
            }
            try await apply(.tell)
            // What was told has long been read.
            try await apply(.wait(40 * 24 * 60 * 60))
            try await apply(.sync)
        }

        /// What the user was told wrongly, twice or not at all of the last send of each mail.
        func misinformed() async -> [String] {
            await log.note(backend)
            return attempts.compactMap { subject, attempt in
                let count = attempt.timesCalledUnsent
                if !log.standing(subject).subtracting(attempt.before).isEmpty {
                    return count == 0 || deletedSubjects.contains(subject) ? nil : "\(subject) went out, and was called unsent"
                }
                if count > 1, !attempt.mayRepeat { return "\(subject) was told of \(count) times" }
                if count == 0, !attempt.isSettled, kept.contains(subject) { return "\(subject) was not told of" }
                return nil
            }.sorted()
        }

        /// Mail neither on the server nor on the phone, though nobody deleted it.
        func lost() async throws -> [String] {
            let onServer = await backend.emails.values.compactMap(\.subject)
            let onPhone = try await database.reader.read { try String.fetchAll($0, sql: "SELECT subject FROM local_drafts") }
            return kept.subtracting(onServer).subtracting(onPhone).sorted()
        }

        /// What each side has in the end, without the IDs.
        func result() async throws -> [String] {
            let names = await backend.mailboxes.compactMapValues(\.name)
            let emails = await backend.emails.values.map {
                "server \($0.subject ?? "") \(($0.mailboxIds ?? [:]).keys.map { names[$0] ?? "unknown \($0)" }.sorted()) "
                    + "\(($0.keywords ?? [:]).keys.sorted()) \($0.bodyValues?["text"]?.value ?? "") \(($0.bcc ?? []).map(\.email))"
            }.sorted()
            let submissions = await backend.submissions.values.map { "submission \($0.undoStatus?.rawValue ?? "")" }.sorted()
            let local = try await database.reader.read { db in
                try LocalDraftRecord.fetchAll(db).map {
                    "draft \($0.clientId) \($0.bodyMarkdown) \($0.bccJson) \($0.serverEmailId?.isEmpty == false)"
                }.sorted() + String.fetchAll(db, sql: """
                    SELECT 'stored ' || IFNULL(subject, '') || ' ' || keywordsJson FROM emails ORDER BY 1
                """) + [
                    "unsettled \(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutations WHERE state NOT IN ('failed', 'acked')") ?? 0)",
                ]
            }
            return emails + submissions + names.values.map { "mailbox \($0)" }.sorted() + local + told
        }
    }

    private static func live(_ steps: [Step], cleaning seed: UInt64?) async throws -> (result: [String], cleaned: Int) {
        let life = try await Life()
        var random = SeededGenerator(seed: seed ?? 0)
        for step in steps {
            try await life.apply(step)
            if seed != nil, Int.random(in: 0..<2, using: &random) == 0 { try await life.clean() }
        }
        try await life.settle()
        if seed != nil { try await life.clean() }
        try await life.apply(.sync)
        if seed != nil { try await life.clean() }
        let result = try await life.result()
        let lost = try await life.lost()
        #expect(lost == [])
        let misinformed = await life.misinformed()
        #expect(misinformed == [])
        let sentThoughCanceled = await life.log.sentThoughCanceled(life.backend).filter { !life.deletedMessages.contains($0) }
        #expect(sentThoughCanceled == [])
        let stranded = await life.log.stranded(life.backend)
        #expect(stranded == [])
        #expect(life.log.sentTwice.filter { !life.deletedMessages.contains($0) } == [])
        _ = await life.engine.stopForBackground(within: .seconds(5))
        await life.backend.teardown()
        return (result, life.cleaned)
    }

    @Test("Random histories end with the same mail, drafts and messages to the user",
          arguments: Array(0..<40) + [9704, 9997, 441_428, 442_013, 442_802, 500_442])
    func sameEnd(seed: Int) async throws {
        var random = SeededGenerator(seed: UInt64(seed))
        let steps = Self.history(&random, length: 150)
        let without = try await Self.live(steps, cleaning: nil)
        let with = try await Self.live(steps, cleaning: UInt64(seed) + 1000)
        #expect(with.result == without.result)
        #expect(with.cleaned > 0)
    }
}

extension MockJMAPBackend {
    /// Moves both states on, whatever changed.
    fileprivate func changeElsewhere(_ change: @Sendable (isolated MockJMAPBackend) -> Void) {
        change(self)
        setEmailState("x-\(emailState)")
        setSubmissionState("x-\(submissionState)")
    }
}
