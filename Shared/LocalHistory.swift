import Foundation

struct LocalHistory: Codable {
    static let maximumGap: TimeInterval = 120
    static let heatAlert = "Temperature at or above 80°C for 5 minutes"
    static let diskAlert = "Disk usage at or above 90%"
    static let senderAlert = "The alert sender does not run on this server"

    private(set) var snapshot: Snapshot?
    private(set) var lastError: String?
    private var hotSince: TimeInterval?

    private var highMemorySince: TimeInterval?

    private static func sustained(_ active: Bool, since: inout TimeInterval?, previous: TimeInterval?, now: TimeInterval) -> Bool {
        guard active else { since = nil; return false }
        let interval = now - (previous ?? now)
        if since == nil || interval <= 0 || interval > maximumGap { since = now }
        return now - (since ?? now) >= 300
    }

    mutating func observe(_ measurement: Reading, system: SystemInfo? = nil, containers: [ManagedContainer],
                          containersError: String?, controlsEnabled: Bool, expectsAlertSender: Bool = false, at now: TimeInterval) {
        let reading = measurement.recorded(at: now)
        let previous = snapshot?.sample.timestamp
        var history = recentReadings(at: now)
        if let last = history.last, floor(last.timestamp / 60) == floor(now / 60) { history.removeLast() }
        history.append(reading)

        var alerts: [String] = []
        if Self.sustained(reading.temperature.map { $0 >= 80 } == true, since: &hotSince, previous: previous, now: now) {
            alerts.append(Self.heatAlert)
        }
        if reading.temperature == nil { alerts.append("Temperature sensor unavailable") }
        if Self.sustained(reading.memoryPercent.map { $0 >= 90 } == true, since: &highMemorySince, previous: previous, now: now) {
            alerts.append("Memory usage at or above 90% for 5 minutes")
        }
        if containersError == nil { alerts.append(contentsOf: containers.compactMap(\.alert).sorted()) }
        if expectsAlertSender, containersError == nil, containers.runningAlertSender == nil { alerts.append(Self.senderAlert) }
        if let disk = reading.diskPercent {
            if disk >= 90 { alerts.append(Self.diskAlert) }
            else if let root = reading.rootDiskPercent, root >= 90 { alerts.append("System disk usage at or above 90%") }
        } else {
            alerts.append("Disk usage unavailable")
        }
        lastError = nil
        snapshot = Snapshot(sample: reading, history: history, alerts: alerts, containers: containers,
                            controlsEnabled: controlsEnabled, containersError: containersError, system: system)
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
        snapshot = snapshot?.replacingHistory(recentReadings(at: now))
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
