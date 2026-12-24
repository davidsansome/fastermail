import Foundation
import Synchronization
#if canImport(Security)
import Security
#endif

/// Protocol abstracting secret persistence so production code uses `SharedKeychain`
/// and unit tests can inject `InMemoryKeychain`.
public protocol KeychainStoring: Sendable {
    func setData(_ data: Data, forKey key: String) throws
    func data(forKey key: String) throws -> Data?
    func delete(forKey key: String) throws
    func deleteAll() throws
}

extension KeychainStoring {
    public func setString(_ value: String, forKey key: String) throws {
        try setData(Data(value.utf8), forKey: key)
    }

    public func string(forKey key: String) throws -> String? {
        guard let data = try data(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Where the account's credentials are kept in the Keychain.
public enum CredentialKey {
    public static let apiToken = "fastmail.apiToken"
    public static let sessionURL = "fastmail.sessionURL"
    public static let accountId = "fastmail.accountId"
    public static let accountEmail = "fastmail.accountEmail"
    public static let accountDisplayName = "fastmail.accountDisplayName"
}

/// Shared App Group Keychain wrapper using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// so both the main app and the Notification Service Extension can access Fastmail credentials
/// and RFC 8291 push decryption keys in the background after first unlock.
public struct SharedKeychain: KeychainStoring, Sendable {
    /// The shared Keychain. Debug builds without a signature, as in the simulator, have no access to it
    /// (`errSecMissingEntitlement`, -34018) and get one of their own.
    public static func forThisBuild(onFallback: () -> Void = {}) -> SharedKeychain {
        let shared = SharedKeychain()
        #if DEBUG
        do {
            _ = try shared.data(forKey: "__probe__")
        } catch StorageError.keychainError(status: -34018) {
            onFallback()
            return SharedKeychain(accessGroup: nil)
        } catch {}
        #endif
        return shared
    }

    public let service: String
    public let accessGroup: String?

    public init(
        service: String = StorageConstants.bundleIdentifier,
        accessGroup: String? = StorageConstants.appGroupIdentifier
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    #if canImport(Security)
    /// Builds the base Keychain query dictionary used for lookups and deletions.
    /// Exposed for verification in unit tests.
    public func baseQuery(forKey key: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        if let key {
            query[kSecAttrAccount as String] = key
        }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// Builds the add-item Keychain dictionary including `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
    public func addQuery(data: Data, forKey key: String) -> [String: Any] {
        var query = baseQuery(forKey: key)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return query
    }

    public func setData(_ data: Data, forKey key: String) throws {
        let addDictionary = addQuery(data: data, forKey: key)
        let addStatus = SecItemAdd(addDictionary as CFDictionary, nil)

        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let matchQuery = baseQuery(forKey: key)
            let updates: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updates as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw StorageError.keychainError(status: updateStatus)
            }
            return
        }

        throw StorageError.keychainError(status: addStatus)
    }

    public func data(forKey key: String) throws -> Data? {
        var query = baseQuery(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw StorageError.keychainError(status: status)
        }
        return item as? Data
    }

    public func delete(forKey key: String) throws {
        let query = baseQuery(forKey: key)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StorageError.keychainError(status: status)
        }
    }

    public func deleteAll() throws {
        let query = baseQuery(forKey: nil)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StorageError.keychainError(status: status)
        }
    }
    #else
    public func setData(_ data: Data, forKey key: String) throws {
        throw StorageError.keychainError(status: -1)
    }

    public func data(forKey key: String) throws -> Data? {
        throw StorageError.keychainError(status: -1)
    }

    public func delete(forKey key: String) throws {
        throw StorageError.keychainError(status: -1)
    }

    public func deleteAll() throws {
        throw StorageError.keychainError(status: -1)
    }
    #endif
}

/// Thread-safe in-memory `KeychainStoring` implementation for unit tests and previews.
public final class InMemoryKeychain: KeychainStoring, Sendable {
    private let storage: Mutex<[String: Data]>

    public init(initialItems: [String: Data] = [:]) {
        self.storage = Mutex(initialItems)
    }

    public func setData(_ data: Data, forKey key: String) throws {
        storage.withLock { $0[key] = data }
    }

    public func data(forKey key: String) throws -> Data? {
        storage.withLock { $0[key] }
    }

    public func delete(forKey key: String) throws {
        storage.withLock { _ = $0.removeValue(forKey: key) }
    }

    public func deleteAll() throws {
        storage.withLock { $0.removeAll() }
    }
}
