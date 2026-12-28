import Foundation
import Security
import VeilEngine
import VeilProtocol

protocol MCPSecretStore: Sendable {
    func read(_ id: String) throws -> [String: String]
    func add(_ values: [String: String], id: String) throws
    func remove(_ id: String)
}

struct KeychainMCPSecrets: MCPSecretStore {
    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: HostKeychain.mcp.service(),
         kSecAttrAccount as String: id, kSecUseDataProtectionKeychain as String: false]
    }
    func read(_ id: String) throws -> [String: String] {
        var q = query(id), result: CFTypeRef?
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let values = try? JSONDecoder().decode([String: String].self, from: data)
        else { throw DomainError(VPErrorCode.secretUnavailable) }
        return values
    }
    func add(_ values: [String: String], id: String) throws {
        var q = query(id)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecValueData as String] = try JSONEncoder().encode(values)
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw DomainError(VPErrorCode.secretUnavailable) }
    }
    func remove(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}
