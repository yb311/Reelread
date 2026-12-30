import Foundation
import Security

enum Keychain {
    private static func base(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "ai.omnivideo.mac", kSecAttrAccount: account]
    }

    static func readKey(_ account: String) -> String? {
        var query = base(account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func saveKey(_ key: String?, _ account: String) -> Bool {
        SecItemDelete(base(account) as CFDictionary)
        guard let key, !key.isEmpty else { return true }
        var attributes = base(account)
        attributes[kSecValueData] = Data(key.utf8)
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }
}
