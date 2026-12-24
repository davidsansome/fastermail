import Foundation
import JMAPClient
import Storage
import Synchronization
import Testing
@testable import SyncEngine

/// Fails a mock host's requests on demand, and holds its event streams open.
final class MockServerControl: Sendable {
    private struct State {
        /// HTTP status answering instead of the backend.
        var jmapStatus: Int?
        /// `nil` leaves stream requests unanswered.
        var eventsStatus: Int? = 200
        var closesStreamsAtOnce = false
        var holdsSession = false
        var sessionRequests = 0
        var jmapRequests = 0
        var streamRequests = 0
        nonisolated(unsafe) var unanswered: [MockURLProtocol] = []
        /// The event streams held open.
        nonisolated(unsafe) var streams: [MockURLProtocol] = []
    }

    private static let controls = Mutex<[String: MockServerControl]>([:])
    private let state = Mutex(State())

    init(host: String) {
        Self.controls.withLock { $0[host] = self }
    }

    var jmapRequests: Int { state.withLock { $0.jmapRequests } }
    var streamRequests: Int { state.withLock { $0.streamRequests } }
    var openStreams: Int { state.withLock { $0.streams.count } }
    var sessionRequests: Int { state.withLock { $0.sessionRequests } }

    func failJMAP(_ status: Int?) { state.withLock { $0.jmapStatus = status } }
    func failEvents(_ status: Int?) { state.withLock { $0.eventsStatus = status } }
    /// Leaves `GET /jmap/session` unanswered.
    func holdSession(_ holds: Bool) { state.withLock { $0.holdsSession = holds } }
    func closeStreamsAtOnce() { state.withLock { $0.closesStreamsAtOnce = true } }

    /// Ends every open stream, as a server or a network does.
    func dropStreams() {
        let streams = state.withLock { state in
            defer { state.streams = [] }
            return state.streams
        }
        for stream in streams {
            stream.client?.urlProtocolDidFinishLoading(stream)
        }
    }

    /// Has the server ping the open streams.
    func ping() {
        for stream in state.withLock({ $0.streams }) {
            stream.client?.urlProtocol(stream, didLoad: Data("event: ping\ndata: {\"interval\":1}\n\n".utf8))
        }
    }

    static func intercept(_ request: MockURLProtocol, host: String, path: String) -> Bool {
        guard let control = controls.withLock({ $0[host] }) else { return false }
        if path == "/.well-known/jmap" {
            return control.state.withLock { state in
                state.sessionRequests += 1
                return state.holdsSession
            }
        }
        guard path == "/jmap" || path == "/events" else { return false }
        let status: Int? = control.state.withLock { state in
            if path == "/jmap" {
                state.jmapRequests += 1
                return state.jmapStatus
            }
            state.streamRequests += 1
            return state.eventsStatus
        }
        if path == "/events", status == nil {
            control.state.withLock { $0.unanswered.append(request) }
            return true
        }
        guard let status, let url = request.request.url else { return false }
        control.respond(to: request, url: url, path: path, status: status)
        return true
    }

    /// Accepts the stream requests left waiting.
    func answerStreams() {
        let waiting = state.withLock { state in
            state.eventsStatus = 200
            defer { state.unanswered = [] }
            return state.unanswered
        }
        for request in waiting {
            respond(to: request, url: request.request.url!, path: "/events", status: 200)
        }
    }

    private func respond(to request: MockURLProtocol, url: URL, path: String, status: Int) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": path == "/events" ? "text/event-stream" : "text/plain"]
        )!
        request.client?.urlProtocol(request, didReceive: response, cacheStoragePolicy: .notAllowed)
        if path == "/events", status == 200 {
            request.client?.urlProtocol(request, didLoad: Data(": connected\n\n".utf8))
            if state.withLock({ $0.closesStreamsAtOnce }) {
                request.client?.urlProtocolDidFinishLoading(request)
            } else {
                state.withLock { $0.streams.append(request) }
            }
        } else {
            request.client?.urlProtocolDidFinishLoading(request)
        }
    }

    static func stopped(_ request: MockURLProtocol) {
        for control in controls.withLock({ Array($0.values) }) {
            control.state.withLock {
                $0.streams.removeAll { $0 === request }
                $0.unanswered.removeAll { $0 === request }
            }
        }
    }
}

@Suite("Keeping synced and listening")
struct LiveSyncTests {
    private struct Fixture {
        let backend: MockJMAPBackend
        let server: MockServerControl
        let database: AppGroupDatabase
        let engine: SyncEngine
    }

    private static let quickRetry = JMAPEventSource.ReconnectPolicy(initialDelay: 0.05, maxDelay: 0.2)

    private func makeFixture(
        bootstrapped: Bool = true,
        retry: JMAPEventSource.ReconnectPolicy = quickRetry,
        pingSeconds: Int = 60
    ) async throws -> Fixture {
        let backend = MockJMAPBackend()
        await backend.seedDefaultMailboxes()
        let database = try AppGroupDatabase.openInMemory()
        let engine = SyncEngine(
            accountId: "acc-test",
            client: await backend.makeClient(),
            database: database,
            configuration: SyncEngineConfiguration(
                liveRetryPolicy: retry,
                livePingSeconds: pingSeconds
            )
        )
        if bootstrapped {
            _ = try await engine.bootstrap()
            await engine.waitForOlderMail()
        }
        return Fixture(backend: backend, server: MockServerControl(host: backend.host), database: database, engine: engine)
    }

    private func finish(_ fixture: Fixture) async {
        await fixture.engine.stopListening()
        await fixture.backend.teardown()
    }

    /// Mail that only a delta sync can find.
    private func deliver(_ id: String, to backend: MockJMAPBackend) async {
        await backend.putEmail(Email(
            id: id,
            threadId: "th-\(id)",
            mailboxIds: ["mb-inbox": true],
            keywords: [:],
            receivedAt: Date(),
            subject: "Live"
        ))
        let old = await backend.emailState
        await backend.scriptChanges(
            method: "Email/changes",
            sinceState: old,
            response: ChangesResponse(
                accountId: "acc-test",
                oldState: old,
                newState: "after-\(id)",
                hasMoreChanges: false,
                created: [id],
                updated: [],
                destroyed: []
            )
        )
        await backend.setEmailState("after-\(id)")
    }

    private func isStored(_ id: String, in database: AppGroupDatabase) async throws -> Bool {
        try await database.reader.read { db in
            try EmailRecord.fetchOne(accountId: "acc-test", id: id, in: db) != nil
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func isListeningAndSynced(_ fixture: Fixture) async -> Bool {
        await fixture.engine.status == .listening
    }

    private func isFailed(_ engine: SyncEngine) async -> Bool {
        if case .failed = await engine.status { return true }
        return false
    }

    private func hasNoSyncRunning(_ engine: SyncEngine) async -> Bool {
        await !engine.isSyncing
    }

    private final class StatusBox: Sendable {
        let statuses = Mutex<[SyncStatus]>([])
    }

    @Test("A first sync that fails is retried until it works, and listening starts without help")
    func firstSyncRetries() async throws {
        let fixture = try await makeFixture()
        await deliver("em-new", to: fixture.backend)
        fixture.server.failJMAP(503)

        await fixture.engine.startListening()
        #expect(try await waitUntil { await isFailed(fixture.engine) })
        let box = StatusBox()
        let stream = await fixture.engine.statusUpdates()
        let recorder = Task {
            for await status in stream { box.statuses.withLock { $0.append(status) } }
        }
        let attempts = fixture.server.jmapRequests
        #expect(try await waitUntil { fixture.server.jmapRequests >= attempts + 3 })
        // Retrying doesn't hide the failure, not even for a moment.
        let during = box.statuses.withLock { $0 }
        #expect(during.allSatisfy { if case .failed = $0 { true } else { false } })

        fixture.server.failJMAP(nil)
        #expect(try await waitUntil { try await isStored("em-new", in: fixture.database) })
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        #expect(fixture.server.openStreams == 1)
        recorder.cancel()
        await finish(fixture)
    }

    @Test("A bootstrap that fails is retried until it works, and listening starts without help")
    func bootstrapRetries() async throws {
        let fixture = try await makeFixture(bootstrapped: false)
        fixture.server.failJMAP(503)

        await fixture.engine.startListening()
        #expect(try await waitUntil { await isFailed(fixture.engine) && fixture.server.jmapRequests >= 3 })

        fixture.server.failJMAP(nil)
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        #expect(fixture.server.openStreams == 1)
        let token = try await fixture.database.reader.read { db in
            try String.fetchOne(db, sql: "SELECT stateToken FROM sync_states WHERE dataType = 'Email'")
        }
        #expect(token == "e1")
        await finish(fixture)
    }

    private func syncCount(_ backend: MockJMAPBackend) async -> Int {
        await backend.recordedRequests.flatMap(\.methodCalls).filter { $0.name == "Email/changes" }.count
    }

    /// Holds back requests calling `method` until the gate opens.
    private func hold(_ method: String, on backend: MockJMAPBackend) async -> Gate {
        let gate = Gate()
        await backend.setCustomMethodHandler { call, _ in
            if call.name == method, !gate.isOpen.withLock({ $0 }) {
                gate.arrivals.withLock { $0 += 1 }
                while !gate.isOpen.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            return nil
        }
        return gate
    }

    private final class Gate: Sendable {
        let isOpen = Mutex(false)
        let arrivals = Mutex(0)
    }

    /// Something for a sync to send before it reads anything.
    private func queueChange(_ fixture: Fixture) async throws {
        await deliver("em-mine", to: fixture.backend)
        _ = try await fixture.engine.syncNow()
        await fixture.engine.waitForOlderMail()
        await fixture.engine.stopBackgroundFetches()
        _ = try await fixture.engine.outbox.enqueueEmailPatch(emailIds: ["em-mine"], patch: {
            var patch = PatchObject()
            patch.setKeyword(EmailKeyword.seen, present: true)
            return patch
        }())
        await fixture.backend.clearRecordedRequests()
    }

    @Test("The first sync doesn't wait for the stream, which gets one catch-up if it connects later")
    func syncDoesNotWaitForStream() async throws {
        let fixture = try await makeFixture()
        await fixture.backend.clearRecordedRequests()
        fixture.server.failEvents(nil)
        await deliver("em-new", to: fixture.backend)
        await fixture.engine.startListening()
        #expect(try await waitUntil { try await isStored("em-new", in: fixture.database) })
        #expect(await syncCount(fixture.backend) == 1)

        // Connecting late asks for one catch-up.
        fixture.server.answerStreams()
        #expect(try await waitUntil { await syncCount(fixture.backend) == 2 })
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await syncCount(fixture.backend) == 2)
        await finish(fixture)
    }

    @Test("A launch, a return or a reconnect makes one pass, and one more for what came before the stream", arguments: ["launch", "return", "online"])
    func passesPerStart(start: String) async throws {
        let fixture = try await makeFixture()
        switch start {
        case "return":
            await fixture.engine.startListening()
            #expect(try await waitUntil { await isListeningAndSynced(fixture) })
            await fixture.engine.stopForBackground(within: .seconds(1))
        case "online":
            await fixture.engine.setNetworkAvailable(false)
            await fixture.engine.startListening()
        default:
            break
        }
        await fixture.backend.clearRecordedRequests()
        let streams = fixture.server.streamRequests
        fixture.server.failEvents(nil)
        await deliver("em-away", to: fixture.backend)

        if start == "online" {
            await fixture.engine.setNetworkAvailable(true)
        }
        // The account becoming active, and then the scene.
        await fixture.engine.startListening()
        await fixture.engine.startListening()
        #expect(try await waitUntil { try await isStored("em-away", in: fixture.database) })
        #expect(try await waitUntil { await hasNoSyncRunning(fixture.engine) })
        #expect(await syncCount(fixture.backend) == 1)

        // Too late for the pass, and before the server had anyone to announce it to.
        await deliver("em-between", to: fixture.backend)
        fixture.server.answerStreams()
        #expect(try await waitUntil { try await isStored("em-between", in: fixture.database) })
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await syncCount(fixture.backend) == 2)
        #expect(fixture.server.streamRequests == streams + 1)
        await finish(fixture)
    }

    @Test("Coming back from a glance elsewhere asks for nothing while the stream is connected")
    func glanceAsksForNothing() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await fixture.engine.waitForOlderMail()
        try await Task.sleep(for: .milliseconds(100))
        let (jmap, streams) = (fixture.server.jmapRequests, fixture.server.streamRequests)
        for _ in 0..<3 {
            await fixture.engine.startListening()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(fixture.server.jmapRequests == jmap)
        #expect(fixture.server.streamRequests == streams)
        await finish(fixture)
    }

    @Test("Coming back while the stream is down catches up at once, without waiting out its backoff")
    func glanceWithoutStreamCatchesUp() async throws {
        let fixture = try await makeFixture(retry: .init(initialDelay: 60, maxDelay: 60))
        fixture.server.failEvents(503)
        await fixture.engine.startListening()
        #expect(try await waitUntil {
            let isDown = await fixture.engine.isEventStreamConnected == false
            let idle = await hasNoSyncRunning(fixture.engine)
            return isDown && idle
        })

        await deliver("em-missed", to: fixture.backend)
        fixture.server.failEvents(200)
        await fixture.engine.startListening()
        #expect(try await waitUntil { try await isStored("em-missed", in: fixture.database) })
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await finish(fixture)
    }

    @Test("A stream whose pings stopped is not trusted on coming back, one that pings is")
    func silentStreamIsReplaced() async throws {
        let fixture = try await makeFixture(pingSeconds: 1)
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(500))
            fixture.server.ping()
        }
        try await Task.sleep(for: .milliseconds(100))
        await fixture.engine.startListening()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.server.streamRequests == 1)

        await deliver("em-missed", to: fixture.backend)
        try await Task.sleep(for: .milliseconds(1_500))
        await fixture.engine.startListening()
        #expect(try await waitUntil { try await isStored("em-missed", in: fixture.database) })
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        #expect(fixture.server.streamRequests == 2)
        await finish(fixture)
    }

    @Test("A stream left over from when time in the background ran out is not trusted")
    func streamFromBeforeExpiryIsReplaced() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await deliver("em-missed", to: fixture.backend)

        // Suspended before the task ran, and back before it does.
        let abandoning = fixture.engine.abandonForExpiry()
        abandoning.cancel()
        fixture.engine.resumeSending()
        await abandoning.value
        #expect(await fixture.engine.isListening)

        await fixture.engine.startListening()
        #expect(try await waitUntil { try await isStored("em-missed", in: fixture.database) })
        #expect(fixture.server.streamRequests == 2)
        await finish(fixture)
    }

    @Test("A stream that connects before the sync reads anything needs no second sync")
    func earlyConnectionTakesOneSync() async throws {
        let fixture = try await makeFixture()
        try await queueChange(fixture)
        let gate = await hold("Email/set", on: fixture.backend)
        await fixture.engine.startListening()
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        #expect(try await waitUntil { await fixture.engine.isEventStreamConnected == true })
        gate.isOpen.withLock { $0 = true }
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await syncCount(fixture.backend) == 1)
        await finish(fixture)
    }

    @Test("Stopping cancels a hanging sync, shows no failure and keeps the change being sent", arguments: ["Email/set", "Email/changes"])
    func stopCancelsSync(method: String) async throws {
        let fixture = try await makeFixture()
        try await queueChange(fixture)
        let gate = await hold(method, on: fixture.backend)
        await fixture.engine.startListening()
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } >= 1 })

        let clock = ContinuousClock()
        let took = await clock.measure { await fixture.engine.stopListening() }
        #expect(took < .seconds(2))
        #expect(await isFailed(fixture.engine) == false)
        let states = try await fixture.database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT state FROM pending_mutations")
        }
        #expect(!states.contains(PendingMutationState.failed.rawValue))

        // A start right after gets the change out.
        gate.isOpen.withLock { $0 = true }
        await fixture.engine.startListening()
        #expect(try await waitUntil {
            try await fixture.database.reader.read { db in
                try String.fetchAll(db, sql: "SELECT state FROM pending_mutations")
                    .allSatisfy { $0 == PendingMutationState.acked.rawValue }
            }
        })
        await finish(fixture)
    }

    @Test("Stopping doesn't wait for a hanging session request", arguments: [false, true])
    func stopCancelsSessionDiscovery(bootstrapped: Bool) async throws {
        let fixture = try await makeFixture(bootstrapped: bootstrapped)
        // As after the server says the session changed.
        await fixture.engine.client.invalidateSession()
        fixture.server.holdSession(true)
        await fixture.engine.startListening()
        #expect(try await waitUntil { fixture.server.sessionRequests >= 1 })
        try await Task.sleep(for: .milliseconds(100))

        let took = await ContinuousClock().measure { await fixture.engine.stopListening() }
        #expect(took < .seconds(2))
        #expect(await isFailed(fixture.engine) == false)

        fixture.server.holdSession(false)
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await finish(fixture)
    }

    @Test("A stream that closes at once is backed off from, and so are the syncs it asks for")
    func flappingStreamBacksOff() async throws {
        let fixture = try await makeFixture(retry: .init(initialDelay: 0.1, maxDelay: 30, jitterFraction: 0))
        await fixture.backend.clearRecordedRequests()
        fixture.server.closeStreamsAtOnce()
        await fixture.engine.startListening()
        try await Task.sleep(for: .milliseconds(1_200))
        // Connections at 0, 0.1, 0.3 and 0.7s.
        #expect((2...4).contains(fixture.server.streamRequests))
        #expect(await syncCount(fixture.backend) <= 5)
        await finish(fixture)
    }

    @Test("A sync after a rejected token was replaced brings live updates back")
    func recoversAfterUnauthorized() async throws {
        let fixture = try await makeFixture()
        fixture.server.failJMAP(401)
        fixture.server.failEvents(401)
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isFailed(fixture.engine) })
        // A sync asked for before the failed one is over would join it.
        #expect(try await waitUntil { await hasNoSyncRunning(fixture.engine) })

        fixture.server.failJMAP(nil)
        fixture.server.failEvents(200)
        _ = try await fixture.engine.syncNow()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await finish(fixture)
    }

    @Test("A sync that covered an owed one and is then cancelled leaves it owed, and it is made")
    func cancelledSyncLeavesItOwed() async throws {
        let fixture = try await makeFixture(retry: .init(initialDelay: 0.3, maxDelay: 0.3, jitterFraction: 0))
        fixture.server.failEvents(nil)
        fixture.server.failJMAP(503)
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isFailed(fixture.engine) })
        await deliver("em-new", to: fixture.backend)
        let gate = await hold("Email/changes", on: fixture.backend)
        fixture.server.failJMAP(nil)

        // Under way when the retry falls due, which it makes needless.
        let refresh = Task { try await fixture.engine.syncNow() }
        #expect(try await waitUntil { gate.arrivals.withLock { $0 } == 1 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(gate.arrivals.withLock { $0 } == 1)
        refresh.cancel()
        _ = await refresh.result
        gate.isOpen.withLock { $0 = true }

        #expect(try await waitUntil { try await isStored("em-new", in: fixture.database) })
        await finish(fixture)
    }

    @Test("A dropped stream reconnects and catches up")
    func reconnectCatchesUp() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })

        await deliver("em-missed", to: fixture.backend)
        fixture.server.dropStreams()
        #expect(try await waitUntil { try await isStored("em-missed", in: fixture.database) })
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        #expect(fixture.server.openStreams == 1)
        await finish(fixture)
    }

    @Test("A sync by any route reopens a stream that had been given up on")
    func streamGivenUpIsReopened() async throws {
        // Long enough that only the sync can be what reopens it.
        let fixture = try await makeFixture(retry: .init(initialDelay: 60, maxDelay: 60))
        fixture.server.failEvents(403)
        await fixture.backend.clearRecordedRequests()
        await fixture.engine.startListening()
        // The first sync has to be over, or the one below only joins it, and the stream known to be down.
        #expect(try await waitUntil {
            let synced = await syncCount(fixture.backend) == 1
            let idle = await hasNoSyncRunning(fixture.engine)
            let isDown = await fixture.engine.isEventStreamConnected == false
            return synced && idle && isDown
        })
        #expect(fixture.server.streamRequests == 1)

        fixture.server.failEvents(200)
        _ = try await fixture.engine.syncNow()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await finish(fixture)
    }

    @Test("Nothing is tried while offline or stopped, and coming back tries at once")
    func offlineAndStopped() async throws {
        let fixture = try await makeFixture()
        fixture.server.failJMAP(503)
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isFailed(fixture.engine) })

        for pause in ["offline", "stopped"] {
            if pause == "offline" {
                await fixture.engine.setNetworkAvailable(false)
            } else {
                await fixture.engine.stopListening()
            }
            #expect(try await waitUntil { await hasNoSyncRunning(fixture.engine) })
            // A request already on its way may still arrive.
            try await Task.sleep(for: .milliseconds(100))
            let (jmap, streams) = (fixture.server.jmapRequests, fixture.server.streamRequests)
            try await Task.sleep(for: .milliseconds(500))
            #expect(fixture.server.jmapRequests == jmap, "\(pause)")
            #expect(fixture.server.streamRequests == streams, "\(pause)")
            #expect(fixture.server.openStreams == 0, "\(pause)")

            fixture.server.failJMAP(nil)
            await deliver("em-\(pause)", to: fixture.backend)
            if pause == "offline" {
                await fixture.engine.setNetworkAvailable(true)
            } else {
                await fixture.engine.startListening()
            }
            #expect(try await waitUntil { try await isStored("em-\(pause)", in: fixture.database) })
            #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        }
        await finish(fixture)
    }

    @Test("A start straight after a stop works, whatever the stop interrupted", arguments: [false, true])
    func restart(bootstrapped: Bool) async throws {
        let fixture = try await makeFixture(bootstrapped: bootstrapped)
        for delay in [0, 1, 5, 20] {
            await fixture.engine.startListening()
            try await Task.sleep(for: .milliseconds(delay))
            async let stopped: Void = fixture.engine.stopListening()
            await stopped
        }
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isListeningAndSynced(fixture) })
        await finish(fixture)
    }

    @Test("A rejected token is not retried forever")
    func unauthorizedStops() async throws {
        let fixture = try await makeFixture()
        fixture.server.failJMAP(401)
        fixture.server.failEvents(401)
        await fixture.engine.startListening()
        #expect(try await waitUntil { await isFailed(fixture.engine) })
        #expect(try await waitUntil { await hasNoSyncRunning(fixture.engine) })

        try await Task.sleep(for: .milliseconds(300))
        let (jmap, streams) = (fixture.server.jmapRequests, fixture.server.streamRequests)
        try await Task.sleep(for: .milliseconds(700))
        #expect(fixture.server.jmapRequests == jmap)
        #expect(fixture.server.streamRequests == streams)
        #expect(await isFailed(fixture.engine))
        await finish(fixture)
    }
}
