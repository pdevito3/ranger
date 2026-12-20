import Foundation
import Security
import WidgetKit

struct WidgetEndpoint: Codable {
    let url: URL
    let token: String
}

struct WidgetHostSummary: Codable {
    let name: String
    let observedAt: Date?
    let isOffline: Bool
    let temperatureCelsius: Double?
    let alertCount: Int

    var endpoint: WidgetEndpoint? = nil

    var freshnessWindow: TimeInterval? = nil

    static let freshFor: TimeInterval = 5 * 60

    enum Health {
        case unknown, stale, offline, alert, healthy
    }

    func health(at date: Date) -> Health {
        if isOffline { return .offline }
        guard let observedAt else { return .unknown }
        if date >= observedAt.addingTimeInterval(freshnessWindow ?? Self.freshFor) { return .stale }
        return alertCount > 0 ? .alert : .healthy
    }
}

enum WidgetCache {
    static let kind = "RangerHealth"

    private static func query() throws -> [String: Any] {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "RangerSummaryGroup") as? String,
              !group.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccessGroup as String: group,
                kSecAttrService as String: "com.paul.ranger.widget",
                kSecAttrAccount as String: "summary"]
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
