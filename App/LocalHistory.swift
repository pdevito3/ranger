import Foundation

struct LocalHistory: Codable {
    private(set) var snapshot: Snapshot?
    private(set) var lastError: String?
    private var hotSince: TimeInterval?

    private var highMemorySince: TimeInterval?

    private static func sustained(_ active: Bool, since: inout TimeInterval?, previous: TimeInterval?, now: TimeInterval) -> Bool {
        guard active else { since = nil; return false }
        let interval = now - (previous ?? now)
        if since == nil || interval <= 0 || interval > 120 { since = now }
        return now - (since ?? now) >= 300
    }

    mutating func observe(_ measurement: Reading, containers: [ManagedContainer], containersError: String?,
                          controlsEnabled: Bool, at now: TimeInterval) {
        let reading = Reading(timestamp: now, temperature: measurement.temperature, memoryPercent: measurement.memoryPercent,
                              diskPercent: measurement.diskPercent, load: measurement.load, freshFor: nil)
        let previous = snapshot?.sample.timestamp
        var history = recentReadings(at: now)
        if let last = history.last, floor(last.timestamp / 60) == floor(now / 60) { history.removeLast() }
        history.append(reading)

        var alerts: [String] = []
        if Self.sustained(reading.temperature.map { $0 >= 80 } == true, since: &hotSince, previous: previous, now: now) {
            alerts.append("Temperature at or above 80°C for 5 minutes")
        }
        if reading.temperature == nil { alerts.append("Temperature sensor unavailable") }
        if Self.sustained(reading.memoryPercent.map { $0 >= 90 } == true, since: &highMemorySince, previous: previous, now: now) {
            alerts.append("Memory usage at or above 90% for 5 minutes")
        }
        if containersError == nil { alerts.append(contentsOf: containers.compactMap(\.alert).sorted()) }
        if let disk = reading.diskPercent {
            if disk >= 90 { alerts.append("Disk usage at or above 90%") }
        } else {
            alerts.append("Disk usage unavailable")
        }
        lastError = nil
        snapshot = Snapshot(sample: reading, history: history, alerts: alerts, containers: containers,
                            controlsEnabled: controlsEnabled, containersError: containersError)
    }

    mutating func failed(_ message: String, at now: TimeInterval) {
        hotSince = nil
        highMemorySince = nil
        lastError = message
        prune(at: now)
    }

    private func recentReadings(at now: TimeInterval) -> [Reading] {
        snapshot?.history.filter { $0.timestamp > now - 86_400 && $0.timestamp <= now } ?? []
    }

    private mutating func prune(at now: TimeInterval) {
        guard let latest = snapshot else { return }
        snapshot = Snapshot(sample: latest.sample, history: recentReadings(at: now), alerts: latest.alerts,
                            containers: latest.containers, controlsEnabled: latest.controlsEnabled,
                            containersError: latest.containersError)
    }

    static func read(from file: URL, at now: TimeInterval) throws -> Self {
        do {
            var history = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            history.prune(at: now)
            return history
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self()
        }
    }

    func write(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
