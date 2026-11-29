import Foundation
import Security

/// Minimal generic-password Keychain wrapper (VPN credentials by default; Vault Sync uses its own service).
enum KeychainStore {
    private static let defaultService = "com.pathfinder.vpn"

    private static func query(_ account: String, _ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String, service: String = defaultService) -> String? {
        var q = query(account, service)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func has(_ account: String, service: String = defaultService) -> Bool { get(account, service: service) != nil }

    @discardableResult
    static func set(_ value: String, for account: String, service: String = defaultService) -> Bool {
        remove(account, service: service)
        var q = query(account, service)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func remove(_ account: String, service: String = defaultService) {
        SecItemDelete(query(account, service) as CFDictionary)
    }
}
