import Foundation
import Security
import StagefrightCore

protocol CredentialStorage: Sendable {
    func add(_ token: String, account: String) throws
    func token(account: String) throws -> String?
    func remove(account: String) throws
}

final class KeychainCredentials: CredentialStorage, ApprovalRuleAuthority {
    private struct Item: Codable {
        let token: String
        var approvals: [String: Data]
    }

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

    private func item(account: String) throws -> Item? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data else { throw CredentialBrokerError.invalidCredential }
        if data.first == 0 { return try JSONDecoder().decode(Item.self, from: data.dropFirst()) }
        guard let value = String(data: data, encoding: .utf8) else {
            throw CredentialBrokerError.invalidCredential
        }
        return Item(token: value, approvals: [:])
    }

    func token(account: String) throws -> String? { try item(account: account)?.token }

    func permits(_ rule: ApprovalRule) throws -> Bool {
        let saved = try item(account: rule.binding.definition.credential.keychainAccount)?.approvals[rule.id.uuidString]
        return try saved == rule.fingerprint()
    }

    func grant(_ rule: ApprovalRule) throws {
        try update(rule, grant: true)
    }

    func revoke(_ rule: ApprovalRule) throws {
        try update(rule, grant: false)
    }

    private func update(_ rule: ApprovalRule, grant: Bool) throws {
        let account = rule.binding.definition.credential.keychainAccount
        guard var item = try item(account: account) else {
            if grant { throw CredentialBrokerError.credentialRequired }
            return
        }
        item.approvals[rule.id.uuidString] = grant ? try rule.fingerprint() : nil
        let data = Data([0]) + (try JSONEncoder().encode(item))
        try Self.check(SecItemUpdate(query(account: account) as CFDictionary, [kSecValueData as String: data] as CFDictionary))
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
