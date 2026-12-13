import Foundation
#if canImport(Security)
import Security
#endif

/// Errors thrown by `CredentialStore` implementations.
public enum CredentialStoreError: Error, Sendable, Equatable {
    case encodingFailed
    case unexpectedStatus(Int32)
    case unavailableOnPlatform
}

/// Abstraction for secure storage of camera passwords, PIN hashes, and integration tokens.
public protocol CredentialStore: Sendable {
    func saveSecret(_ data: Data, forKey key: String) async throws
    func loadSecret(forKey key: String) async throws -> Data?
    func deleteSecret(forKey key: String) async throws
    func allKeys() async throws -> [String]
}

public extension CredentialStore {
    func saveString(_ value: String, forKey key: String) async throws {
        guard let data = value.data(using: .utf8) else {
            throw CredentialStoreError.encodingFailed
        }
        try await saveSecret(data, forKey: key)
    }

    func loadString(forKey key: String) async throws -> String? {
        guard let data = try await loadSecret(forKey: key) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

/// Keychain-backed credential store using Apple `Security.framework`.
public struct KeychainCredentialStore: CredentialStore, Sendable {
    public let service: String
    public let accessGroup: String?

    public init(service: String = "com.ipcams.credentials", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func saveSecret(_ data: Data, forKey key: String) async throws {
        #if canImport(Security)
        var query = baseQuery(forKey: key)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(query as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let searchQuery = baseQuery(forKey: key)
            let updateAttributes: [String: Any] = [
                kSecValueData as String: data
            ]
            let updateStatus = SecItemUpdate(searchQuery as CFDictionary, updateAttributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw CredentialStoreError.unexpectedStatus(updateStatus)
            }
        } else if addStatus != errSecSuccess {
            throw CredentialStoreError.unexpectedStatus(addStatus)
        }
        #else
        throw CredentialStoreError.unavailableOnPlatform
        #endif
    }

    public func loadSecret(forKey key: String) async throws -> Data? {
        #if canImport(Security)
        var query = baseQuery(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw CredentialStoreError.unexpectedStatus(status)
        }
        return result as? Data
        #else
        throw CredentialStoreError.unavailableOnPlatform
        #endif
    }

    public func deleteSecret(forKey key: String) async throws {
        #if canImport(Security)
        let query = baseQuery(forKey: key)
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw CredentialStoreError.unexpectedStatus(status)
        }
        #else
        throw CredentialStoreError.unavailableOnPlatform
        #endif
    }

    public func allKeys() async throws -> [String] {
        #if canImport(Security)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw CredentialStoreError.unexpectedStatus(status)
        }
        guard let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
        #else
        throw CredentialStoreError.unavailableOnPlatform
        #endif
    }

    #if canImport(Security)
    private func baseQuery(forKey key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
    #endif
}

/// Actor-isolated in-memory `CredentialStore` suitable for unit tests and previews.
public actor InMemoryCredentialStore: CredentialStore {
    private var storage: [String: Data]

    public init(initialSecrets: [String: Data] = [:]) {
        self.storage = initialSecrets
    }

    public func saveSecret(_ data: Data, forKey key: String) async throws {
        storage[key] = data
    }

    public func loadSecret(forKey key: String) async throws -> Data? {
        storage[key]
    }

    public func deleteSecret(forKey key: String) async throws {
        storage.removeValue(forKey: key)
    }

    public func allKeys() async throws -> [String] {
        Array(storage.keys).sorted()
    }
}
