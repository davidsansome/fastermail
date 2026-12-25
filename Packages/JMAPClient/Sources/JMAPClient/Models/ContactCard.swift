import Foundation

/// RFC 9553 / RFC 9610 JSContact `NameComponent`.
public struct ContactNameComponent: Sendable, Equatable, Codable {
    public let kind: String?
    public let value: String

    public init(kind: String? = nil, value: String) {
        self.kind = kind
        self.value = value
    }
}

/// RFC 9553 / RFC 9610 JSContact `Name`.
public struct ContactName: Sendable, Equatable, Codable {
    public let full: String?
    public let components: [ContactNameComponent]?
    public let isOrdered: Bool?

    public init(full: String? = nil, components: [ContactNameComponent]? = nil, isOrdered: Bool? = nil) {
        self.full = full
        self.components = components
        self.isOrdered = isOrdered
    }

    public var formattedName: String? {
        if let full, !full.isEmpty {
            return full
        }
        guard let components, !components.isEmpty else { return nil }
        let joined = components.map(\.value).filter { !$0.isEmpty }.joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }
}

/// RFC 9553 / RFC 9610 JSContact `EmailAddress`.
public struct ContactEmail: Sendable, Equatable, Codable {
    public let address: String
    public let contexts: [String: Bool]?
    public let pref: Int?
    public let label: String?

    public init(
        address: String,
        contexts: [String: Bool]? = nil,
        pref: Int? = nil,
        label: String? = nil
    ) {
        self.address = address
        self.contexts = contexts
        self.pref = pref
        self.label = label
    }
}

/// RFC 9553 / RFC 9610 JSContact `Phone`.
public struct ContactPhone: Sendable, Equatable, Codable {
    public let number: String
    public let contexts: [String: Bool]?
    public let pref: Int?
    public let label: String?

    public init(
        number: String,
        contexts: [String: Bool]? = nil,
        pref: Int? = nil,
        label: String? = nil
    ) {
        self.number = number
        self.contexts = contexts
        self.pref = pref
        self.label = label
    }
}

/// RFC 9553 / RFC 9610 JSContact `Organization`.
public struct ContactOrganization: Sendable, Equatable, Codable {
    public let name: String?
    public let units: [ContactOrganizationUnit]?

    public init(name: String? = nil, units: [ContactOrganizationUnit]? = nil) {
        self.name = name
        self.units = units
    }
}

public struct ContactOrganizationUnit: Sendable, Equatable, Codable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

/// RFC 9553 / RFC 9610 JSContact `Media`, such as a contact's photo.
public struct ContactMedia: Sendable, Equatable, Codable {
    public let kind: String?
    public let blobId: String?
    public let mediaType: String?

    public init(kind: String? = nil, blobId: String? = nil, mediaType: String? = nil) {
        self.kind = kind
        self.blobId = blobId
        self.mediaType = mediaType
    }
}

/// RFC 9610 `ContactCard` object.
public struct ContactCard: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let addressBookIds: [String: Bool]?
    public let uid: String?
    public let kind: String?
    public let name: ContactName?
    public let emails: [String: ContactEmail]?
    public let phones: [String: ContactPhone]?
    public let organizations: [String: ContactOrganization]?
    public let notes: [String: JSONValue]?
    public let media: [String: ContactMedia]?

    public init(
        id: String,
        addressBookIds: [String: Bool]? = nil,
        uid: String? = nil,
        kind: String? = nil,
        name: ContactName? = nil,
        emails: [String: ContactEmail]? = nil,
        phones: [String: ContactPhone]? = nil,
        organizations: [String: ContactOrganization]? = nil,
        notes: [String: JSONValue]? = nil,
        media: [String: ContactMedia]? = nil
    ) {
        self.id = id
        self.addressBookIds = addressBookIds
        self.uid = uid
        self.kind = kind
        self.name = name
        self.emails = emails
        self.phones = phones
        self.organizations = organizations
        self.notes = notes
        self.media = media
    }

    /// Blob of the contact's photo, if one was uploaded.
    public var photoBlobId: String? {
        media?.sorted { $0.key < $1.key }.first { $0.value.kind == "photo" }?.value.blobId
    }

    /// Best human-readable display name for autocomplete/contact rendering.
    public var displayName: String? {
        if let formatted = name?.formattedName {
            return formatted
        }
        if let orgName = organizations?.values.compactMap(\.name).first(where: { !$0.isEmpty }) {
            return orgName
        }
        return sortedEmails.first?.address
    }

    /// All email addresses sorted by `pref` (lowest first), then address.
    public var sortedEmails: [ContactEmail] {
        guard let emails else { return [] }
        return emails.values.sorted { lhs, rhs in
            let lPref = lhs.pref ?? Int.max
            let rPref = rhs.pref ?? Int.max
            if lPref != rPref { return lPref < rPref }
            return lhs.address.localizedCaseInsensitiveCompare(rhs.address) == .orderedAscending
        }
    }
}

/// Result wrapper indicating whether RFC 9610 Contacts (`urn:ietf:params:jmap:contacts`) is supported by the server.
public enum ContactCardResult<Value: Sendable & Equatable>: Sendable, Equatable {
    case available(Value)
    case unsupported
}

// MARK: - JMAPClient ContactCard Methods (with Graceful Fallback)

public extension JMAPClient {
    /// Checks whether the discovered session advertises `urn:ietf:params:jmap:contacts`.
    func supportsContacts(accountId: String? = nil) async throws -> Bool {
        let session = try await discoverSession()
        return session.supportsContacts(accountId: accountId)
    }

    /// Fetches `ContactCard` objects via `ContactCard/get`.
    /// Gracefully returns `.unsupported` when `urn:ietf:params:jmap:contacts` is not advertised or rejected by the server.
    func getContactCards(
        accountId: String? = nil,
        ids: [String]? = nil,
        properties: [String]? = nil
    ) async throws -> ContactCardResult<GetResponse<ContactCard>> {
        let session = try await discoverSession()
        guard session.supportsContacts(accountId: accountId),
              let resolved = accountId ?? session.primaryContactsAccountId ?? session.primaryMailAccountId else {
            return .unsupported
        }

        do {
            let response: GetResponse<ContactCard> = try await executeChunkedGet(
                method: "ContactCard/get",
                accountId: resolved,
                ids: ids,
                properties: properties,
                using: [JMAPCapability.core, JMAPCapability.contacts]
            )
            return .available(response)
        } catch let error as JMAPError {
            if isContactsUnsupportedError(error) {
                return .unsupported
            }
            throw error
        }
    }

    /// Fetches `ContactCard` delta changes via `ContactCard/changes`.
    /// Gracefully returns `.unsupported` when `urn:ietf:params:jmap:contacts` is not advertised or rejected by the server.
    func getContactCardChanges(
        accountId: String? = nil,
        sinceState: String,
        maxChanges: Int? = nil
    ) async throws -> ContactCardResult<ChangesResponse> {
        let session = try await discoverSession()
        guard session.supportsContacts(accountId: accountId),
              let resolved = accountId ?? session.primaryContactsAccountId ?? session.primaryMailAccountId else {
            return .unsupported
        }

        let request = ChangesRequest(accountId: resolved, sinceState: sinceState, maxChanges: maxChanges)
        do {
            let response: ChangesResponse = try await executeSingle(
                method: "ContactCard/changes",
                arguments: request,
                using: [JMAPCapability.core, JMAPCapability.contacts]
            )
            return .available(response)
        } catch let error as JMAPError {
            if isContactsUnsupportedError(error) {
                return .unsupported
            }
            throw error
        }
    }

    private func isContactsUnsupportedError(_ error: JMAPError) -> Bool {
        switch error {
        case .unsupportedCapability(JMAPCapability.contacts):
            return true
        case .requestProblem(let problem) where problem.isUnknownCapability:
            return true
        case .methodError(let methodError)
            where methodError.type == .unknownMethod || methodError.type == .accountNotSupportedByMethod:
            return true
        default:
            return false
        }
    }
}
