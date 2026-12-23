import Foundation

struct LiveReadings {
    static let window: TimeInterval = 120
    static let maximumGap: TimeInterval = 8
    private static let limit = 120
    private(set) var readings: [Reading] = []

    mutating func append(_ reading: Reading) {
        let start = reading.timestamp - Self.window
        readings = readings.filter { $0.timestamp >= start && $0.timestamp < reading.timestamp }.suffix(Self.limit - 1) + [reading]
    }
}

struct SaveSchedule {
    struct Status: Equatable {
        let error: String?
        let alerts: [String]
        let containersError: String?
        let containers: [String: String]

        init(error: String) {
            self.error = error
            alerts = []
            containersError = nil
            containers = [:]
        }

        init(_ snapshot: Snapshot) {
            error = nil
            alerts = snapshot.alerts
            containersError = snapshot.containersError
            containers = Dictionary(snapshot.containers.map { ($0.id, "\($0.runState) \($0.health?.rawValue ?? "")") }) { first, _ in first }
        }
    }

    private static let interval: TimeInterval = 60
    private var saved: (status: Status, time: TimeInterval)?

    mutating func isDue(_ status: Status, at now: TimeInterval) -> Bool {
        if let saved, saved.status == status, (0..<Self.interval).contains(now - saved.time) { return false }
        saved = (status, now)
        return true
    }
}

enum ReadingInterval {
    static let collector = Duration.seconds(60)

    static func retry(afterFailures count: Int) -> Duration {
        .seconds(min(60, 5 << min(max(count - 1, 0), 4)))
    }
}
