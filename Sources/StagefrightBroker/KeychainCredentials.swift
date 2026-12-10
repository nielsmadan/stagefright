import Foundation
import Security

protocol CredentialStorage: Sendable {
    func add(_ token: String, account: String) throws
    func token(account: String) throws -> String?
    func remove(account: String) throws
}

final class KeychainCredentials: CredentialStorage {
    private let keychain: KeychainReference?
    private static let service = "Stagefright Binding Token"

    init(keychain: SecKeychain? = nil) {
        self.keychain = keychain.map(KeychainReference.init)
    }

    func add(_ token: String, account: String) throws {
        var attributes = Self.attributes(account: account)
        attributes[kSecValueData as String] = Data(token.utf8)
        if let keychain { attributes[kSecUseKeychain as String] = keychain.value }
        try Self.check(SecItemAdd(attributes as CFDictionary, nil))
    }

    func token(account: String) throws -> String? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw CredentialBrokerError.invalidCredential
        }
        return value
    }

    func remove(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    private static func attributes(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func query(account: String) -> [String: Any] {
        var attributes = Self.attributes(account: account)
        if let keychain { attributes[kSecMatchSearchList as String] = [keychain.value] }
        return attributes
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw CredentialBrokerError.keychain(status) }
    }

    private struct KeychainReference: @unchecked Sendable {
        let value: SecKeychain
    }
}
