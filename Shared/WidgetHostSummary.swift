import Foundation

struct WidgetEndpoint: Codable, Equatable {
    let url: URL
    let token: String
}

struct WidgetHostSummary: Codable, Equatable {
    let name: String
    let observedAt: Date?
    private(set) var isOffline: Bool
    let temperatureCelsius: Double?
    let alertCount: Int
    var endpoint: WidgetEndpoint? = nil
    var freshnessWindow: TimeInterval? = nil
    var id: UUID? = nil
    var osID: String? = nil
    var cpuPercent: Double? = nil
    var memoryPercent: Double? = nil
    var diskPercent: Double? = nil
    var cores: Int? = nil
    var memoryBytes: Double? = nil
    var diskBytes: Double? = nil
    var uptimeSeconds: Double? = nil
    var load: Double? = nil
    var network: Throughput? = nil
    var diskIO: Throughput? = nil

    static let freshFor: TimeInterval = 5 * 60

    enum Health {
        case unknown, stale, offline, alert, healthy
    }

    private var staleAt: Date? { observedAt?.addingTimeInterval(freshnessWindow ?? Self.freshFor) }

    func health(at date: Date) -> Health {
        if isOffline { return .offline }
        guard let staleAt else { return .unknown }
        if date >= staleAt { return .stale }
        return alertCount > 0 ? .alert : .healthy
    }

    func displayChanges(after now: Date, calendar: Calendar = .current) -> [Date] {
        let dayEnds = observedAt.flatMap { calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0)) }
        return Set([isOffline ? nil : staleAt, dayEnds].compactMap(\.self)).filter { $0 > now }.sorted()
    }

    func offline(lastRead sample: CollectorSummary? = nil) -> WidgetHostSummary {
        var summary = self
        if let sample, observedAt.map({ $0.timeIntervalSince1970 < sample.timestamp }) ?? true {
            summary = replacingReading(with: sample)
        }
        summary.isOffline = true
        return summary
    }

    func replacingReading(with sample: CollectorSummary) -> WidgetHostSummary {
        WidgetHostSummary(name: name, observedAt: Date(timeIntervalSince1970: sample.timestamp), isOffline: false,
                          temperatureCelsius: sample.temperature, alertCount: sample.alertCount, endpoint: endpoint,
                          freshnessWindow: sample.freshFor, id: id, osID: osID, memoryPercent: sample.memoryPercent,
                          diskPercent: sample.diskPercent, load: sample.load)
    }
}

struct CollectorSummary: Codable {
    let timestamp: Double
    let temperature: Double?
    let alertCount: Int
    let freshFor: Double?
    let memoryPercent: Double?
    let diskPercent: Double?
    let load: Double?
}

enum WidgetContent: Equatable {
    case waiting, removed
    case server(WidgetHostSummary)

    init(cache: Result<[WidgetHostSummary], Error>, choice: UUID?) {
        guard case .success(let published) = cache else {
            self = .waiting
            return
        }
        if let choice {
            self = published.first { $0.id == choice }.map(Self.server) ?? .removed
        } else {
            self = published.first.map(Self.server) ?? .waiting
        }
    }
}
