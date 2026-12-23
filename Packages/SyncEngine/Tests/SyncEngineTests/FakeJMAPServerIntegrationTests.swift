import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

#if os(macOS)
/// Manages a live `Tools/FakeJMAPServer` child process bound to an ephemeral loopback port.
private final class LiveFakeJMAPServerProcess: @unchecked Sendable {
    let baseURL: URL
    private let process: Process

    init() throws {
        // Locate repository root relative to this test source file.
        let fileURL = URL(fileURLWithPath: #filePath)
        // Packages/SyncEngine/Tests/SyncEngineTests/FakeJMAPServerIntegrationTests.swift -> repo root is 5 levels up
        let repoRoot = fileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let cliScript = repoRoot.appendingPathComponent("Tools/FakeJMAPServer/src/cli.ts")
        guard FileManager.default.fileExists(atPath: cliScript.path) else {
            throw NSError(domain: "LiveFakeJMAPServerProcess", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "FakeJMAPServer cli.ts not found at \(cliScript.path)",
            ])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["node", "--experimental-strip-types", cliScript.path, "--port", "0"]
        proc.currentDirectoryURL = repoRoot

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        try proc.run()

        // Read stdout until `LISTENING_URL=http://127.0.0.1:<port>` appears.
        let handle = stdoutPipe.fileHandleForReading
        var accumulated = ""
        let deadline = Date().addingTimeInterval(10.0)
        var parsedURL: URL?

        while Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if let str = String(data: chunk, encoding: .utf8) {
                accumulated += str
                for line in accumulated.split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("LISTENING_URL="),
                       let url = URL(string: String(trimmed.dropFirst("LISTENING_URL=".count))) {
                        parsedURL = url
                        break
                    }
                }
            }
            if parsedURL != nil { break }
        }

        guard let baseURL = parsedURL else {
            proc.terminate()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(domain: "LiveFakeJMAPServerProcess", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to read LISTENING_URL from FakeJMAPServer. stdout=\(accumulated) stderr=\(errText)",
            ])
        }

        self.baseURL = baseURL
        self.process = proc
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    deinit {
        stop()
    }

    struct IsolatedAccount: Decodable, Sendable {
        let accountId: String
        let token: String
        let sessionUrl: String
    }

    func createAccount() async throws -> IsolatedAccount {
        var req = URLRequest(url: baseURL.appendingPathComponent("__test/accounts"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(IsolatedAccount.self, from: data)
    }

    func postTestHook(_ path: String, token: String, body: [String: Any]) async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "FakeServerHook", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Hook \(path) failed with HTTP \(http.statusCode): \(String(data: data, encoding: .utf8) ?? "")",
            ])
        }
        return data
    }

    func getTestState(token: String) async throws -> [String: Any] {
        var req = URLRequest(url: baseURL.appendingPathComponent("__test/state"))
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

@Suite("Live FakeJMAPServer Integration")
struct FakeJMAPServerIntegrationTests {
    @Test("End-to-end bootstrap, deliver delta sync, commitThenDrop idempotency, HOLDFOR/HOLDUNTIL via advanceTime, and hybrid search")
    func endToEndAgainstFakeJMAPServer() async throws {
        let server = try LiveFakeJMAPServerProcess()
        defer { server.stop() }

        let account = try await server.createAccount()
        let sessionURL = try #require(URL(string: account.sessionUrl))
        let client = JMAPClient(sessionURL: sessionURL, bearerToken: account.token)
        let db = try AppGroupDatabase.openInMemory()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("live-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = try AttachmentDiskCache(rootDirectory: cacheDir)

        let initialState = try await server.getTestState(token: account.token)
        let initialServerNowStr = try #require(initialState["now"] as? String)
        let initialServerNow = try #require(JMAPCoding.parseRFC3339Date(initialServerNowStr))
        let syncedClock = Mutex(initialServerNow)

        let config = SyncEngineConfiguration(
            defaultUndoSendDelaySeconds: 10,
            undoWindowBufferSeconds: 2,
            outboxBaseRetryDelay: 0.01,
            now: { syncedClock.withLock { $0 } }
        )
        let engine = SyncEngine(
            accountId: account.accountId,
            client: client,
            database: db,
            attachmentCache: cache,
            configuration: config
        )

        // 1. Initial 90-day bootstrap against FakeJMAPServer!
        let bootstrap = try await engine.bootstrap()
        await engine.waitForOlderMail()
        // Every flush below is the test's own: the engine's retries would otherwise take a change first
        // whenever setting up a fault took longer than the retry delay.
        await engine.setNetworkAvailable(false)
        #expect((bootstrap?.mailboxCount ?? 0) >= 7)
        #expect((bootstrap?.emailCount ?? 0) >= 1)
        #expect((bootstrap?.identityCount ?? 0) >= 1)

        // 2. Deliver a brand-new email via /__test/deliver and verify incremental delta sync picks it up!
        _ = try await server.postTestHook("__test/deliver", token: account.token, body: [
            "subject": "Live Integration Rocket Launch",
            "from": [["name": "Mission Control", "email": "control@rocket.example"]],
            "textBody": "Telemetry looks nominal for rocket launch.",
        ])
        let delta1 = try await engine.syncNow()
        #expect(delta1.emailsCreatedOrUpdated >= 1)

        // 3. Hybrid search against live FakeJMAPServer returns local FTS + remote SearchSnippet highlights!
        await engine.indexAllPendingSearchEntries()
        let searchSnap = try await engine.searchCoordinator.searchHybrid(query: "Rocket")
        #expect(searchSnap.items.contains { $0.email.subject.contains("Rocket") })
        let rocketHit = try #require(searchSnap.items.first { $0.email.subject.contains("Rocket") })
        #expect(rocketHit.highlightedSubject?.contains("<mark>") == true || rocketHit.highlightedPreview?.contains("<mark>") == true)

        // 4. `commitThenDrop` fault injection on `submitEmail` -> ZERO double-send!
        let identityId = try await db.reader.read { db -> String in
            try #require(try String.fetchOne(db, sql: "SELECT id FROM identities WHERE accountId = ? AND email NOT LIKE '*@%' LIMIT 1", arguments: [account.accountId]))
        }

        let beforeSubs = try await client.getEmailSubmissions(accountId: account.accountId).list.count

        let dropDraft = LocalDraftRecord(
            accountId: account.accountId,
            clientId: "live-drop-draft",
            identityId: identityId,
            subject: "Idempotent live send",
            toJson: StorageJSON.encode([EmailAddressValue(email: "recipient@example.com")]),
            bodyMarkdown: "Commit then drop must never double-send."
        )
        _ = try await engine.submissionManager.send(draft: dropDraft, mode: .immediate, isOffline: true)

        // Enable `commitThenDrop: true` on FakeJMAPServer so server commits then destroys socket!
        _ = try await server.postTestHook("__test/config", token: account.token, body: ["commitThenDrop": true])
        let dropFlush = try await engine.flushOutbox()
        #expect(dropFlush.retriedCount == 1)

        // Disable fault, advance clock past retry backoff, and flush again -> reconciles via EmailSubmission/changes -> ZERO double-send!
        _ = try await server.postTestHook("__test/config", token: account.token, body: ["commitThenDrop": false])
        syncedClock.withLock { $0 = $0.addingTimeInterval(1.0) }
        let reconcileFlush = try await engine.flushOutbox()
        #expect(reconcileFlush.reconciledCount == 1)

        let afterSubs = try await client.getEmailSubmissions(accountId: account.accountId).list.count
        #expect(afterSubs == beforeSubs + 1, "commitThenDrop reconciliation MUST NOT create a duplicate submission!")

        // 5. Undo Send (`HOLDFOR`) -> cancel BEFORE release succeeds; second one after `/__test/advanceTime` returns `.alreadySent`!
        let undoDraft1 = LocalDraftRecord(
            accountId: account.accountId,
            clientId: "live-undo-1",
            identityId: identityId,
            subject: "Cancel me in time",
            toJson: StorageJSON.encode([EmailAddressValue(email: "recipient@example.com")]),
            bodyMarkdown: "Hold for 15 seconds"
        )
        let undoRes1 = try await engine.submissionManager.send(draft: undoDraft1, mode: .undoSend(holdForSeconds: 15))
        guard case .submittedOnline(let subId1, let emailId1) = undoRes1.state else {
            Issue.record("Expected submittedOnline for undoDraft1")
            return
        }
        let cancel1 = try await engine.submissionManager.cancelSubmission(submissionId: subId1)
        #expect(cancel1 == .canceled(restoredEmailId: emailId1))

        let undoDraft2 = LocalDraftRecord(
            accountId: account.accountId,
            clientId: "live-undo-2",
            identityId: identityId,
            subject: "Too late to cancel",
            toJson: StorageJSON.encode([EmailAddressValue(email: "recipient@example.com")]),
            bodyMarkdown: "Hold for 10 seconds then expire"
        )
        let undoRes2 = try await engine.submissionManager.send(draft: undoDraft2, mode: .undoSend(holdForSeconds: 10))
        guard case .submittedOnline(let subId2, _) = undoRes2.state else {
            Issue.record("Expected submittedOnline for undoDraft2")
            return
        }
        // Advance FakeJMAPServer clock past HOLDFOR so submission finalizes!
        _ = try await server.postTestHook("__test/advanceTime", token: account.token, body: ["seconds": 60])
        syncedClock.withLock { $0 = $0.addingTimeInterval(60) }
        let cancel2 = try await engine.submissionManager.cancelSubmission(submissionId: subId2)
        #expect(cancel2 == .alreadySent)

        // 6. Scheduled Send (`HOLDUNTIL`) -> advanceTime -> delta sync detects `undoStatus == final` and moves to `sent`!
        let stateDict = try await server.getTestState(token: account.token)
        let fakeNowStr = try #require(stateDict["now"] as? String)
        let fakeNow = try #require(JMAPCoding.parseRFC3339Date(fakeNowStr))
        syncedClock.withLock { $0 = fakeNow }
        let schedTarget = fakeNow.addingTimeInterval(300) // 5 minutes into server fake clock

        let schedDraft = LocalDraftRecord(
            accountId: account.accountId,
            clientId: "live-sched-1",
            identityId: identityId,
            subject: "Live scheduled send",
            toJson: StorageJSON.encode([EmailAddressValue(email: "recipient@example.com")]),
            bodyMarkdown: "Deliver in 5 minutes"
        )
        let schedRes = try await engine.submissionManager.send(draft: schedDraft, mode: .scheduled(sendAt: schedTarget))
        guard case .submittedOnline(_, let schedEmailId) = schedRes.state else {
            Issue.record("Expected submittedOnline for schedDraft")
            return
        }

        // Advance FakeJMAPServer clock past HOLDUNTIL so submission becomes `final`.
        _ = try await server.postTestHook("__test/advanceTime", token: account.token, body: ["seconds": 600])
        syncedClock.withLock { $0 = $0.addingTimeInterval(600) }
        let schedDelta = try await engine.syncNow()
        #expect(schedDelta.scheduledSubmissionsFinalized >= 1)

        let finalSchedEmail = try await db.reader.read { db in
            try EmailRecord.fetchOne(accountId: account.accountId, id: schedEmailId, in: db)
        }
        let sentMbId = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM mailboxes WHERE accountId = ? AND role = 'sent'", arguments: [account.accountId])
        }
        #expect(finalSchedEmail?.parsedMailboxIds.contains(try #require(sentMbId)) == true)
        #expect(finalSchedEmail?.parsedKeywords[EmailKeyword.draft] != true)
    }
}
#endif
