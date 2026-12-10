import Camlock
import Foundation
import Security
import Synchronization

protocol ScoringCredentials: Sendable {
    func load() throws -> String?
    func save(_ key: String) throws
    func remove() throws
}

struct OpenRouterKeychain: ScoringCredentials {
    private let keychain: KeychainReference?

    init(keychain: SecKeychain? = nil) { self.keychain = keychain.map(KeychainReference.init) }

    func load() throws -> String? {
        var request = searchQuery
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw ScoringConfigurationError.invalidKey
        }
        return try Self.validate(key)
    }

    func save(_ key: String) throws {
        let data = Data(try Self.validate(key).utf8)
        let values = [kSecValueData as String: data]
        let status = SecItemUpdate(searchQuery as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            if let keychain { item[kSecUseKeychain as String] = keychain.value }
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func remove() throws {
        let status = SecItemDelete(searchQuery as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private var searchQuery: [String: Any] {
        guard let keychain else { return query }
        var request = query
        request[kSecMatchSearchList as String] = [keychain.value]
        return request
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Stagefright OpenRouter API Key",
            kSecAttrAccount as String: "openrouter",
        ]
    }

    static func validate(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096,
              trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ScoringConfigurationError.invalidKey
        }
        return trimmed
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw ScoringConfigurationError.keychain(status) }
    }

    private struct KeychainReference: @unchecked Sendable {
        let value: SecKeychain
    }
}

final class EphemeralScoringCredentials: ScoringCredentials {
    private let key = Mutex<String?>(nil)

    func load() -> String? { key.withLock { $0 } }
    func save(_ key: String) throws {
        let validated = try OpenRouterKeychain.validate(key)
        self.key.withLock { $0 = validated }
    }
    func remove() { key.withLock { $0 = nil } }
}

struct DisabledScoringTransport: HTTPTransport {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw CamlockError(.networkError)
    }
}

enum ScoringConfigurationError: LocalizedError {
    case invalidKey
    case invalidModel
    case keychain(OSStatus)
    case keychainBusy

    var errorDescription: String? {
        switch self {
        case .invalidKey: "Enter a regular OpenRouter API key without embedded whitespace."
        case .invalidModel: "Enter a specific OpenRouter model ID, such as provider/model, or leave the field blank."
        case .keychain(let status): "Stagefright couldn’t access the OpenRouter Keychain entry (\(status))."
        case .keychainBusy: "Another OpenRouter Keychain operation is in progress."
        }
    }
}
