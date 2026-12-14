import Foundation
import JMAPClient

/// Captured HTTP request delivered to `MockURLProtocol`, including fully drained `httpBodyStream`.
struct RecordedRequest: Sendable {
    let url: URL?
    let method: String?
    let headers: [String: String]
    let body: Data?

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func decodeBody<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        guard let body else {
            throw NSError(domain: "MockURLProtocol", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing request body"])
        }
        return try JMAPCoding.makeDecoder().decode(T.self, from: body)
    }

    func jsonBody() throws -> JSONValue {
        try decodeBody(JSONValue.self)
    }
}

struct MockHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let chunks: [Data]

    init(
        statusCode: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json"],
        body: Data = Data()
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = body.isEmpty ? [] : [body]
    }

    init(
        statusCode: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json"],
        string: String
    ) {
        self.init(statusCode: statusCode, headers: headers, body: Data(string.utf8))
    }

    init(
        statusCode: Int = 200,
        headers: [String: String] = ["Content-Type": "text/event-stream"],
        chunks: [Data]
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = chunks
    }

    static func json(_ value: some Encodable, statusCode: Int = 200, headers: [String: String] = [:]) throws -> MockHTTPResponse {
        var allHeaders = ["Content-Type": "application/json"]
        for (k, v) in headers { allHeaders[k] = v }
        let data = try JMAPCoding.makeEncoder().encode(value)
        return MockHTTPResponse(statusCode: statusCode, headers: allHeaders, body: data)
    }
}

enum MockOutcome: Sendable {
    case response(MockHTTPResponse)
    case error(URLError.Code)
}

/// Thread-safe, per-test isolated `URLProtocol` mock keyed by `X-Mock-Session-Id`.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    static let sessionHeader = "X-Mock-Session-Id"

    typealias Handler = @Sendable (RecordedRequest) throws -> MockOutcome

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]

    static func register(sessionId: String, handler: @escaping Handler) {
        lock.lock()
        handlers[sessionId] = handler
        lock.unlock()
    }

    static func unregister(sessionId: String) {
        lock.lock()
        handlers.removeValue(forKey: sessionId)
        lock.unlock()
    }

    private static func handler(for sessionId: String) -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[sessionId]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: sessionHeader) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let sessionId = request.value(forHTTPHeaderField: Self.sessionHeader),
              let handler = Self.handler(for: sessionId) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        let bodyData = Self.extractBody(from: request)
        let recorded = RecordedRequest(
            url: request.url,
            method: request.httpMethod,
            headers: request.allHTTPHeaderFields ?? [:],
            body: bodyData
        )

        do {
            let outcome = try handler(recorded)
            switch outcome {
            case .error(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case .response(let mock):
                guard let url = request.url,
                      let httpResponse = HTTPURLResponse(
                        url: url,
                        statusCode: mock.statusCode,
                        httpVersion: "HTTP/1.1",
                        headerFields: mock.headers
                      ) else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
                for chunk in mock.chunks {
                    client?.urlProtocol(self, didLoad: chunk)
                }
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

/// Convenient per-test harness owning an isolated `URLSession`, request recorder, and queued mock responses.
final class MockTransport: @unchecked Sendable {
    let sessionId: String
    let urlSession: URLSession

    private let lock = NSLock()
    private var recordedRequests: [RecordedRequest] = []
    private var responseQueue: [MockOutcome] = []
    private var dynamicHandler: (@Sendable (RecordedRequest) throws -> MockOutcome)?

    init(
        responses: [MockOutcome] = [],
        handler: (@Sendable (RecordedRequest) throws -> MockOutcome)? = nil
    ) {
        self.sessionId = UUID().uuidString
        self.responseQueue = responses
        self.dynamicHandler = handler

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [MockURLProtocol.sessionHeader: sessionId]
        self.urlSession = URLSession(configuration: config)

        MockURLProtocol.register(sessionId: sessionId) { [weak self] request in
            guard let self else {
                return .error(.cancelled)
            }
            return try self.handle(request)
        }
    }

    deinit {
        MockURLProtocol.unregister(sessionId: sessionId)
    }

    var requests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    func enqueue(_ response: MockHTTPResponse) {
        lock.lock()
        responseQueue.append(.response(response))
        lock.unlock()
    }

    func enqueueError(_ code: URLError.Code) {
        lock.lock()
        responseQueue.append(.error(code))
        lock.unlock()
    }

    private func handle(_ request: RecordedRequest) throws -> MockOutcome {
        lock.lock()
        recordedRequests.append(request)
        let nextQueued: MockOutcome? = responseQueue.isEmpty ? nil : responseQueue.removeFirst()
        let fallback = dynamicHandler
        lock.unlock()

        if let nextQueued {
            return nextQueued
        }
        if let fallback {
            return try fallback(request)
        }
        return .error(.badServerResponse)
    }
}

/// Standard test session fixtures.
enum TestFixtures {
    static let sessionURL = URL(string: "https://jmap.test/.well-known/jmap")!
    static let apiURL = "https://jmap.test/jmap"

    static func makeSession(
        maxObjectsInGet: Int = 50,
        maxCallsInRequest: Int = 16,
        maxSizeRequest: Int64 = 10_000_000,
        includeContacts: Bool = true,
        maxDelayedSend: Int = 2_592_000,
        futureRelease: [String] = ["for", "until"]
    ) -> JMAPSession {
        var topCaps: [String: JSONValue] = [
            JMAPCapability.core: [
                "maxSizeUpload": 50_000_000,
                "maxConcurrentUpload": 4,
                "maxSizeRequest": .int(maxSizeRequest),
                "maxConcurrentRequests": 4,
                "maxCallsInRequest": .int(Int64(maxCallsInRequest)),
                "maxObjectsInGet": .int(Int64(maxObjectsInGet)),
                "maxObjectsInSet": 500,
                "collationAlgorithms": ["i;ascii-numeric", "i;ascii-casemap", "i;unicode-casemap"],
            ],
            JMAPCapability.mail: [:],
            JMAPCapability.submission: [:],
        ]

        var accountCaps: [String: JSONValue] = [
            JMAPCapability.mail: [
                "maxMailboxesPerEmail": 1000,
                "maxMailboxDepth": 10,
                "maxSizeMailboxName": 255,
                "maxSizeAttachmentsPerEmail": 50_000_000,
                "emailQuerySortOptions": ["receivedAt", "sentAt", "size", "from", "to", "subject"],
                "mayCreateTopLevelMailbox": true,
            ],
            JMAPCapability.submission: [
                "maxDelayedSend": .int(Int64(maxDelayedSend)),
                "submissionExtensions": [
                    "FUTURERELEASE": .array(futureRelease.map { .string($0) }),
                ],
            ],
        ]

        var primaryAccounts: [String: String] = [
            JMAPCapability.mail: "acc-1",
            JMAPCapability.submission: "acc-1",
        ]

        if includeContacts {
            topCaps[JMAPCapability.contacts] = [:]
            accountCaps[JMAPCapability.contacts] = [:]
            primaryAccounts[JMAPCapability.contacts] = "acc-1"
        }

        return JMAPSession(
            capabilities: topCaps,
            accounts: [
                "acc-1": JMAPAccount(
                    name: "alice@fastermail.test",
                    isPersonal: true,
                    isReadOnly: false,
                    accountCapabilities: accountCaps
                ),
            ],
            primaryAccounts: primaryAccounts,
            username: "alice@fastermail.test",
            apiUrl: apiURL,
            downloadUrl: "https://jmap.test/download/{accountId}/{blobId}/{name}?type={type}",
            uploadUrl: "https://jmap.test/upload/{accountId}/",
            eventSourceUrl: "https://jmap.test/events?types={types}&closeafter={closeafter}&ping={ping}",
            state: "s1"
        )
    }

    static func makeClient(
        transport: MockTransport,
        session: JMAPSession? = nil,
        sessionURL: URL = sessionURL,
        token: String = "test-token"
    ) async -> JMAPClient {
        let client = JMAPClient(
            sessionURL: sessionURL,
            bearerToken: token,
            urlSession: transport.urlSession
        )
        if let session {
            await client.setSession(session)
        }
        return client
    }
}
