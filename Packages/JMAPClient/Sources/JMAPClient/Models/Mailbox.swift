import Foundation

/// Standard and Fastmail-extended mailbox roles (RFC 8621 §2 / IANA IMAP Mailbox Name Attributes).
public enum MailboxRole: Sendable, Hashable {
    case inbox
    case archive
    case drafts
    case sent
    case trash
    case junk
    case important
    case scheduled
    case snoozed
    case flagged
    case all
    case custom(String)

    public init(rawValue: String) {
        switch rawValue.lowercased() {
        case "inbox": self = .inbox
        case "archive": self = .archive
        case "drafts": self = .drafts
        case "sent": self = .sent
        case "trash": self = .trash
        case "junk": self = .junk
        case "important": self = .important
        case "scheduled": self = .scheduled
        case "snoozed": self = .snoozed
        case "flagged": self = .flagged
        case "all": self = .all
        default: self = .custom(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .inbox: return "inbox"
        case .archive: return "archive"
        case .drafts: return "drafts"
        case .sent: return "sent"
        case .trash: return "trash"
        case .junk: return "junk"
        case .important: return "important"
        case .scheduled: return "scheduled"
        case .snoozed: return "snoozed"
        case .flagged: return "flagged"
        case .all: return "all"
        case .custom(let value): return value
        }
    }
}

extension MailboxRole: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// RFC 8621 §2 `MailboxRights`.
public struct MailboxRights: Sendable, Equatable, Codable {
    public let mayReadItems: Bool
    public let mayAddItems: Bool
    public let mayRemoveItems: Bool
    public let maySetSeen: Bool
    public let maySetKeywords: Bool
    public let mayCreateChild: Bool
    public let mayRename: Bool
    public let mayDelete: Bool
    public let maySubmit: Bool

    public init(
        mayReadItems: Bool = true,
        mayAddItems: Bool = true,
        mayRemoveItems: Bool = true,
        maySetSeen: Bool = true,
        maySetKeywords: Bool = true,
        mayCreateChild: Bool = true,
        mayRename: Bool = true,
        mayDelete: Bool = true,
        maySubmit: Bool = true
    ) {
        self.mayReadItems = mayReadItems
        self.mayAddItems = mayAddItems
        self.mayRemoveItems = mayRemoveItems
        self.maySetSeen = maySetSeen
        self.maySetKeywords = maySetKeywords
        self.mayCreateChild = mayCreateChild
        self.mayRename = mayRename
        self.mayDelete = mayDelete
        self.maySubmit = maySubmit
    }
}

/// RFC 8621 §2 `Mailbox` object.
public struct Mailbox: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let name: String?
    public let parentId: String?
    public let role: MailboxRole?
    public let sortOrder: Int?
    public let totalEmails: Int?
    public let unreadEmails: Int?
    public let totalThreads: Int?
    public let unreadThreads: Int?
    public let myRights: MailboxRights?
    public let isSubscribed: Bool?

    public init(
        id: String,
        name: String? = nil,
        parentId: String? = nil,
        role: MailboxRole? = nil,
        sortOrder: Int? = nil,
        totalEmails: Int? = nil,
        unreadEmails: Int? = nil,
        totalThreads: Int? = nil,
        unreadThreads: Int? = nil,
        myRights: MailboxRights? = nil,
        isSubscribed: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.parentId = parentId
        self.role = role
        self.sortOrder = sortOrder
        self.totalEmails = totalEmails
        self.unreadEmails = unreadEmails
        self.totalThreads = totalThreads
        self.unreadThreads = unreadThreads
        self.myRights = myRights
        self.isSubscribed = isSubscribed
    }
}

/// Payload for creating a mailbox in `Mailbox/set`.
public struct MailboxCreate: Sendable, Equatable, Codable {
    public let name: String
    public let parentId: String?
    public let role: MailboxRole?
    public let sortOrder: Int?
    public let isSubscribed: Bool?

    public init(
        name: String,
        parentId: String? = nil,
        role: MailboxRole? = nil,
        sortOrder: Int? = nil,
        isSubscribed: Bool? = nil
    ) {
        self.name = name
        self.parentId = parentId
        self.role = role
        self.sortOrder = sortOrder
        self.isSubscribed = isSubscribed
    }
}

/// RFC 8621 §2.3 `Mailbox/query` filter condition.
public struct MailboxFilterCondition: Sendable, Equatable, Codable {
    public let parentId: String?
    public let name: String?
    public let role: MailboxRole?
    public let hasAnyRole: Bool?
    public let isSubscribed: Bool?

    public init(
        parentId: String? = nil,
        name: String? = nil,
        role: MailboxRole? = nil,
        hasAnyRole: Bool? = nil,
        isSubscribed: Bool? = nil
    ) {
        self.parentId = parentId
        self.name = name
        self.role = role
        self.hasAnyRole = hasAnyRole
        self.isSubscribed = isSubscribed
    }
}

public typealias MailboxFilter = JMAPFilter<MailboxFilterCondition>

public struct MailboxQueryRequest: Sendable, Equatable, Codable {
    public let accountId: String
    public let filter: MailboxFilter?
    public let sort: [Comparator]?
    public let position: Int?
    public let anchor: String?
    public let anchorOffset: Int?
    public let limit: Int?
    public let calculateTotal: Bool?
    public let sortAsTree: Bool?
    public let filterAsTree: Bool?

    public init(
        accountId: String,
        filter: MailboxFilter? = nil,
        sort: [Comparator]? = nil,
        position: Int? = nil,
        anchor: String? = nil,
        anchorOffset: Int? = nil,
        limit: Int? = nil,
        calculateTotal: Bool? = nil,
        sortAsTree: Bool? = nil,
        filterAsTree: Bool? = nil
    ) {
        self.accountId = accountId
        self.filter = filter
        self.sort = sort
        self.position = position
        self.anchor = anchor
        self.anchorOffset = anchorOffset
        self.limit = limit
        self.calculateTotal = calculateTotal
        self.sortAsTree = sortAsTree
        self.filterAsTree = filterAsTree
    }
}

public struct MailboxSetRequest: Sendable, Encodable {
    public let accountId: String
    public let ifInState: String?
    public let create: [String: MailboxCreate]?
    public let update: [String: PatchObject]?
    public let destroy: [String]?
    public let onDestroyRemoveEmails: Bool?

    public init(
        accountId: String,
        ifInState: String? = nil,
        create: [String: MailboxCreate]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil,
        onDestroyRemoveEmails: Bool? = nil
    ) {
        self.accountId = accountId
        self.ifInState = ifInState
        self.create = create
        self.update = update
        self.destroy = destroy
        self.onDestroyRemoveEmails = onDestroyRemoveEmails
    }
}

/// Typed `PatchObject` builders for `Mailbox/set` updates.
public extension PatchObject {
    static func mailboxUpdate(
        name: String? = nil,
        parentId: String?? = nil,
        role: MailboxRole?? = nil,
        sortOrder: Int? = nil,
        isSubscribed: Bool? = nil
    ) -> PatchObject {
        var patch = PatchObject()
        if let name {
            patch["name"] = .string(name)
        }
        if let parentId {
            patch["parentId"] = parentId.map { .string($0) } ?? .null
        }
        if let role {
            patch["role"] = role.map { .string($0.rawValue) } ?? .null
        }
        if let sortOrder {
            patch["sortOrder"] = .int(Int64(sortOrder))
        }
        if let isSubscribed {
            patch["isSubscribed"] = .bool(isSubscribed)
        }
        return patch
    }
}

// MARK: - JMAPClient Mailbox Methods

public extension JMAPClient {
    func getMailboxes(
        accountId: String? = nil,
        ids: [String]? = nil,
        properties: [String]? = nil
    ) async throws -> GetResponse<Mailbox> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        return try await executeChunkedGet(
            method: "Mailbox/get",
            accountId: resolved,
            ids: ids,
            properties: properties,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func queryMailboxes(
        accountId: String? = nil,
        filter: MailboxFilter? = nil,
        sort: [Comparator]? = nil,
        position: Int? = nil,
        anchor: String? = nil,
        anchorOffset: Int? = nil,
        limit: Int? = nil,
        calculateTotal: Bool? = nil,
        sortAsTree: Bool? = nil,
        filterAsTree: Bool? = nil
    ) async throws -> QueryResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = MailboxQueryRequest(
            accountId: resolved,
            filter: filter,
            sort: sort,
            position: position,
            anchor: anchor,
            anchorOffset: anchorOffset,
            limit: limit,
            calculateTotal: calculateTotal,
            sortAsTree: sortAsTree,
            filterAsTree: filterAsTree
        )
        return try await executeSingle(
            method: "Mailbox/query",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func getMailboxChanges(
        accountId: String? = nil,
        sinceState: String,
        maxChanges: Int? = nil
    ) async throws -> ChangesResponse {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = ChangesRequest(accountId: resolved, sinceState: sinceState, maxChanges: maxChanges)
        return try await executeSingle(
            method: "Mailbox/changes",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }

    func setMailboxes(
        accountId: String? = nil,
        ifInState: String? = nil,
        create: [String: MailboxCreate]? = nil,
        update: [String: PatchObject]? = nil,
        destroy: [String]? = nil,
        onDestroyRemoveEmails: Bool? = nil
    ) async throws -> SetResponse<Mailbox> {
        let resolved = try await resolveAccountId(accountId, for: JMAPCapability.mail)
        let request = MailboxSetRequest(
            accountId: resolved,
            ifInState: ifInState,
            create: create,
            update: update,
            destroy: destroy,
            onDestroyRemoveEmails: onDestroyRemoveEmails
        )
        return try await executeSingle(
            method: "Mailbox/set",
            arguments: request,
            using: [JMAPCapability.core, JMAPCapability.mail]
        )
    }
}
