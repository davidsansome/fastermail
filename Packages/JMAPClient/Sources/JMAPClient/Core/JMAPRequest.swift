import Foundation

/// RFC 8620 §3.7 `ResultReference` used in `#<property>` arguments to reference an earlier call's output.
public struct ResultReference: Sendable, Hashable, Codable {
    public let resultOf: String
    public let name: String
    public let path: String

    public init(resultOf: String, name: String, path: String) {
        self.resultOf = resultOf
        self.name = name
        self.path = path
    }
}

/// Helpers for JMAP `#creationId` client-assigned creation references (RFC 8620 §5.3).
public enum JMAPCreationId: Sendable {
    /// Returns `"#<clientId>"` (avoiding double-prefixing if already prefixed with `#`).
    public static func reference(_ clientId: String) -> String {
        clientId.hasPrefix("#") ? clientId : "#\(clientId)"
    }
}

/// A single JMAP method call tuple `[name, arguments, callId]` (RFC 8620 §3.2).
public struct MethodInvocation: Sendable, Equatable {
    public let name: String
    public var arguments: [String: JSONValue]
    public let callId: String

    public init(name: String, arguments: [String: JSONValue], callId: String) {
        self.name = name
        self.arguments = arguments
        self.callId = callId
    }

    /// Returns a copy with `#<argumentName>` set to the encoded `ResultReference`, removing any plain `argumentName`.
    public func withResultReference(_ argumentName: String, _ reference: ResultReference) -> MethodInvocation {
        var copy = self
        let bareName = argumentName.hasPrefix("#") ? String(argumentName.dropFirst()) : argumentName
        copy.arguments.removeValue(forKey: bareName)
        copy.arguments["#\(bareName)"] = .object([
            "resultOf": .string(reference.resultOf),
            "name": .string(reference.name),
            "path": .string(reference.path),
        ])
        return copy
    }

    /// Call IDs referenced via `#<arg>` `ResultReference` entries in this invocation's arguments.
    public var referencedCallIds: Set<String> {
        var ids = Set<String>()
        for (key, value) in arguments where key.hasPrefix("#") {
            if let resultOf = value["resultOf"]?.stringValue {
                ids.insert(resultOf)
            }
        }
        return ids
    }

    /// Creation IDs referenced via `#<clientId>` string values, nested object keys (e.g. `mailboxIds: {"#mb1": true}`,
    /// `onSuccessUpdateEmail: {"#sub1": ...}`), or JSON Pointer patch path segments (e.g. `"mailboxIds/#mb1"`).
    public var referencedCreationIds: Set<String> {
        var ids = Set<String>()

        func extractFromKey(_ key: String) {
            if key.hasPrefix("#") && key.count > 1 {
                ids.insert(String(key.dropFirst()))
            }
            if key.contains("/") {
                for segment in key.split(separator: "/") where segment.hasPrefix("#") && segment.count > 1 {
                    ids.insert(String(segment.dropFirst()))
                }
            }
        }

        func collect(from value: JSONValue) {
            switch value {
            case .string(let str) where str.hasPrefix("#") && str.count > 1:
                ids.insert(String(str.dropFirst()))
            case .array(let items):
                items.forEach(collect)
            case .object(let dict):
                for (key, val) in dict {
                    extractFromKey(key)
                    collect(from: val)
                }
            default:
                break
            }
        }

        // Skip top-level `#`-prefixed keys because those are ResultReferences, not creation IDs.
        for (key, value) in arguments where !key.hasPrefix("#") {
            collect(from: value)
        }
        return ids
    }

    /// Client creation IDs declared by this invocation (`/set`, `/copy`, `Email/import`, `Blob/upload`).
    public var createdClientIds: Set<String> {
        if (name.hasSuffix("/set") || name.hasSuffix("/copy") || name == "Blob/upload"),
           let createMap = arguments["create"]?.objectValue {
            return Set(createMap.keys)
        }
        if name == "Email/import",
           let emailsMap = arguments["emails"]?.objectValue {
            return Set(emailsMap.keys)
        }
        return []
    }
}

extension MethodInvocation: Codable {
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        let name = try container.decode(String.self)
        let arguments = try container.decode([String: JSONValue].self)
        let callId = try container.decode(String.self)
        self.init(name: name, arguments: arguments, callId: callId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(name)
        try container.encode(arguments)
        try container.encode(callId)
    }
}

/// A single JMAP method response tuple `[name, arguments, callId]` (RFC 8620 §3.2).
public struct InvocationResponse: Sendable, Equatable {
    public let name: String
    public let arguments: [String: JSONValue]
    public let callId: String

    public init(name: String, arguments: [String: JSONValue], callId: String) {
        self.name = name
        self.arguments = arguments
        self.callId = callId
    }

    public var isError: Bool {
        name == "error"
    }

    /// Decodes the error payload if this invocation returned `"error"`.
    public func decodeError() -> JMAPMethodError? {
        guard isError else { return nil }
        return try? JSONValue.object(arguments).decode(JMAPMethodError.self)
    }

    /// Decodes the response arguments into `T`, throwing `JMAPError.methodError` if the server returned an `"error"` tuple.
    public func decodeArguments<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        if isError {
            if let methodError = decodeError() {
                throw JMAPError.methodError(methodError)
            }
            let typeStr = arguments["type"]?.stringValue ?? "unknown"
            let desc = arguments["description"]?.stringValue
            throw JMAPError.methodError(JMAPMethodError(type: JMAPMethodErrorType(rawValue: typeStr), description: desc))
        }
        do {
            return try JSONValue.object(arguments).decode(type)
        } catch {
            throw JMAPError.codingError("Failed to decode \(name) response into \(T.self): \(error)")
        }
    }
}

extension InvocationResponse: Codable {
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        let name = try container.decode(String.self)
        let arguments = try container.decode([String: JSONValue].self)
        let callId = try container.decode(String.self)
        self.init(name: name, arguments: arguments, callId: callId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(name)
        try container.encode(arguments)
        try container.encode(callId)
    }
}

/// RFC 8620 §3.3 JMAP Request envelope.
public struct JMAPRequest: Sendable, Equatable, Codable {
    public let using: [String]
    public let methodCalls: [MethodInvocation]
    public let createdIds: [String: String]?

    public init(
        using: [String],
        methodCalls: [MethodInvocation],
        createdIds: [String: String]? = nil
    ) {
        self.using = using
        self.methodCalls = methodCalls
        self.createdIds = createdIds
    }
}

/// RFC 8620 §3.4 JMAP Response envelope.
public struct JMAPResponse: Sendable, Equatable, Codable {
    public let methodResponses: [InvocationResponse]
    public let createdIds: [String: String]?
    public let sessionState: String

    public init(
        methodResponses: [InvocationResponse],
        createdIds: [String: String]? = nil,
        sessionState: String
    ) {
        self.methodResponses = methodResponses
        self.createdIds = createdIds
        self.sessionState = sessionState
    }

    /// Returns the first `InvocationResponse` matching `callId`.
    public func response(forCallId callId: String) -> InvocationResponse? {
        methodResponses.first { $0.callId == callId }
    }

    /// Returns all `InvocationResponse` entries matching `callId`.
    public func responses(forCallId callId: String) -> [InvocationResponse] {
        methodResponses.filter { $0.callId == callId }
    }

    /// Decodes the response for `callId` into `T`, throwing typed errors if missing or `"error"`.
    public func decodeResponse<T: Decodable>(
        _ type: T.Type = T.self,
        forCallId callId: String,
        expectedMethod: String = ""
    ) throws -> T {
        guard let invocation = response(forCallId: callId) else {
            throw JMAPError.missingMethodResponse(callId: callId, expectedMethod: expectedMethod)
        }
        return try invocation.decodeArguments(type)
    }
}

/// Fluent builder for composing batched JMAP requests with `#resultReference` back-references and `#creationId` support.
public struct JMAPRequestBuilder: Sendable {
    private var capabilitySet: Set<String>
    private var calls: [MethodInvocation]
    private var nextCallNumber: Int
    private var createdIds: [String: String]?

    public init(using capabilities: [String] = [JMAPCapability.core]) {
        self.capabilitySet = Set(capabilities)
        self.capabilitySet.insert(JMAPCapability.core)
        self.calls = []
        self.nextCallNumber = 0
        self.createdIds = nil
    }

    /// Explicitly adds a capability URN to the request's `using` list.
    public mutating func use(_ capability: String) {
        capabilitySet.insert(capability)
    }

    /// Explicitly adds multiple capability URNs to the request's `using` list.
    public mutating func use(_ capabilities: [String]) {
        for cap in capabilities {
            capabilitySet.insert(cap)
        }
    }

    /// Sets pre-existing client-to-server `createdIds` map on the request.
    public mutating func setCreatedIds(_ map: [String: String]) {
        self.createdIds = map
    }

    /// Adds a strongly-typed encodable method call with optional `#resultReference` back-references.
    /// Returns the assigned `callId` so subsequent calls can reference it.
    @discardableResult
    public mutating func add<Args: Encodable>(
        method: String,
        arguments: Args,
        callId: String? = nil,
        references: [String: ResultReference] = [:]
    ) throws -> String {
        let jsonValue = try JSONValue.from(arguments)
        guard case .object(let dict) = jsonValue else {
            throw JMAPError.codingError("Method arguments for \(method) must encode as a JSON object")
        }
        return addRaw(method: method, arguments: dict, callId: callId, references: references)
    }

    /// Adds a raw dictionary method call with optional `#resultReference` back-references.
    /// Returns the assigned `callId`.
    @discardableResult
    public mutating func addRaw(
        method: String,
        arguments: [String: JSONValue],
        callId: String? = nil,
        references: [String: ResultReference] = [:]
    ) -> String {
        let resolvedCallId = callId ?? "c\(nextCallNumber)"
        nextCallNumber += 1

        inferCapability(for: method)

        var invocation = MethodInvocation(name: method, arguments: arguments, callId: resolvedCallId)
        for (argName, ref) in references {
            invocation = invocation.withResultReference(argName, ref)
        }
        calls.append(invocation)
        return resolvedCallId
    }

    /// Builds the immutable `JMAPRequest`.
    public func build() -> JMAPRequest {
        JMAPRequest(
            using: capabilitySet.sorted(),
            methodCalls: calls,
            createdIds: createdIds
        )
    }

    public var count: Int { calls.count }
    public var isEmpty: Bool { calls.isEmpty }

    private mutating func inferCapability(for method: String) {
        if method.hasPrefix("Mailbox/")
            || method.hasPrefix("Thread/")
            || method.hasPrefix("Email/")
            || method.hasPrefix("SearchSnippet/")
        {
            capabilitySet.insert(JMAPCapability.mail)
        } else if method.hasPrefix("EmailSubmission/") || method.hasPrefix("Identity/") {
            capabilitySet.insert(JMAPCapability.submission)
        } else if method.hasPrefix("ContactCard/") || method.hasPrefix("AddressBook/") {
            capabilitySet.insert(JMAPCapability.contacts)
        } else if method.hasPrefix("VacationResponse/") {
            capabilitySet.insert(JMAPCapability.vacationResponse)
        } else if method.hasPrefix("Blob/") {
            capabilitySet.insert(JMAPCapability.blob)
        }
    }
}

/// Splits oversized JMAP requests and ID lists to respect `maxCallsInRequest` and `maxObjectsInGet`.
public enum JMAPRequestChunker: Sendable {
    /// Splits an array of IDs into contiguous chunks of at most `maxObjectsInGet` elements.
    public static func chunkIDs(_ ids: [String], maxObjectsInGet: Int) -> [[String]] {
        let limit = max(1, maxObjectsInGet)
        guard !ids.isEmpty else { return [[]] }
        var chunks: [[String]] = []
        chunks.reserveCapacity((ids.count + limit - 1) / limit)
        var start = 0
        while start < ids.count {
            let end = min(start + limit, ids.count)
            chunks.append(Array(ids[start..<end]))
            start = end
        }
        return chunks
    }

    /// Splits a `JMAPRequest` into one or more requests each containing at most `maxCallsInRequest` calls,
    /// preserving `#resultReference` and `#creationId` dependency groups inside the same HTTP request.
    public static func chunk(request: JMAPRequest, maxCallsInRequest: Int) throws -> [JMAPRequest] {
        let limit = max(1, maxCallsInRequest)
        guard request.methodCalls.count > limit else {
            return [request]
        }

        // Build connected dependency components via union-find so only actually dependent calls
        // (via #resultReference or #creationId) are forced into the same HTTP request.
        let calls = request.methodCalls
        let n = calls.count
        var parent = Array(0..<n)

        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root {
                root = parent[root]
            }
            var curr = x
            while parent[curr] != root {
                let next = parent[curr]
                parent[curr] = root
                curr = next
            }
            return root
        }

        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb {
                // Keep the smaller index as root to preserve earliest order
                if ra < rb {
                    parent[rb] = ra
                } else {
                    parent[ra] = rb
                }
            }
        }

        var callIdToIndex: [String: Int] = [:]
        var creationIdToIndex: [String: Int] = [:]

        for (index, call) in calls.enumerated() {
            for refCallId in call.referencedCallIds {
                if let depIndex = callIdToIndex[refCallId] {
                    union(depIndex, index)
                }
            }
            for refCreationId in call.referencedCreationIds {
                if let depIndex = creationIdToIndex[refCreationId] {
                    union(depIndex, index)
                }
            }
            callIdToIndex[call.callId] = index
            for cid in call.createdClientIds {
                creationIdToIndex[cid] = index
            }
        }

        // Collect components ordered by their earliest call index, preserving relative order inside each component.
        var componentIndices: [Int: [Int]] = [:]
        var orderedRoots: [Int] = []
        for index in 0..<n {
            let root = find(index)
            if componentIndices[root] == nil {
                orderedRoots.append(root)
                componentIndices[root] = []
            }
            componentIndices[root]?.append(index)
        }

        let groups: [[MethodInvocation]] = orderedRoots.map { root in
            (componentIndices[root] ?? []).map { calls[$0] }
        }

        var batchedRequests: [JMAPRequest] = []
        var currentBatch: [MethodInvocation] = []

        for group in groups {
            if group.count > limit {
                throw JMAPError.invalidRequest(
                    "Dependent JMAP method call chain of \(group.count) calls exceeds maxCallsInRequest (\(limit))"
                )
            }
            if currentBatch.count + group.count > limit, !currentBatch.isEmpty {
                batchedRequests.append(
                    JMAPRequest(
                        using: request.using,
                        methodCalls: currentBatch,
                        createdIds: request.createdIds
                    )
                )
                currentBatch = []
            }
            currentBatch.append(contentsOf: group)
        }

        if !currentBatch.isEmpty {
            batchedRequests.append(
                JMAPRequest(
                    using: request.using,
                    methodCalls: currentBatch,
                    createdIds: request.createdIds
                )
            )
        }

        return batchedRequests
    }
}
