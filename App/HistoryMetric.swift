import Foundation

struct HistoryPoint: Equatable, Sendable {
    let timestamp: TimeInterval
    let value: Double
    private(set) var peak: Double? = nil
}

extension SavedTimeline {
    func segments(of line: HistoryMetric.Line, from start: TimeInterval, to end: TimeInterval) -> [[HistoryPoint]] {
        guard let use = answer.server[line.storedName] else { return [] }
        var segments: [[HistoryPoint]] = [], previousEnd: TimeInterval?
        for index in answer.times.indices {
            let from = self.start(at: index), to = self.end(at: index)
            guard let average = use.average[index], from >= start, to <= end else { continue }
            let point = HistoryPoint(timestamp: (from + to) / 2, value: average, peak: use.peak[index])
            if let previousEnd, from - previousEnd < 1 { segments[segments.count - 1].append(point) } else { segments.append([point]) }
            previousEnd = to
        }
        return segments
    }
}

extension [HistoryPoint] {
    /// Keeps the lowest and the highest value of each period, so that a short peak stays in the chart.
    func extremes(every period: TimeInterval) -> [HistoryPoint] {
        Dictionary(grouping: self) { floor($0.timestamp / period) }.values.flatMap { points in
            let low = points.min { $0.value < $1.value }, high = points.max { $0.value < $1.value }
            return [low, high == low ? nil : high].compactMap(\.self)
        }
        .sorted { $0.timestamp < $1.timestamp }
    }
}

extension [Reading] {
    func segments(maximumGap: TimeInterval, value: (Reading) -> Double?) -> [[HistoryPoint]] {
        var segments: [[HistoryPoint]] = []
        var segment: [HistoryPoint] = []
        for reading in sorted(by: { $0.timestamp < $1.timestamp }) {
            let point = value(reading).map { HistoryPoint(timestamp: reading.timestamp, value: $0) }
            let gap = segment.last.map { reading.timestamp - $0.timestamp > maximumGap } ?? false
            if gap || point == nil, !segment.isEmpty {
                segments.append(segment)
                segment = []
            }
            if let point { segment.append(point) }
        }
        if !segment.isEmpty { segments.append(segment) }
        return segments
    }
}

enum HistoryMetric: String, CaseIterable, Sendable {
    case cpu = "CPU", memory = "Memory", disk = "Disk", load = "Load"
    case temperature = "Temperature", network = "Network", io = "I/O"

    struct Line: Sendable {
        let name: String
        let storedName: String
        let value: @Sendable (Reading) -> Double?
    }

    var lines: [Line] {
        switch self {
        case .cpu: [Line(name: rawValue, storedName: "cpuPercent") { $0.cpuPercent }]
        case .memory: [Line(name: rawValue, storedName: "memoryPercent") { $0.memoryPercent }]
        case .disk: [Line(name: rawValue, storedName: "diskPercent") { $0.diskPercent }]
        case .load: [Line(name: rawValue, storedName: "load") { $0.load }]
        case .temperature: [Line(name: rawValue, storedName: "temperature") { $0.temperature }]
        case .network: [Line(name: "Received", storedName: "networkDown") { $0.network?.down }, Line(name: "Sent", storedName: "networkUp") { $0.network?.up }]
        case .io: [Line(name: "Read", storedName: "diskIODown") { $0.diskIO?.down }, Line(name: "Written", storedName: "diskIOUp") { $0.diskIO?.up }]
        }
    }

    func text(_ value: Double) -> String {
        switch self {
        case .cpu, .memory, .disk: value.formatted(.number.precision(.fractionLength(0...2))) + "%"
        case .load: ReadingText.load(value)
        case .temperature: ReadingText.temperature(value)
        case .network, .io: ReadingText.rate(value)
        }
    }

    /// A chart whose readings are all equal has no axis, so each chart covers at least this range.
    func smallestAxis(around values: [Double]) -> [Double] {
        switch self {
        case .cpu, .memory, .disk: [0, 1]
        case .load: [0, 0.1]
        case .temperature: values.min().flatMap { low in values.max().map { [low - 1, $0 + 1] } } ?? []
        case .network, .io: [0, 100]
        }
    }

    func latestText(_ reading: Reading) -> String {
        lines.map { line in
            let value = line.value(reading).map(latestText) ?? ReadingText.missing
            return lines.count == 1 ? value : line.name + " " + value
        }
        .joined(separator: " · ")
    }

    private func latestText(_ value: Double) -> String {
        switch self {
        case .cpu, .memory, .disk: ReadingText.usage(value)
        default: text(value)
        }
    }

    static func available(in history: [Reading]) -> [HistoryMetric] {
        allCases.filter { metric in
            history.contains { reading in metric.lines.contains { $0.value(reading) != nil } }
        }
    }
}
