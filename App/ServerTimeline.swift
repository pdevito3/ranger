import Foundation

enum TimelineRange: String, Codable, CaseIterable, Sendable {
    case day = "24h", week = "7d"

    var seconds: TimeInterval { self == .day ? 86_400 : 7 * 86_400 }
    var step: TimeInterval { self == .day ? 300 : 1_800 }
}

struct ServerTimeline: Codable, Equatable, Sendable {
    struct Use: Codable, Equatable, Sendable {
        let average: [Double?]
        let peak: [Double?]
    }

    struct Container: Codable, Equatable, Sendable {
        let name: String
        let percentOfOneCore: Use
        let megabytes: Use

        private enum CodingKeys: String, CodingKey {
            case name, percentOfOneCore = "cpu", megabytes = "memory"
        }
    }

    let now: TimeInterval
    let step: TimeInterval
    let times: [TimeInterval]
    let server: [String: Use]
    let containers: [Container]
    let problem: String?
}

extension ServerTimeline {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        now = try values.decode(TimeInterval.self, forKey: .now)
        step = try values.decode(TimeInterval.self, forKey: .step)
        times = try values.decode([TimeInterval].self, forKey: .times)
        server = try values.decode([String: Use].self, forKey: .server)
        containers = try values.decode([Container].self, forKey: .containers)
        problem = try values.decodeIfPresent(String.self, forKey: .problem)
        let uses = Array(server.values) + containers.flatMap { [$0.percentOfOneCore, $0.megabytes] }
        guard step > 0, zip(times, times.dropFirst()).allSatisfy(<), uses.allSatisfy({ $0.average.count == times.count && $0.peak.count == times.count }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "The lists do not fit the times."))
        }
    }

    func hasContainers(at index: Int) -> Bool { containers.contains { $0.percentOfOneCore.average[index] != nil || $0.megabytes.average[index] != nil } }

    var hasContainers: Bool { times.indices.contains(where: hasContainers) }

    func continued(by newer: ServerTimeline, keeping seconds: TimeInterval) -> ServerTimeline {
        let end = min(newer.times.first ?? .infinity, newer.now), start = newer.now - seconds
        let kept = times.indices.filter { times[$0] > start && times[$0] < end }
        let unknownBefore = [Double?](repeating: nil, count: kept.count), unknownAfter = [Double?](repeating: nil, count: newer.times.count)
        let stoppedBefore = kept.map { hasContainers(at: $0) ? 0.0 : nil }, stoppedAfter = newer.times.indices.map { newer.hasContainers(at: $0) ? 0.0 : nil }
        func join(_ old: Use?, _ new: Use?, before: [Double?], after: [Double?]) -> Use {
            Use(average: (old.map { use in kept.map { use.average[$0] } } ?? before) + (new?.average ?? after),
                peak: (old.map { use in kept.map { use.peak[$0] } } ?? before) + (new?.peak ?? after))
        }
        let old = Dictionary(containers.map { ($0.name, $0) }) { first, _ in first }, new = Dictionary(newer.containers.map { ($0.name, $0) }) { first, _ in first }
        let joined = Set(old.keys).union(new.keys).sorted().map { name in
            Container(name: name, percentOfOneCore: join(old[name]?.percentOfOneCore, new[name]?.percentOfOneCore, before: stoppedBefore, after: stoppedAfter),
                      megabytes: join(old[name]?.megabytes, new[name]?.megabytes, before: stoppedBefore, after: stoppedAfter))
        }
        return ServerTimeline(
            now: newer.now, step: newer.step, times: kept.map { times[$0] } + newer.times,
            server: Dictionary(uniqueKeysWithValues: Set(server.keys).union(newer.server.keys).map {
                ($0, join(server[$0], newer.server[$0], before: unknownBefore, after: unknownAfter))
            }),
            containers: joined.filter { ($0.percentOfOneCore.peak + $0.megabytes.peak).contains { $0 ?? 0 > 0 } }, problem: newer.problem)
    }
}

struct SavedTimeline: Codable, Equatable, Sendable {
    let range: TimelineRange
    let answer: ServerTimeline
    let clockDifference: TimeInterval

    init(_ answer: ServerTimeline, of range: TimelineRange, after saved: SavedTimeline?, at now: TimeInterval) {
        self.range = range
        self.answer = saved?.answer.continued(by: answer, keeping: range.seconds) ?? answer
        clockDifference = now - answer.now
    }

    func start(at index: Int) -> TimeInterval { answer.times[index] + clockDifference }
    func end(at index: Int) -> TimeInterval { min(answer.times[index] + answer.step, answer.now) + clockDifference }

    func isDue(at now: TimeInterval) -> Bool {
        let isComplete = answer.problem == nil && answer.hasContainers
        return !(0..<(isComplete ? range.step : TimelineRange.day.step)).contains(now - answer.now - clockDifference)
    }

    static func requestForNewSteps(for range: TimelineRange, after saved: SavedTimeline?, at now: TimeInterval) -> AlertSender.TimelineRequest {
        let age = saved.flatMap { saved in saved.answer.times.last.map { now - saved.clockDifference - $0 } } ?? .infinity
        let seconds = (0...range.seconds).contains(age) ? min(max(age.rounded(.up), range.step), range.seconds) : range.seconds
        return AlertSender.TimelineRequest(seconds: Int(seconds), step: Int(range.step))
    }

    static func file(of host: Host, _ range: TimelineRange) -> URL {
        URL.cachesDirectory.appending(path: "Timelines/\(host.credentialKey.uuidString)-\(range.rawValue).json")
    }

    static func read(from file: URL) -> SavedTimeline? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    static func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }
}
