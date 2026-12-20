import Foundation

struct Host: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let url: URL
}

struct Reading: Codable {
    let timestamp: Double
    let temperature: Double?
    let memoryPercent: Double?
    let diskPercent: Double?
    let load: Double?

    let freshFor: Double?
    var freshnessWindow: Double { freshFor ?? WidgetHostSummary.freshFor }
    var isStale: Bool { Date().timeIntervalSince1970 - timestamp >= freshnessWindow }
}

struct Snapshot: Codable {
    let sample: Reading
    let history: [Reading]
    let alerts: [String]
    let containers: [ManagedContainer]
    let controlsEnabled: Bool?
    let containersError: String?
}

struct ManagedContainer: Codable, Identifiable {
    let id: String
    let name: String
    let image: String
    let state: String
}

struct RangerError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
