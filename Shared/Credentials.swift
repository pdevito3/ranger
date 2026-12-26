import Foundation
import Security

enum Credentials {
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.paul.ranger.monitor",
         kSecAttrAccount as String: id.uuidString]
    }

    static func read(_ id: UUID) throws -> String {
        var request = query(id)
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, let token = String(data: data, encoding: .utf8) else {
            throw RangerError("Credential unavailable. Edit the server and enter its credential again.")
        }
        return token
    }

    static func save(_ token: String, for id: UUID) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let key = query(id)
        var status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw RangerError("Unable to save the server credential to Keychain.") }
    }

    static func remove(_ id: UUID) { SecItemDelete(query(id) as CFDictionary) }
}

enum SharedKeychain {
    static func item(service: String, account: String) throws -> [String: Any] {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "RangerSummaryGroup") as? String,
              !group.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccessGroup as String: group,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account]
    }
}
