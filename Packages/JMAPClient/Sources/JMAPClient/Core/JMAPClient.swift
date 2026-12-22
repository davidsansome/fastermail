import Foundation

/// Provides the `Authorization` header value (e.g., `"Bearer <token>"`) for JMAP HTTP requests.
public protocol JMAPAuthProvider: Sendable {
    func authorizationHeaderValue() async throws -> String
}

/// Static Bearer token authentication provider.
public struct BearerTokenAuthProvider: JMAPAuthProvider {
    public let token: String

    public init(token: String) {
        self.token = token
    }

    public func authorizationHeaderValue() async throws -> String {
        "Bearer \(token)"
    }
}

/// Closure-backed authentication provider (for OAuth token refresh or Keychain-backed tokens).
public struct ClosureAuthProvider: JMAPAuthProvider {
    private let provider: @Sendable () async throws -> String

    public init(_ provider: @escaping @Sendable () async throws -> String) {
        self.provider = provider
    }

    public func authorizationHeaderValue() async throws -> String {
        try await provider()
    }
}

/// Configuration for `JMAPClient`.
public struct JMAPClientConfiguration: Sendable, Equatable {
    /// Fastmail's canonical JMAP session endpoint (avoids the 302 redirect from `/.well-known/jmap`
    /// where `URLSession` strips `Authorization` by default).
    public static let defaultFastmailSessionURL = URL(string: "https://api.fastmail.com/jmap/session")!

    public let sessionURL: URL
    public let userAgent: String
    public let requestTimeout: TimeInterval

    public init(
        sessionURL: URL = defaultFastmailSessionURL,
        userAgent: String = "Fastermail-JMAPClient/1.0",
        requestTimeout: TimeInterval = 30
    ) {
        self.sessionURL = sessionURL
        self.userAgent = userAgent
        self.requestTimeout = requestTimeout
    }

    /// Creates a configuration targeting `<baseURL>/.well-known/jmap`.
    public init(
        baseURL: URL,
        userAgent: String = "Fastermail-JMAPClient/1.0",
        requestTimeout: TimeInterval = 30
    ) {
        let wellKnown = baseURL.appendingPathComponent(".well-known").appendingPathComponent("jmap")
        self.init(sessionURL: wellKnown, userAgent: userAgent, requestTimeout: requestTimeout)
    }
}

/// Pure Swift 6 actor implementing the JMAP HTTP client (RFC 8620, 8621, 9610).
public actor JMAPClient {
    public let configuration: JMAPClientConfiguration
    public let authProvider: any JMAPAuthProvider
    public let urlSession: URLSession

    private var cachedSession: JMAPSession?
    private var isShutDown = false
    /// What ``shutDown()`` cancels.
    private var inFlightRequests: [UUID: Task<(Data, URLResponse), any Error>] = [:]
    private var isSessionSeeded: Bool = false
    private var inFlightDiscovery: Task<JMAPSession, Error>?
    private var inFlightForcedRefresh: Task<JMAPSession, Error>?
    private var inFlightBackgroundRefresh: Task<Void, Never>?
    /// How many callers are waiting for each discovery request.
    private var discoveryWaiters: [Task<JMAPSession, Error>: Int] = [:]
    private var onSessionRefreshed: (@Sendable (JMAPSession) -> Void)?

    public init(
        configuration: JMAPClientConfiguration = JMAPClientConfiguration(),
        authProvider: any JMAPAuthProvider,
        urlSession: URLSession = .shared,
        initialSession: JMAPSession? = nil,
        onSessionRefreshed: (@Sendable (JMAPSession) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.authProvider = authProvider
        self.urlSession = urlSession
        self.onSessionRefreshed = onSessionRefreshed
        if let initialSession {
            self.cachedSession = initialSession
            self.isSessionSeeded = true
        }
    }

    public init(
        sessionURL: URL = JMAPClientConfiguration.defaultFastmailSessionURL,
        bearerToken: String,
        urlSession: URLSession = .shared,
        initialSession: JMAPSession? = nil,
        onSessionRefreshed: (@Sendable (JMAPSession) -> Void)? = nil
    ) {
        self.init(
            configuration: JMAPClientConfiguration(sessionURL: sessionURL),
            authProvider: BearerTokenAuthProvider(token: bearerToken),
            urlSession: urlSession,
            initialSession: initialSession,
            onSessionRefreshed: onSessionRefreshed
        )
    }

    // MARK: - Session Discovery

    /// Returns the cached session if available.
    public func currentSession() -> JMAPSession? {
        cachedSession
    }

    /// Returns `true` when the currently cached session came from persisted cold-launch seeding
    /// and has not yet been confirmed by a live `/jmap/session` fetch.
    public func isUsingSeededSession() -> Bool {
        isSessionSeeded && cachedSession != nil
    }

    /// Registers a callback invoked whenever a fresh `JMAPSession` is fetched from `/jmap/session`
    /// (including launch, drift-triggered, and 401/404 recovery refreshes).
    public func setSessionRefreshHandler(_ handler: (@Sendable (JMAPSession) -> Void)?) {
        onSessionRefreshed = handler
    }

    /// Seeds a persisted cold-launch `JMAPSession` so initial API and blob requests execute
    /// immediately without waiting on `GET /jmap/session`.
    ///
    /// Seeded sessions automatically recover via `/jmap/session` refresh on 401/404/410 errors
    /// and refresh lazily in the background when `sessionState` drifts.
    public func seedSession(_ session: JMAPSession) {
        cachedSession = session
        isSessionSeeded = true
        inFlightDiscovery?.cancel()
        inFlightDiscovery = nil
        inFlightForcedRefresh?.cancel()
        inFlightForcedRefresh = nil
    }

    /// Injects a pre-loaded `JMAPSession` (useful for restoring persisted session state or testing).
    public func setSession(_ session: JMAPSession) {
        cachedSession = session
        isSessionSeeded = false
        inFlightDiscovery?.cancel()
        inFlightDiscovery = nil
        inFlightForcedRefresh?.cancel()
        inFlightForcedRefresh = nil
        inFlightBackgroundRefresh?.cancel()
        inFlightBackgroundRefresh = nil
    }

    /// Clears the cached session so the next call triggers fresh session discovery.
    public func invalidateSession() {
        cachedSession = nil
        isSessionSeeded = false
        inFlightDiscovery?.cancel()
        inFlightDiscovery = nil
        inFlightForcedRefresh?.cancel()
        inFlightForcedRefresh = nil
        inFlightBackgroundRefresh?.cancel()
        inFlightBackgroundRefresh = nil
    }

    /// Cancels the requests under way and refuses any more, for a client whose account has been signed out.
    public func shutDown() {
        isShutDown = true
        inFlightRequests.values.forEach { $0.cancel() }
        invalidateSession()
    }

    /// Triggers a single-flight, non-blocking background `/jmap/session` refresh without clearing
    /// the currently cached/seeded session while the refresh is in flight.
    public func refreshSessionInBackground(
        onSuccess: (@Sendable (JMAPSession) -> Void)? = nil
    ) {
        guard inFlightBackgroundRefresh == nil else { return }
        inFlightBackgroundRefresh = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { Task { await self.clearBackgroundRefreshTask() } }
            if let refreshed = try? await self.discoverSession(forceRefresh: true) {
                onSuccess?(refreshed)
            }
        }
    }

    private func clearBackgroundRefreshTask() {
        inFlightBackgroundRefresh = nil
    }

    /// Discovers the JMAP session via `GET /.well-known/jmap` (or configured custom session URL).
    /// Concurrent callers (including concurrent `forceRefresh: true` callers) share a single
    /// in-flight discovery request. A cancelled caller stops waiting at once.
    @discardableResult
    public func discoverSession(forceRefresh: Bool = false) async throws -> JMAPSession {
        guard !isShutDown else { throw CancellationError() }
        if !forceRefresh, let cachedSession {
            return cachedSession
        }

        let existing = forceRefresh ? inFlightForcedRefresh : inFlightForcedRefresh ?? inFlightDiscovery
        if let existing {
            return try await waitForDiscovery(existing)
        }
        try Task.checkCancellation()

        let task = Task<JMAPSession, Error> {
            let session = try await self.fetchSessionFromNetwork()
            // Nobody waiting any more, or the session was replaced: the result is not wanted.
            try Task.checkCancellation()
            self.cachedSession = session
            self.isSessionSeeded = false
            self.onSessionRefreshed?(session)
            return session
        }
        if forceRefresh {
            inFlightForcedRefresh = task
        } else {
            inFlightDiscovery = task
        }
        return try await waitForDiscovery(task)
    }

    /// Waits for a shared request. The last caller to stop waiting cancels it, if it is still running.
    private func waitForDiscovery(_ task: Task<JMAPSession, Error>) async throws -> JMAPSession {
        discoveryWaiters[task, default: 0] += 1
        defer {
            discoveryWaiters[task, default: 1] -= 1
            if discoveryWaiters[task] == 0 {
                discoveryWaiters[task] = nil
                task.cancel()
                if inFlightDiscovery == task {
                    inFlightDiscovery = nil
                }
                if inFlightForcedRefresh == task {
                    inFlightForcedRefresh = nil
                }
            }
        }

        // Unlike `task.value`, iterating a stream ends when the caller is cancelled.
        let (results, continuation) = AsyncStream.makeStream(of: Result<JMAPSession, Error>.self)
        Task {
            continuation.yield(await task.result)
            continuation.finish()
        }
        for await result in results {
            return try result.get()
        }
        throw CancellationError()
    }

    private func fetchSessionFromNetwork() async throws -> JMAPSession {
        var urlRequest = URLRequest(url: configuration.sessionURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = configuration.requestTimeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue(try await authProvider.authorizationHeaderValue(), forHTTPHeaderField: "Authorization")

        let (data, httpResponse) = try await performDataRequest(urlRequest)
        try validateHTTPResponse(httpResponse, data: data)

        do {
            return try JMAPCoding.makeDecoder().decode(JMAPSession.self, from: data)
        } catch {
            throw JMAPError.codingError("Failed to decode JMAPSession: \(error)")
        }
    }

    /// Resolves an account ID, defaulting to the primary account for `capability`.
    public func resolveAccountId(_ accountId: String?, for capability: String) async throws -> String {
        if let accountId {
            return accountId
        }
        let session = try await discoverSession()
        guard let primary = session.primaryAccountId(for: capability) else {
            throw JMAPError.missingAccount(capability: capability)
        }
        return primary
    }

    // MARK: - Request Execution

    /// Executes a `JMAPRequest`, automatically splitting into multiple HTTP requests if `methodCalls.count > maxCallsInRequest`.
    public func execute(_ request: JMAPRequest) async throws -> JMAPResponse {
        var session = try await discoverSession()
        var usingSeededSession = isSessionSeeded
        guard var apiURL = session.apiURL else {
            throw JMAPError.invalidRequest("Session apiUrl is not a valid URL: \(session.apiUrl)")
        }

        let chunks = try JMAPRequestChunker.chunk(
            request: request,
            maxCallsInRequest: session.maxCallsInRequest
        )

        var mergedResponses: [InvocationResponse] = []
        var mergedCreatedIds: [String: String] = request.createdIds ?? [:]
        var latestSessionState = session.state
        var sessionStateDrifted = false

        for chunk in chunks {
            let chunkWithCreatedIds = JMAPRequest(
                using: chunk.using,
                methodCalls: chunk.methodCalls,
                createdIds: mergedCreatedIds.isEmpty ? nil : mergedCreatedIds
            )
            let singleResponse: JMAPResponse
            do {
                singleResponse = try await sendSingleHTTPRequest(
                    chunkWithCreatedIds,
                    to: apiURL,
                    maxSizeRequest: session.maxSizeRequest
                )
            } catch {
                // If a cold-launch seeded session fails with 401/404/410 on the first chunk
                // (e.g., rotated apiUrl or stale session), refresh `/jmap/session` and retry once.
                let shouldRetryWithFreshSession: Bool
                if usingSeededSession && mergedResponses.isEmpty {
                    switch error {
                    case JMAPError.unauthorized:
                        shouldRetryWithFreshSession = true
                    case JMAPError.httpStatus(let code, _) where code == 404 || code == 410:
                        shouldRetryWithFreshSession = true
                    default:
                        shouldRetryWithFreshSession = false
                    }
                } else {
                    shouldRetryWithFreshSession = false
                }

                guard shouldRetryWithFreshSession else {
                    throw error
                }

                let refreshed = try await discoverSession(forceRefresh: true)
                guard let refreshedApiURL = refreshed.apiURL else {
                    throw JMAPError.invalidRequest("Session apiUrl is not a valid URL: \(refreshed.apiUrl)")
                }
                session = refreshed
                apiURL = refreshedApiURL
                usingSeededSession = false
                latestSessionState = refreshed.state
                singleResponse = try await sendSingleHTTPRequest(
                    chunkWithCreatedIds,
                    to: refreshedApiURL,
                    maxSizeRequest: refreshed.maxSizeRequest
                )
            }
            mergedResponses.append(contentsOf: singleResponse.methodResponses)
            if let created = singleResponse.createdIds {
                mergedCreatedIds.merge(created) { _, new in new }
            }
            latestSessionState = singleResponse.sessionState
            if singleResponse.sessionState != session.state {
                sessionStateDrifted = true
            }
        }

        // RFC 8620 §3.4: handle server sessionState drift.
        if sessionStateDrifted, cachedSession?.state == session.state {
            if isSessionSeeded {
                // Keep the seeded session available for immediate follow-up calls while refreshing lazily.
                refreshSessionInBackground()
            } else {
                cachedSession = nil
            }
        }

        return JMAPResponse(
            methodResponses: mergedResponses,
            createdIds: mergedCreatedIds.isEmpty ? nil : mergedCreatedIds,
            sessionState: latestSessionState
        )
    }

    /// Builds and executes a batched JMAP request using `JMAPRequestBuilder`.
    public func executeBatch(
        using capabilities: [String] = [JMAPCapability.core],
        _ build: (inout JMAPRequestBuilder) throws -> Void
    ) async throws -> JMAPResponse {
        var builder = JMAPRequestBuilder(using: capabilities)
        try build(&builder)
        return try await execute(builder.build())
    }

    /// Executes a single typed JMAP method invocation and decodes its typed response.
    public func executeSingle<Args: Encodable, Result: Decodable>(
        method: String,
        arguments: Args,
        using capabilities: [String] = [JMAPCapability.core]
    ) async throws -> Result {
        var builder = JMAPRequestBuilder(using: capabilities)
        let callId = try builder.add(method: method, arguments: arguments)
        let response = try await execute(builder.build())
        return try response.decodeResponse(Result.self, forCallId: callId, expectedMethod: method)
    }

    /// Executes a `/get` method with automatic chunking respecting `session.maxObjectsInGet` and `session.maxCallsInRequest`.
    public func executeChunkedGet<Item: Decodable & Sendable>(
        method: String,
        accountId: String?,
        ids: [String]?,
        properties: [String]? = nil,
        extraArguments: [String: JSONValue] = [:],
        using capabilities: [String]
    ) async throws -> GetResponse<Item> {
        let session = try await discoverSession()

        func makeArguments(for chunkIds: [String]?) -> [String: JSONValue] {
            var args = extraArguments
            if let accountId {
                args["accountId"] = .string(accountId)
            }
            if let chunkIds {
                args["ids"] = .array(chunkIds.map { .string($0) })
            }
            if let properties {
                args["properties"] = .array(properties.map { .string($0) })
            }
            return args
        }

        guard let ids else {
            var builder = JMAPRequestBuilder(using: capabilities)
            let callId = builder.addRaw(method: method, arguments: makeArguments(for: nil))
            let response = try await execute(builder.build())
            return try response.decodeResponse(GetResponse<Item>.self, forCallId: callId, expectedMethod: method)
        }

        let idChunks = JMAPRequestChunker.chunkIDs(ids, maxObjectsInGet: session.maxObjectsInGet)
        var builder = JMAPRequestBuilder(using: capabilities)
        var callIds: [String] = []
        callIds.reserveCapacity(idChunks.count)

        for idChunk in idChunks {
            let callId = builder.addRaw(method: method, arguments: makeArguments(for: idChunk))
            callIds.append(callId)
        }

        let response = try await execute(builder.build())

        var mergedList: [Item] = []
        var mergedNotFound: [String] = []
        var resolvedAccountId = accountId
        var earliestState: String?
        var distinctStates = Set<String>()

        for callId in callIds {
            let part: GetResponse<Item> = try response.decodeResponse(
                GetResponse<Item>.self,
                forCallId: callId,
                expectedMethod: method
            )
            resolvedAccountId = part.accountId ?? resolvedAccountId
            if !part.state.isEmpty {
                if earliestState == nil {
                    earliestState = part.state
                }
                distinctStates.insert(part.state)
            }
            mergedList.append(contentsOf: part.list)
            mergedNotFound.append(contentsOf: part.notFound)
        }

        return GetResponse(
            accountId: resolvedAccountId,
            state: earliestState ?? "",
            list: mergedList,
            notFound: mergedNotFound,
            isStateConsistent: distinctStates.count <= 1
        )
    }

    // MARK: - Internal HTTP Helpers

    private func sendSingleHTTPRequest(
        _ request: JMAPRequest,
        to apiURL: URL,
        maxSizeRequest: Int64
    ) async throws -> JMAPResponse {
        let bodyData: Data
        do {
            bodyData = try JMAPCoding.makeEncoder().encode(request)
        } catch {
            throw JMAPError.codingError("Failed to encode JMAPRequest: \(error)")
        }

        if maxSizeRequest > 0, Int64(bodyData.count) > maxSizeRequest {
            throw JMAPError.methodError(
                JMAPMethodError(
                    type: .requestTooLarge,
                    description: "Serialized request size \(bodyData.count) bytes exceeds maxSizeRequest \(maxSizeRequest)"
                )
            )
        }

        var urlRequest = URLRequest(url: apiURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = configuration.requestTimeout
        urlRequest.httpBody = bodyData
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue(try await authProvider.authorizationHeaderValue(), forHTTPHeaderField: "Authorization")

        let (data, httpResponse) = try await performDataRequest(urlRequest)
        try validateHTTPResponse(httpResponse, data: data)

        do {
            return try JMAPCoding.makeDecoder().decode(JMAPResponse.self, from: data)
        } catch {
            throw JMAPError.codingError("Failed to decode JMAPResponse: \(error)")
        }
    }

    func performDataRequest(_ urlRequest: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !isShutDown else { throw CancellationError() }
        let data: Data
        let response: URLResponse
        let redirectDelegate = SameOriginAuthRedirectDelegate(
            originURL: urlRequest.url,
            authorizationHeader: urlRequest.value(forHTTPHeaderField: "Authorization")
        )
        let request = Task { [urlSession] in
            try await urlSession.data(for: urlRequest, delegate: redirectDelegate)
        }
        let requestID = UUID()
        inFlightRequests[requestID] = request
        defer { inFlightRequests[requestID] = nil }
        do {
            (data, response) = try await withTaskCancellationHandler {
                try await request.value
            } onCancel: {
                request.cancel()
            }
        } catch {
            throw JMAPError.transportError(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw JMAPError.transportError("Non-HTTP response received")
        }
        return (data, httpResponse)
    }

    func validateHTTPResponse(_ response: HTTPURLResponse, data: Data) throws {
        let status = response.statusCode
        guard !(200..<300).contains(status) else { return }

        if status == 401 {
            let body = String(data: data, encoding: .utf8)
            throw JMAPError.unauthorized(message: body?.isEmpty == false ? body : nil)
        }

        if status == 429 {
            let retryAfter = RetryAfterParser.parse(response.value(forHTTPHeaderField: "Retry-After"))
            throw JMAPError.rateLimited(retryAfter: retryAfter)
        }

        if status == 413 {
            if let problem = try? JMAPCoding.makeDecoder().decode(JMAPProblemDetails.self, from: data) {
                throw JMAPError.requestProblem(problem)
            }
            throw JMAPError.methodError(JMAPMethodError(type: .requestTooLarge, description: "HTTP 413 Payload Too Large"))
        }

        if let problem = try? JMAPCoding.makeDecoder().decode(JMAPProblemDetails.self, from: data) {
            throw JMAPError.requestProblem(problem)
        }

        let body = String(data: data, encoding: .utf8)
        throw JMAPError.httpStatus(code: status, body: body?.isEmpty == false ? body : nil)
    }

    /// Creates a `JMAPBlobTransfer` bound to this client's auth provider, session, and `URLSession`.
    public func blobTransfer() async throws -> JMAPBlobTransfer {
        let session = try await discoverSession()
        return JMAPBlobTransfer(
            session: session,
            authProvider: authProvider,
            urlSession: urlSession,
            userAgent: configuration.userAgent
        )
    }

    /// Creates a `JMAPEventSource` bound to this client's auth provider, session, and `URLSession`.
    public func eventSource(
        types: [String] = ["*"],
        closeAfter: JMAPEventSource.CloseAfter = .no,
        pingInterval: Int = 60,
        reconnectPolicy: JMAPEventSource.ReconnectPolicy = .default
    ) async throws -> JMAPEventSource {
        let session = try await discoverSession()
        return JMAPEventSource(
            eventSourceUrlTemplate: session.eventSourceUrl,
            authProvider: authProvider,
            urlSession: urlSession,
            types: types,
            closeAfter: closeAfter,
            pingInterval: pingInterval,
            reconnectPolicy: reconnectPolicy,
            userAgent: configuration.userAgent
        )
    }
}

/// Preserves the `Authorization` header ONLY across same-origin (`scheme + host + port`) redirects,
/// matching RFC 8620 `/.well-known/jmap` -> `/jmap/session` discovery without ever leaking bearer
/// tokens to a different host or downgraded scheme.
final class SameOriginAuthRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let originScheme: String?
    private let originHost: String?
    private let originPort: Int?
    private let authorizationHeader: String?

    init(originURL: URL?, authorizationHeader: String?) {
        self.originScheme = originURL?.scheme?.lowercased()
        self.originHost = originURL?.host?.lowercased()
        self.originPort = Self.normalizedPort(for: originURL)
        self.authorizationHeader = authorizationHeader
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        var redirected = request
        if let authorizationHeader,
           let nextURL = redirected.url,
           isSameOrigin(nextURL) {
            redirected.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        } else {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }

    func isSameOrigin(_ url: URL) -> Bool {
        guard let originScheme, let originHost,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            return false
        }
        return scheme == originScheme
            && host == originHost
            && Self.normalizedPort(for: url) == originPort
    }

    private static func normalizedPort(for url: URL?) -> Int? {
        guard let url else { return nil }
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}
