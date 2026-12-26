import Foundation
import Security
import WidgetKit

enum WidgetCache {
    static let kind = "RangerHealth"

    private static func query() throws -> [String: Any] {
        try SharedKeychain.item(service: "com.paul.ranger.widget", account: "summary")
    }

    static func read() throws -> [WidgetHostSummary] {
        var key = try query()
        key[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(key as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = value as? Data else { throw CocoaError(.fileReadUnknown) }
        return try JSONDecoder().decode([WidgetHostSummary].self, from: data)
    }

    static func write(_ hosts: [WidgetHostSummary]) throws {
        let key = try query()
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(hosts),
                                        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
