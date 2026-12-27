import Foundation

/// Pluggable persistence interface for the signed-in end-user JWT.
public protocol TokenStorage: Sendable {
    func get() async -> String?
    func set(_ token: String?) async
}

/// Thread-safe in-memory token storage (default for tests and scripts).
public actor MemoryTokenStorage: TokenStorage {
    private var token: String?

    public init(_ initialToken: String? = nil) {
        self.token = initialToken
    }

    public func get() async -> String? {
        token
    }

    public func set(_ token: String?) async {
        self.token = token
    }
}

#if canImport(Security)
import Security

/// Apple Keychain-backed [TokenStorage] for iOS, macOS, tvOS, watchOS, and visionOS apps.
public actor KeychainTokenStorage: TokenStorage {
    public let service: String
    public let account: String
    public let accessGroup: String?
    private var memoryFallback: String?

    public init(
        service: String = "com.backenly.sdk",
        account: String = "backenly_user_token",
        accessGroup: String? = nil
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    public func get() async -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return String(data: data, encoding: .utf8)
        }
        if status == errSecItemNotFound {
            return memoryFallback
        }
        return memoryFallback
    }

    public func set(_ token: String?) async {
        memoryFallback = token
        let query = baseQuery()
        guard let token, !token.isEmpty, let data = token.data(using: .utf8) else {
            SecItemDelete(query as CFDictionary)
            return
        }

        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attrs { addQuery[k] = v }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}
#endif
