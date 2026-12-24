import Foundation
import Network
import Synchronization
import Testing
@testable import JMAPClient

@Suite("Blob Transfer & EventSource SSE")
struct BlobAndEventSourceTests {
    @Test("Expands downloadUrl and uploadUrl templates with strict RFC 6570 percent-encoding")
    func blobURLTemplateExpansion() throws {
        let transfer = JMAPBlobTransfer(
            session: TestFixtures.makeSession(),
            authProvider: BearerTokenAuthProvider(token: "tok")
        )

        let downloadURL = try transfer.downloadURL(
            accountId: "acc/1",
            blobId: "blob+id#1",
            type: "application/pdf",
            name: "Q4 Report (Final).pdf"
        )
        #expect(
            downloadURL.absoluteString
                == "https://jmap.test/download/acc%2F1/blob%2Bid%231/Q4%20Report%20%28Final%29.pdf?type=application%2Fpdf"
        )

        let uploadURL = try transfer.uploadURL(accountId: "acc/1")
        #expect(uploadURL.absoluteString == "https://jmap.test/upload/acc%2F1/")

        // RFC 6570 Level 3 form-style query expansion {?types,closeafter,ping}
        let expandedQuery = try JMAPURITemplate.expand(
            "https://jmap.test/events{?types,closeafter,ping}",
            variables: ["types": "Email,Mailbox", "closeafter": "no", "ping": "60"]
        )
        #expect(expandedQuery.absoluteString == "https://jmap.test/events?types=Email%2CMailbox&closeafter=no&ping=60")

        // Unexpanded placeholder must fail instead of silently percent-encoding '{...}'
        #expect(throws: JMAPError.self) {
            _ = try JMAPURITemplate.expand("https://jmap.test/{missing}", variables: [:])
        }
    }

    @Test("Uploads blobs from Data and streaming fileURL, and downloads via Data and AsyncBytes stream")
    func blobUploadAndDownloadStreaming() async throws {
        let uploadJSON = """
        {"accountId": "acc-1", "blobId": "b-900", "type": "application/pdf", "size": 11}
        """
        let payload = Data("hello world".utf8)

        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: uploadJSON)),
            .response(MockHTTPResponse(string: uploadJSON)),
            .response(MockHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/pdf"],
                chunks: [Data("hello ".utf8), Data("world".utf8)]
            )),
            .response(MockHTTPResponse(
                statusCode: 206,
                headers: ["Content-Type": "application/pdf", "Content-Range": "bytes 0-4/11"],
                body: Data("hello".utf8)
            )),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let transfer = try await client.blobTransfer()

        // 1. In-memory upload
        let res1 = try await transfer.upload(accountId: "acc-1", data: payload, contentType: "application/pdf")
        #expect(res1.blobId == "b-900")
        #expect(transport.requests[0].body == payload)
        #expect(transport.requests[0].header("Content-Type") == "application/pdf")

        // 2. Streaming file upload
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("jmap-upload-\(UUID().uuidString).pdf")
        try payload.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let res2 = try await transfer.upload(accountId: "acc-1", fileURL: tmpFile, contentType: "application/pdf")
        #expect(res2.blobId == "b-900")
        #expect(transport.requests[1].body == payload)

        // 3. Streaming download via AsyncBytes
        let (bytes, httpStream) = try await transfer.downloadStream(
            accountId: "acc-1",
            blobId: "b-900",
            type: "application/pdf",
            name: "doc.pdf"
        )
        #expect(httpStream.statusCode == 200)
        var collected = Data()
        for try await byte in bytes {
            collected.append(byte)
        }
        #expect(collected == payload)

        // 4. Range download
        let (slice, httpRange) = try await transfer.downloadData(
            accountId: "acc-1",
            blobId: "b-900",
            type: "application/pdf",
            name: "doc.pdf",
            byteRange: 0...4
        )
        #expect(httpRange.statusCode == 206)
        #expect(slice == Data("hello".utf8))
        #expect(transport.requests[3].header("Range") == "bytes=0-4")
    }

    @Test("SSEParser handles comments, multi-line data, CRLF, Last-Event-ID, standalone retry, empty event, and size cap")
    func sseParserSpecCompliance() throws {
        var parser = SSEParser(maxFrameBytes: 2048)
        let raw = """
        : keepalive comment\r
        retry: 2500\r
        \r
        event: ping\r
        data: {"interval": 60}\r
        \r
        id: evt-42\r
        event: state\r
        data: {"@type":"StateChange",\r
        data: "changed":{"acc-1":{"Email":"s12","Mailbox":"m4"}}}\r
        \r
        event:\r
        data: {"@type":"StateChange","changed":{"acc-1":{"Thread":"t9"}}}\r
        \r
        """

        let events = try parser.feed(Data(raw.utf8))
        #expect(events.count == 3)
        #expect(parser.lastEventId == "evt-42")
        #expect(parser.retryMilliseconds == 2500)

        // First event is ping -> ignored by decodeStateChange
        #expect(JMAPEventSource.decodeStateChange(from: events[0]) == nil)

        // Second event is multi-line StateChange
        #expect(events[1].id == "evt-42")
        #expect(events[1].retryMilliseconds == 2500)
        let stateChange = JMAPEventSource.decodeStateChange(from: events[1])
        #expect(stateChange?.state(for: "acc-1", type: "Email") == "s12")
        #expect(stateChange?.state(for: "acc-1", type: "Mailbox") == "m4")

        // Third event had empty `event:` -> treated as default message and decoded
        let thirdChange = JMAPEventSource.decodeStateChange(from: events[2])
        #expect(thirdChange?.state(for: "acc-1", type: "Thread") == "t9")

        // Exceeding maxFrameBytes throws instead of buffering unboundedly
        var tinyParser = SSEParser(maxFrameBytes: 1024)
        let hugeLine = Data(repeating: UInt8(ascii: "a"), count: 1500)
        #expect(throws: JMAPError.self) {
            _ = try tinyParser.feed(hugeLine)
        }
    }

    @Test("JMAPEventSource expands URL, streams StateChange events, and reconnects with Last-Event-ID after transient errors")
    func eventSourceStreamingAndReconnect() async throws {
        let sse1 = "id: e-1\nevent: state\ndata: {\"@type\":\"StateChange\",\"changed\":{\"acc-1\":{\"Email\":\"s1\"}}}\n\n"
        let sse2 = "id: e-2\nevent: state\ndata: {\"@type\":\"StateChange\",\"changed\":{\"acc-1\":{\"Email\":\"s2\",\"Thread\":\"t2\"}}}\n\n"

        let transport = MockTransport(responses: [
            // First connection delivers event 1 then closes
            .response(MockHTTPResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"], chunks: [Data(sse1.utf8)])),
            // Second attempt hits transient 503 -> triggers backoff retry
            .response(MockHTTPResponse(statusCode: 503, string: "Unavailable")),
            // Third attempt succeeds and delivers event 2
            .response(MockHTTPResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"], chunks: [Data(sse2.utf8)])),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let eventSource = try await client.eventSource(
            types: ["Email", "Thread"],
            closeAfter: .no,
            pingInterval: 30,
            reconnectPolicy: .init(initialDelay: 0.01, maxDelay: 0.05, multiplier: 2.0, jitterFraction: 0, maxConsecutiveFailures: 5)
        )

        let resolved = try eventSource.resolvedURL()
        #expect(resolved.absoluteString == "https://jmap.test/events?types=Email%2CThread&closeafter=no&ping=30")

        var received: [StateChange] = []
        for try await change in eventSource.stateChanges() {
            received.append(change)
            if received.count == 2 {
                break
            }
        }

        #expect(received.count == 2)
        #expect(received[0].state(for: "acc-1", type: "Email") == "s1")
        #expect(received[1].state(for: "acc-1", type: "Email") == "s2")
        #expect(received[1].state(for: "acc-1", type: "Thread") == "t2")

        // Reconnect requests must carry Last-Event-ID from first stream
        #expect(transport.requests.count >= 3)
        #expect(transport.requests[0].header("Last-Event-ID") == nil)
        #expect(transport.requests[1].header("Last-Event-ID") == "e-1")
        #expect(transport.requests[2].header("Last-Event-ID") == "e-1")
    }

    @Test("JMAPEventSource stops immediately on HTTP 401 and computes bounded exponential backoff")
    func eventSource401AndBackoffMath() async throws {
        let policy = JMAPEventSource.ReconnectPolicy(
            initialDelay: 1.0,
            maxDelay: 10.0,
            multiplier: 2.0,
            jitterFraction: 0.0
        )
        #expect(policy.delay(forAttempt: 1) == 1.0)
        #expect(policy.delay(forAttempt: 2) == 2.0)
        #expect(policy.delay(forAttempt: 3) == 4.0)
        #expect(policy.delay(forAttempt: 4) == 8.0)
        #expect(policy.delay(forAttempt: 5) == 10.0)

        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(statusCode: 401, string: "Expired")),
        ])
        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let eventSource = try await client.eventSource(
            reconnectPolicy: .init(initialDelay: 0.01, maxDelay: 0.05, maxConsecutiveFailures: 5)
        )

        do {
            for try await _ in eventSource.stateChanges() {
                Issue.record("Should not yield on 401")
            }
            Issue.record("Expected JMAPError.unauthorized")
        } catch let error as JMAPError {
            guard case .unauthorized = error else {
                Issue.record("Expected unauthorized, got \(error)")
                return
            }
            #expect(transport.requests.count == 1)
        }

        // Non-retryable 403 must also stop immediately without looping
        let transport403 = MockTransport(responses: [
            .response(MockHTTPResponse(statusCode: 403, string: "Forbidden")),
        ])
        let client403 = await TestFixtures.makeClient(transport: transport403, session: TestFixtures.makeSession())
        let es403 = try await client403.eventSource(
            reconnectPolicy: .init(initialDelay: 0.01, maxDelay: 0.05, maxConsecutiveFailures: 5)
        )
        do {
            for try await _ in es403.stateChanges() {
                Issue.record("Should not yield on 403")
            }
            Issue.record("Expected JMAPError.httpStatus(403)")
        } catch let error as JMAPError {
            #expect(error == .httpStatus(code: 403, body: nil))
            #expect(transport403.requests.count == 1)
        }
    }

    /// Accepts connections and answers each with the start of an event stream, then says no more.
    private final class SilentServer: Sendable {
        private let listener: NWListener
        let connections = Mutex<[NWConnection]>([])

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
        }

        func start() async throws -> UInt16 {
            let queue = DispatchQueue(label: "silent-server")
            listener.newConnectionHandler = { [weak self] connection in
                self?.connections.withLock { $0.append(connection) }
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n: connected\n\n"
                    connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
                }
            }
            listener.start(queue: queue)
            for _ in 0..<500 {
                if let port = listener.port?.rawValue, port != 0 { return port }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw URLError(.cannotConnectToHost)
        }

        func stop() {
            listener.cancel()
            connections.withLock { $0 }.forEach { $0.cancel() }
        }
    }

    @Test("A connection that has gone silent, pings included, is taken for dead and replaced")
    func silentConnectionIsReplaced() async throws {
        let server = try SilentServer()
        let port = try await server.start()
        defer { server.stop() }
        func source(silenceTimeout: TimeInterval?) -> JMAPEventSource {
            JMAPEventSource(
                eventSourceUrlTemplate: "http://127.0.0.1:\(port)/events?types={types}&closeafter={closeafter}&ping={ping}",
                authProvider: BearerTokenAuthProvider(token: "token"),
                urlSession: URLSession(configuration: .ephemeral),
                silenceTimeout: silenceTimeout,
                reconnectPolicy: .init(initialDelay: 0.05, maxDelay: 0.05)
            )
        }
        // Two pings missed.
        #expect(source(silenceTimeout: nil).pingInterval == 60)
        #expect(source(silenceTimeout: nil).silenceTimeout == 120)

        let reports = Mutex<[Bool]>([])
        let changes = source(silenceTimeout: 1).stateChanges { isConnected in
            reports.withLock { $0.append(isConnected) }
        }
        let reading = Task { for try await _ in changes {} }
        for _ in 0..<1_000 where reports.withLock({ $0.count }) < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        reading.cancel()
        #expect(reports.withLock { Array($0.prefix(3)) } == [true, false, true])
        #expect(server.connections.withLock { $0.count } >= 2)
    }
}
