import Foundation
import Security

/// Abstraction for storing and retrieving sensitive credentials (e.g., LLM API keys).
public protocol SecretStore: Sendable {
    func saveSecret(_ secret: String, forAccount account: String) async throws
    func readSecret(forAccount account: String) async throws -> String?
    func deleteSecret(forAccount account: String) async throws
}

/// Errors raised by `KeychainSecretStore`.
public enum SecretStoreError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain operation failed with status \(status)."
        case .encodingFailed:
            return "Failed to encode or decode credential data."
        }
    }
}

/// macOS Keychain implementation of `SecretStore`. API keys are never saved in SQLite or UserDefaults.
public final class KeychainSecretStore: SecretStore, Sendable {
    private let service: String

    public init(service: String = "com.chapreel.llm.apikey") {
        self.service = service
    }

    public static func accountName(for kind: LLMProviderKind) -> String {
        "provider.\(kind.rawValue)"
    }

    public func saveSecret(_ secret: String, forAccount account: String) async throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try await deleteSecret(forAccount: account)
            return
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw SecretStoreError.encodingFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SecretStoreError.unexpectedStatus(addStatus)
            }
            return
        }
        throw SecretStoreError.unexpectedStatus(updateStatus)
    }

    public func readSecret(forAccount account: String) async throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let decoded = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.encodingFailed
        }
        return decoded
    }

    public func deleteSecret(forAccount account: String) async throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw SecretStoreError.unexpectedStatus(status)
    }
}

/// Thread-safe in-memory secret store for headless tests.
public actor InMemorySecretStore: SecretStore {
    private var storage: [String: String]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func saveSecret(_ secret: String, forAccount account: String) async throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = trimmed
        }
    }

    public func readSecret(forAccount account: String) async throws -> String? {
        storage[account]
    }

    public func deleteSecret(forAccount account: String) async throws {
        storage.removeValue(forKey: account)
    }
}
