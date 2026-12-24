import Foundation

/// RFC 8620 §7.1 `StateChange` object delivered over EventSource (SSE) or Push.
public struct StateChange: Sendable, Equatable, Codable {
    public let type: String
    /// Map of `accountId -> [dataTypeName: newStateString]` (e.g. `["acc-1": ["Email": "s42", "Mailbox": "m7"]]`).
    public let changed: [String: [String: String]]

    public init(type: String = "StateChange", changed: [String: [String: String]]) {
        self.type = type
        self.changed = changed
    }

    private enum CodingKeys: String, CodingKey {
        case type = "@type"
        case changed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.type = try container.decodeIfPresent(String.self, forKey: .type) ?? "StateChange"
        self.changed = try container.decode([String: [String: String]].self, forKey: .changed)
    }

    /// Returns the dictionary of changed type states for a given `accountId`.
    public func changedTypes(for accountId: String) -> [String: String] {
        changed[accountId] ?? [:]
    }

    /// Returns the new state string for a specific `accountId` and JMAP type name (e.g. `"Email"`), if changed.
    public func state(for accountId: String, type typeName: String) -> String? {
        changed[accountId]?[typeName]
    }
}

/// A parsed Server-Sent Events (SSE) frame per WHATWG HTML Living Standard §9.2.
public struct SSEEvent: Sendable, Equatable {
    public let event: String?
    public let data: String
    public let id: String?
    public let retryMilliseconds: Int?

    public init(event: String?, data: String, id: String?, retryMilliseconds: Int?) {
        self.event = event
        self.data = data
        self.id = id
        self.retryMilliseconds = retryMilliseconds
    }
}

/// Incremental, spec-compliant Server-Sent Events (SSE) parser supporting LF, CRLF, and CR line endings
/// with a configurable maximum frame size to guard against unbounded memory growth.
public struct SSEParser: Sendable {
    public static let defaultMaxFrameBytes = 1_048_576 // 1 MiB

    public let maxFrameBytes: Int

    private var currentEvent: String?
    private var dataLines: [String] = []
    private var currentDataBytes = 0
    private var currentId: String?
    private var lineBuffer: [UInt8] = []
    private var previousWasCR = false
    private var isFirstLine = true

    public private(set) var lastEventId: String?
    /// Reconnection delay hint (`retry:` field in ms), persisted per WHATWG SSE even on standalone retry frames.
    public private(set) var retryMilliseconds: Int?

    public init(maxFrameBytes: Int = defaultMaxFrameBytes) {
        self.maxFrameBytes = max(1024, maxFrameBytes)
    }

    /// Feeds raw bytes from the HTTP response stream and returns any complete SSE events dispatched.
    /// Throws `JMAPError.transportError` if a single line or event exceeds `maxFrameBytes`.
    public mutating func feed(_ bytes: some Sequence<UInt8>) throws -> [SSEEvent] {
        var dispatched: [SSEEvent] = []
        for byte in bytes {
            if byte == 0x0D { // '\r'
                if let event = try flushLine() {
                    dispatched.append(event)
                }
                previousWasCR = true
            } else if byte == 0x0A { // '\n'
                if previousWasCR {
                    previousWasCR = false
                    continue
                }
                if let event = try flushLine() {
                    dispatched.append(event)
                }
            } else {
                previousWasCR = false
                if lineBuffer.count >= maxFrameBytes {
                    throw JMAPError.transportError("SSE line exceeded maximum limit of \(maxFrameBytes) bytes")
                }
                lineBuffer.append(byte)
            }
        }
        return dispatched
    }

    /// Feeds a single already-split line (without trailing newline) and returns an event if the line is empty and data was buffered.
    public mutating func feedLine(_ line: String) throws -> SSEEvent? {
        let cleanLine: String
        if isFirstLine && line.hasPrefix("\u{FEFF}") {
            cleanLine = String(line.dropFirst())
        } else {
            cleanLine = line
        }
        isFirstLine = false

        if cleanLine.isEmpty {
            return dispatchCurrentEvent()
        }

        // Comment line (keepalive)
        if cleanLine.hasPrefix(":") {
            return nil
        }

        let field: String
        let value: String
        if let colonIndex = cleanLine.firstIndex(of: ":") {
            field = String(cleanLine[..<colonIndex])
            var afterColon = cleanLine[cleanLine.index(after: colonIndex)...]
            if afterColon.first == " " {
                afterColon = afterColon.dropFirst()
            }
            value = String(afterColon)
        } else {
            field = cleanLine
            value = ""
        }

        switch field {
        case "event":
            currentEvent = value.isEmpty ? nil : value
        case "data":
            currentDataBytes += value.utf8.count + 1
            if currentDataBytes > maxFrameBytes {
                throw JMAPError.transportError("SSE event data exceeded maximum limit of \(maxFrameBytes) bytes")
            }
            dataLines.append(value)
        case "id":
            if !value.contains("\0") {
                currentId = value
                lastEventId = value
            }
        case "retry":
            if !value.isEmpty, value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber), let ms = Int(value), ms >= 0 {
                retryMilliseconds = ms
            }
        default:
            break
        }

        return nil
    }

    private mutating func flushLine() throws -> SSEEvent? {
        let line = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll(keepingCapacity: true)
        return try feedLine(line)
    }

    private mutating func dispatchCurrentEvent() -> SSEEvent? {
        defer {
            currentEvent = nil
            dataLines.removeAll(keepingCapacity: true)
            currentDataBytes = 0
            currentId = nil
        }
        guard !dataLines.isEmpty else {
            return nil
        }
        return SSEEvent(
            event: currentEvent,
            data: dataLines.joined(separator: "\n"),
            id: currentId ?? lastEventId,
            retryMilliseconds: retryMilliseconds
        )
    }
}

/// RFC 8620 §7.3 EventSource (Server-Sent Events) client streaming `StateChange` events
/// via `AsyncThrowingStream` with automatic reconnect and exponential backoff.
public struct JMAPEventSource: Sendable {
    public enum CloseAfter: String, Sendable {
        case state
        case no
    }

    public struct ReconnectPolicy: Sendable, Equatable {
        public let initialDelay: TimeInterval
        public let maxDelay: TimeInterval
        public let multiplier: Double
        public let jitterFraction: Double
        /// Maximum consecutive connection failures before failing the stream (`nil` = retry forever).
        public let maxConsecutiveFailures: Int?
        /// A connection has to last this long to end the backoff, so that a server which accepts and
        /// closes at once is still backed off from.
        public let stableConnectionSeconds: TimeInterval

        public init(
            initialDelay: TimeInterval = 1.0,
            maxDelay: TimeInterval = 60.0,
            multiplier: Double = 2.0,
            jitterFraction: Double = 0.2,
            maxConsecutiveFailures: Int? = nil,
            stableConnectionSeconds: TimeInterval = 10
        ) {
            self.initialDelay = max(0, initialDelay)
            self.maxDelay = max(initialDelay, maxDelay)
            self.multiplier = max(1.0, multiplier)
            self.jitterFraction = min(max(0, jitterFraction), 1.0)
            self.maxConsecutiveFailures = maxConsecutiveFailures
            self.stableConnectionSeconds = stableConnectionSeconds
        }

        public static let `default` = ReconnectPolicy()

        /// Computes the backoff delay for a 1-based attempt number, with optional deterministic jitter override for tests.
        public func delay(forAttempt attempt: Int, randomUnit: Double? = nil) -> TimeInterval {
            let exponent = Double(max(0, attempt - 1))
            let base = min(maxDelay, initialDelay * pow(multiplier, exponent))
            guard jitterFraction > 0, base > 0 else {
                return base
            }
            let unit = randomUnit ?? Double.random(in: 0...1)
            let delta = base * jitterFraction * (2.0 * unit - 1.0)
            return max(0, min(maxDelay, base + delta))
        }
    }

    public let eventSourceUrlTemplate: String
    public let authProvider: any JMAPAuthProvider
    public let urlSession: URLSession
    public let types: [String]
    public let closeAfter: CloseAfter
    public let pingInterval: Int
    /// A connection on which nothing arrives for this long, not even a ping, is taken for dead and replaced.
    public let silenceTimeout: TimeInterval
    public let reconnectPolicy: ReconnectPolicy
    public let userAgent: String

    public init(
        eventSourceUrlTemplate: String,
        authProvider: any JMAPAuthProvider,
        urlSession: URLSession = .shared,
        types: [String] = ["*"],
        closeAfter: CloseAfter = .no,
        pingInterval: Int = 60,
        silenceTimeout: TimeInterval? = nil,
        reconnectPolicy: ReconnectPolicy = .default,
        userAgent: String = "Fastermail-JMAPClient/1.0"
    ) {
        self.eventSourceUrlTemplate = eventSourceUrlTemplate
        self.authProvider = authProvider
        self.urlSession = urlSession
        self.types = types
        self.closeAfter = closeAfter
        self.pingInterval = pingInterval
        self.silenceTimeout = silenceTimeout ?? TimeInterval(max(pingInterval * 2, 120))
        self.reconnectPolicy = reconnectPolicy
        self.userAgent = userAgent
    }

    /// Expands `eventSourceUrlTemplate` replacing `{types}`, `{closeafter}`, and `{ping}`.
    public func resolvedURL() throws -> URL {
        let typesValue = types.isEmpty ? "*" : types.joined(separator: ",")
        return try JMAPURITemplate.expand(
            eventSourceUrlTemplate,
            variables: [
                "types": typesValue,
                "closeafter": closeAfter.rawValue,
                "ping": String(max(0, pingInterval)),
            ]
        )
    }

    /// Opens a reconnecting SSE stream yielding decoded `StateChange` events.
    /// - Parameter onConnectionChange: Told `true` on every (re)connection, before its events, and
    ///   `false` when a connection is lost or can't be made.
    /// - Parameter onActivity: Told whenever something arrives, the server's pings included.
    public func stateChanges(
        onConnectionChange: @escaping @Sendable (Bool) async -> Void = { _ in },
        onActivity: @escaping @Sendable () -> Void = {}
    ) -> AsyncThrowingStream<StateChange, Error> {
        AsyncThrowingStream { continuation in
            let runner = Task {
                await self.runLoop(
                    continuation: continuation, onConnectionChange: onConnectionChange, onActivity: onActivity
                )
            }
            continuation.onTermination = { _ in
                runner.cancel()
            }
        }
    }

    private func runLoop(
        continuation: AsyncThrowingStream<StateChange, Error>.Continuation,
        onConnectionChange: @Sendable (Bool) async -> Void,
        onActivity: @Sendable () -> Void
    ) async {
        let url: URL
        do {
            url = try resolvedURL()
        } catch {
            await onConnectionChange(false)
            continuation.finish(throwing: error)
            return
        }

        var consecutiveFailures = 0
        var lastEventId: String?
        var serverRetryDelay: TimeInterval?

        var connectedAt: ContinuousClock.Instant?
        func endBackoffIfStable() {
            if let connectedAt, .now - connectedAt >= .seconds(reconnectPolicy.stableConnectionSeconds) {
                consecutiveFailures = 0
            }
            connectedAt = nil
        }

        while !Task.isCancelled {
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = silenceTimeout
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue(try await authProvider.authorizationHeaderValue(), forHTTPHeaderField: "Authorization")
                if let lastEventId {
                    request.setValue(lastEventId, forHTTPHeaderField: "Last-Event-ID")
                }

                let (bytes, response) = try await urlSession.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw JMAPError.transportError("Non-HTTP response from EventSource")
                }

                if http.statusCode == 401 {
                    await onConnectionChange(false)
                    continuation.finish(throwing: JMAPError.unauthorized(message: "EventSource returned HTTP 401"))
                    return
                }

                if http.statusCode == 429 {
                    let retryAfter = RetryAfterParser.parse(http.value(forHTTPHeaderField: "Retry-After"))
                    throw JMAPError.rateLimited(retryAfter: retryAfter)
                }

                guard (200..<300).contains(http.statusCode) else {
                    // Non-retryable 4xx (except 408 Request Timeout and 429 handled above) terminate immediately.
                    if (400..<500).contains(http.statusCode), http.statusCode != 408 {
                        await onConnectionChange(false)
                        continuation.finish(throwing: JMAPError.httpStatus(code: http.statusCode, body: nil))
                        return
                    }
                    throw JMAPError.httpStatus(code: http.statusCode, body: nil)
                }

                connectedAt = .now
                await onConnectionChange(true)

                var parser = SSEParser()
                var chunk: [UInt8] = []
                chunk.reserveCapacity(4096)

                for try await byte in bytes {
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    chunk.append(byte)
                    if byte == 0x0A || byte == 0x0D || chunk.count >= 4096 {
                        onActivity()
                        let events = try parser.feed(chunk)
                        chunk.removeAll(keepingCapacity: true)
                        if let parsedId = parser.lastEventId {
                            lastEventId = parsedId
                        }
                        if let retryMs = parser.retryMilliseconds {
                            serverRetryDelay = TimeInterval(retryMs) / 1000.0
                        }
                        for event in events {
                            if let stateChange = Self.decodeStateChange(from: event) {
                                continuation.yield(stateChange)
                            }
                        }
                    }
                }

                if !chunk.isEmpty {
                    let events = try parser.feed(chunk)
                    if let parsedId = parser.lastEventId {
                        lastEventId = parsedId
                    }
                    if let retryMs = parser.retryMilliseconds {
                        serverRetryDelay = TimeInterval(retryMs) / 1000.0
                    }
                    for event in events {
                        if let stateChange = Self.decodeStateChange(from: event) {
                            continuation.yield(stateChange)
                        }
                    }
                }

                if Task.isCancelled {
                    continuation.finish()
                    return
                }

                // Stream closed cleanly (e.g. closeafter=state or server idle timeout).
                await onConnectionChange(false)
                endBackoffIfStable()
                if closeAfter == .state {
                    continuation.finish()
                    return
                }

                consecutiveFailures += 1
                if let maxFailures = reconnectPolicy.maxConsecutiveFailures,
                   consecutiveFailures >= maxFailures {
                    continuation.finish()
                    return
                }

                let waitSeconds = max(serverRetryDelay ?? 0, reconnectPolicy.delay(forAttempt: consecutiveFailures))
                try await sleep(seconds: waitSeconds)
            } catch is CancellationError {
                continuation.finish()
                return
            } catch let error as JMAPError {
                if case .unauthorized = error {
                    await onConnectionChange(false)
                    continuation.finish(throwing: error)
                    return
                }

                await onConnectionChange(false)
                endBackoffIfStable()
                consecutiveFailures += 1
                if let maxFailures = reconnectPolicy.maxConsecutiveFailures,
                   consecutiveFailures >= maxFailures {
                    continuation.finish(throwing: error)
                    return
                }

                let backoff = reconnectPolicy.delay(forAttempt: consecutiveFailures)
                let waitSeconds: TimeInterval
                if case .rateLimited(let retryAfter) = error, let retryAfter {
                    waitSeconds = max(retryAfter, backoff)
                } else {
                    waitSeconds = max(serverRetryDelay ?? 0, backoff)
                }

                do {
                    try await sleep(seconds: waitSeconds)
                } catch {
                    continuation.finish()
                    return
                }
            } catch {
                await onConnectionChange(false)
                endBackoffIfStable()
                consecutiveFailures += 1
                if let maxFailures = reconnectPolicy.maxConsecutiveFailures,
                   consecutiveFailures >= maxFailures {
                    continuation.finish(throwing: JMAPError.transportError(error.localizedDescription))
                    return
                }
                let backoff = reconnectPolicy.delay(forAttempt: consecutiveFailures)
                let waitSeconds = max(serverRetryDelay ?? 0, backoff)
                do {
                    try await sleep(seconds: waitSeconds)
                } catch {
                    continuation.finish()
                    return
                }
            }
        }

        continuation.finish()
    }

    private func sleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }

    /// Decodes a JMAP `StateChange` from an `SSEEvent` (RFC 8620 §7.3 uses `event: state`).
    public static func decodeStateChange(from event: SSEEvent) -> StateChange? {
        if let name = event.event, name != "state" && name != "message" {
            return nil
        }
        guard let data = event.data.data(using: .utf8) else {
            return nil
        }
        guard let change = try? JMAPCoding.makeDecoder().decode(StateChange.self, from: data) else {
            return nil
        }
        return change.type == "StateChange" ? change : nil
    }
}
