import Foundation
import Security

enum WiredTrust {
    #if MAC_EXTEND_CHECK
    private static let service = "local.macextend.MacExtend.check.\(UUID().uuidString)"
    #else
    private static let service = "local.macextend.MacExtend.wired"
    #endif
    static let receiverAccount = "receiver"

    static let receiverID: UUID = {
        let key = "WiredReceiverID"
        if let value = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: value) {
            return id
        }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()

    private static func query(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    static func read(_ account: String) -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let key = result as? Data, key.count == 32 else { return nil }
        return key
    }

    static func save(_ key: Data, as account: String) -> Bool {
        var request = query(account)
        let attributes = [kSecValueData as String: key]
        let status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = key
            return SecItemAdd(request as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func forget() -> Bool {
        let status = SecItemDelete(query() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
