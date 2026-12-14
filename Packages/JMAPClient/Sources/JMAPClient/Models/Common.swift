import Foundation

// MARK: - Generic Standard JMAP Method Requests & Responses (RFC 8620 §5)

public struct GetRequest: Sendable, Equatable, Codable {
    public let accountId: String?
    public let ids: [String]?
    public let properties: [String]?

    public init(accountId: String? = nil, ids: [String]? = nil, properties: [String]? = nil) {
        self.accountId = accountId
        self.ids = ids
        self.properties = properties
    }
}

public struct GetResponse<Item: Decodable & Sendable>: Sendable, Decodable {
    public let accountId: String?
    public let state: String
    public let list: [Item]
    public let notFound: [String]
    /// False if a multi-chunk `/get` observed differing `state` tokens across chunks.
    /// When false, `state` holds the **earliest** observed state so a subsequent `/changes` replays safely.
    public let isStateConsistent: Bool

    public init(
        accountId: String? = nil,
        state: String,
        list: [Item],
        notFound: [String] = [],
        isStateConsistent: Bool = true
    ) {
        self.accountId = accountId
        self.state = state
        self.list = list
        self.notFound = notFound
        self.isStateConsistent = isStateConsistent
    }

    private enum CodingKeys: String, CodingKey {
        case accountId, state, list, notFound
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accountId = try container.decodeIfPresent(String.self, forKey: .accountId)
        self.state = try container.decodeIfPresent(String.self, forKey: .state) ?? ""
        self.list = try container.decodeIfPresent([Item].self, forKey: .list) ?? []
        self.notFound = try container.decodeIfPresent([String].self, forKey: .notFound) ?? []
        self.isStateConsistent = true
    }
}

extension GetResponse: Equatable where Item: Equatable {}

public struct ChangesRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let sinceState: String
    public let maxChanges: Int?

    public init(accountId: String, sinceState: String, maxChanges: Int? = nil) {
        self.accountId = accountId
        self.sinceState = sinceState
        self.maxChanges = maxChanges
    }
}

public struct ChangesResponse: Sendable, Equatable, Codable {
    public let accountId: String
    public let oldState: String
    public let newState: String
    public let hasMoreChanges: Bool
    public let created: [String]
    public let updated: [String]
    public let destroyed: [String]
    /// Present on `Mailbox/changes` (RFC 8621 §2.2).
    public let updatedProperties: [String]?

    public init(
        accountId: String,
        oldState: String,
        newState: String,
        hasMoreChanges: Bool,
        created: [String],
        updated: [String],
        destroyed: [String],
        updatedProperties: [String]? = nil
    ) {
        self.accountId = accountId
        self.oldState = oldState
        self.newState = newState
        self.hasMoreChanges = hasMoreChanges
        self.created = created
        self.updated = updated
        self.destroyed = destroyed
        self.updatedProperties = updatedProperties
    }

    private enum CodingKeys: String, CodingKey {
        case accountId, oldState, newState, hasMoreChanges, created, updated, destroyed, updatedProperties
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accountId = try container.decode(String.self, forKey: .accountId)
        self.oldState = try container.decode(String.self, forKey: .oldState)
        self.newState = try container.decode(String.self, forKey: .newState)
        self.hasMoreChanges = try container.decodeIfPresent(Bool.self, forKey: .hasMoreChanges) ?? false
        self.created = try container.decodeIfPresent([String].self, forKey: .created) ?? []
        self.updated = try container.decodeIfPresent([String].self, forKey: .updated) ?? []
        self.destroyed = try container.decodeIfPresent([String].self, forKey: .destroyed) ?? []
        self.updatedProperties = try container.decodeIfPresent([String].self, forKey: .updatedProperties)
    }
}

public struct SetRequest<CreateType: Encodable & Sendable>: Sendable, Encodable {
    public let accountId: String?
    public let ifInState: String?
    public let create: [String: CreateType]?
    public let update: [String: PatchObject]?
    public let destroy: [String]?

    public init(
        accountId: String? = nil,
        ifInState: String? = nil,
        create: [String: CreateType]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil
    ) {
        self.accountId = accountId
        self.ifInState = ifInState
        self.create = create
        self.update = update
        self.destroy = destroy
    }
}

public struct SetResponse<CreatedType: Decodable & Sendable>: Sendable, Decodable {
    public let accountId: String?
    public let oldState: String?
    public let newState: String?
    public let created: [String: CreatedType]?
    /// Per RFC 8620 §5.3 & §7.2, `updated[id]` is either `null` or a partial JSON object of server-changed properties
    /// (which may omit `id`, e.g., clamped `expires` on `PushSubscription/set`).
    public let updated: [String: JSONValue?]?
    public let destroyed: [String]?
    public let notCreated: [String: JMAPSetError]?
    public let notUpdated: [String: JMAPSetError]?
    public let notDestroyed: [String: JMAPSetError]?

    public init(
        accountId: String? = nil,
        oldState: String? = nil,
        newState: String? = nil,
        created: [String: CreatedType]? = nil,
        updated: [String: JSONValue?]? = nil,
        destroyed: [String]? = nil,
        notCreated: [String: JMAPSetError]? = nil,
        notUpdated: [String: JMAPSetError]? = nil,
        notDestroyed: [String: JMAPSetError]? = nil
    ) {
        self.accountId = accountId
        self.oldState = oldState
        self.newState = newState
        self.created = created
        self.updated = updated
        self.destroyed = destroyed
        self.notCreated = notCreated
        self.notUpdated = notUpdated
        self.notDestroyed = notDestroyed
    }

    /// Returns the raw partial JSON dictionary returned by the server for an updated ID, if any.
    public func updatedProperties(for id: String) -> [String: JSONValue]? {
        guard let entry = updated?[id], let value = entry else { return nil }
        return value.objectValue
    }

    /// Decodes the server-returned partial update object for `id` into `T` (if non-null).
    public func decodeUpdated<T: Decodable>(_ type: T.Type = T.self, for id: String) throws -> T? {
        guard let entry = updated?[id], let value = entry, !value.isNull else { return nil }
        return try value.decode(type)
    }

    public var hasErrors: Bool {
        !(notCreated?.isEmpty ?? true)
            || !(notUpdated?.isEmpty ?? true)
            || !(notDestroyed?.isEmpty ?? true)
    }

    /// Throws `JMAPError.setErrors` if any `notCreated`, `notUpdated`, or `notDestroyed` entry is present.
    public func throwIfAnyErrors() throws {
        guard hasErrors else { return }
        throw JMAPError.setErrors(
            notCreated: notCreated ?? [:],
            notUpdated: notUpdated ?? [:],
            notDestroyed: notDestroyed ?? [:]
        )
    }
}

extension SetResponse: Equatable where CreatedType: Equatable {}

public struct Comparator: Sendable, Hashable, Codable {
    public let property: String
    public let isAscending: Bool?
    public let collation: String?

    public init(property: String, isAscending: Bool? = nil, collation: String? = nil) {
        self.property = property
        self.isAscending = isAscending
        self.collation = collation
    }
}

public struct QueryResponse: Sendable, Equatable, Codable {
    public let accountId: String
    public let queryState: String
    public let canCalculateChanges: Bool
    public let position: Int
    public let ids: [String]
    public let total: Int?
    public let limit: Int?

    public init(
        accountId: String,
        queryState: String,
        canCalculateChanges: Bool,
        position: Int,
        ids: [String],
        total: Int? = nil,
        limit: Int? = nil
    ) {
        self.accountId = accountId
        self.queryState = queryState
        self.canCalculateChanges = canCalculateChanges
        self.position = position
        self.ids = ids
        self.total = total
        self.limit = limit
    }
}

public struct AddedItem: Sendable, Equatable, Codable {
    public let id: String
    public let index: Int

    public init(id: String, index: Int) {
        self.id = id
        self.index = index
    }
}

public struct QueryChangesResponse: Sendable, Equatable, Codable {
    public let accountId: String
    public let oldQueryState: String
    public let newQueryState: String
    public let total: Int?
    public let removed: [String]
    public let added: [AddedItem]

    public init(
        accountId: String,
        oldQueryState: String,
        newQueryState: String,
        total: Int? = nil,
        removed: [String],
        added: [AddedItem]
    ) {
        self.accountId = accountId
        self.oldQueryState = oldQueryState
        self.newQueryState = newQueryState
        self.total = total
        self.removed = removed
        self.added = added
    }
}

// MARK: - Composable JMAP Filter (RFC 8620 §5.5)

public indirect enum JMAPFilter<Condition: Codable & Sendable & Equatable>: Sendable, Equatable {
    case condition(Condition)
    case and([JMAPFilter<Condition>])
    case or([JMAPFilter<Condition>])
    case not([JMAPFilter<Condition>])
}

extension JMAPFilter: Codable {
    private enum OperatorKey: String, CodingKey {
        case `operator`
        case conditions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: OperatorKey.self)
        if let op = try container.decodeIfPresent(String.self, forKey: .operator) {
            let children = try container.decode([JMAPFilter<Condition>].self, forKey: .conditions)
            switch op.uppercased() {
            case "AND": self = .and(children)
            case "OR": self = .or(children)
            case "NOT": self = .not(children)
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .operator,
                    in: container,
                    debugDescription: "Unknown JMAP FilterOperator: \(op)"
                )
            }
        } else {
            self = .condition(try Condition(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .condition(let cond):
            try cond.encode(to: encoder)
        case .and(let children):
            var container = encoder.container(keyedBy: OperatorKey.self)
            try container.encode("AND", forKey: .operator)
            try container.encode(children, forKey: .conditions)
        case .or(let children):
            var container = encoder.container(keyedBy: OperatorKey.self)
            try container.encode("OR", forKey: .operator)
            try container.encode(children, forKey: .conditions)
        case .not(let children):
            var container = encoder.container(keyedBy: OperatorKey.self)
            try container.encode("NOT", forKey: .operator)
            try container.encode(children, forKey: .conditions)
        }
    }
}

// MARK: - RFC 8621 EmailAddress

public struct EmailAddress: Sendable, Hashable, Codable {
    public let name: String?
    public let email: String

    public init(name: String? = nil, email: String) {
        self.name = name
        self.email = email
    }
}
