import Foundation

struct LoadTimeline: Equatable, Sendable {
    struct Use: Equatable, Sendable {
        let average: Double
        let peak: Double
    }

    struct ContainerUse: Equatable, Sendable {
        let name: String
        let use: Use
    }

    struct Step: Equatable, Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let serverPercent: Use?
        let containers: [ContainerUse]
    }

    struct Band: Equatable, Sendable {
        let time: TimeInterval
        let bottom: Double
        let top: Double
    }

    struct Layer: Equatable, Sendable {
        let color: ContainerColors.Choice
        let unbrokenParts: [[Band]]
    }

    let resource: LoadResource
    let capacity: Double
    let start: TimeInterval
    let end: TimeInterval
    let steps: [Step]

    var hasContainers: Bool { steps.contains { $0.containers.contains { $0.use.peak > 0 } } }

    init?(of resource: LoadResource, in saved: SavedTimeline, on system: SystemInfo, until end: TimeInterval) {
        guard let capacity = system.capacity(of: resource) else { return nil }
        let start = end - saved.range.seconds, answer = saved.answer
        let server = answer.server[resource.storedName]
        self.resource = resource
        self.capacity = capacity
        self.start = start
        self.end = end
        steps = answer.times.indices.compactMap { index in
            let from = max(saved.start(at: index), start), to = min(saved.end(at: index), end)
            guard from < to else { return nil }
            return Step(start: from, end: to, serverPercent: server.flatMap { Use($0, at: index) }, containers: answer.containers.compactMap { container in
                guard [container.percentOfOneCore.peak[index], container.megabytes.peak[index]].contains(where: { $0 ?? 0 > 0 }) else { return nil }
                return Use(container.use(of: resource), at: index, scale: resource.amountPerStoredUnit).map { ContainerUse(name: container.name, use: $0) }
            })
        }
    }

    func step(at time: TimeInterval) -> Step? { steps.first { $0.start <= time && time < $0.end } }

    func timeForVoiceOver(movedBy moves: Int, from time: TimeInterval?) -> TimeInterval? {
        let time = (time ?? end) + Double(moves) * (end - start) / 24
        return time < end ? max(time, start) : nil
    }

    func load(at time: TimeInterval, containers: [ManagedContainer]) -> ServerLoad { load(in: step(at: time), containers: containers) }

    private func load(in step: Step?, containers: [ManagedContainer] = []) -> ServerLoad {
        let items = (step?.containers ?? []).map { container in
            ServerLoad.Item(name: container.name, use: resourceUse(container.use.average), peak: resourceUse(container.use.peak),
                            currentContainer: containers.first { $0.name == container.name })
        }
        return ServerLoad(of: resource, percent: step?.serverPercent?.average, peakPercent: step?.serverPercent?.peak, capacity: capacity, items: items)
    }

    var greatestUseOfEachContainer: ServerLoad {
        var uses: [String: Double] = [:]
        for step in steps { for container in step.containers { uses[container.name] = max(uses[container.name] ?? 0, container.use.average) } }
        return ServerLoad(of: resource, percent: nil, capacity: capacity,
                          items: uses.map { ServerLoad.Item(name: $0, use: resourceUse($1), currentContainer: nil) })
    }

    var highestTick: Double {
        let highest = steps.map { $0.serverPercent?.peak ?? load(in: $0).containers.percent }.max() ?? 100
        return [0.1, 0.2, 0.5].first { $0 * 100 >= highest } ?? 1
    }

    func layers(_ colors: ContainerColors) -> [Layer] {
        let parts = parts { !$0.containers.isEmpty }
        let fractions = parts.map { part in
            part.map { step in
                let shares = step.containers.map { (color: colors.choice(for: $0.name), percent: resourceUse($0.use.average).percent) }
                return Dictionary(ServerLoad.bar(of: shares, serverPercent: step.serverPercent?.average).map { ($0.color, $0.fractionOfServer) }, uniquingKeysWith: +)
            }
        }
        var bottoms = parts.map { $0.map { _ in 0.0 } }
        return ContainerColors.Choice.fromBottom.map { color in
            Layer(color: color, unbrokenParts: parts.indices.map { part in
                Self.reachingTheEdges(parts[part].indices.map { index in
                    let bottom = bottoms[part][index], top = min(bottom + (fractions[part][index][color] ?? 0), 1)
                    bottoms[part][index] = top
                    return (parts[part][index], bottom, top)
                })
            })
        }
    }

    var peaks: [[Band]] {
        parts { $0.serverPercent != nil }.map { part in Self.reachingTheEdges(part.map { ($0, 0, min(($0.serverPercent?.peak ?? 0) / 100, 1)) }) }
    }

    private func parts(where isKnown: (Step) -> Bool) -> [[Step]] {
        var parts: [[Step]] = [], previous: Step?
        for step in steps {
            defer { previous = step }
            guard isKnown(step) else { continue }
            if let previous, isKnown(previous), step.start - previous.end < 1 { parts[parts.count - 1].append(step) } else { parts.append([step]) }
        }
        return parts
    }

    private static func reachingTheEdges(_ values: [(step: Step, bottom: Double, top: Double)]) -> [Band] {
        guard let first = values.first, let last = values.last else { return [] }
        return [Band(time: first.step.start, bottom: first.bottom, top: first.top)]
            + values.map { Band(time: ($0.step.start + $0.step.end) / 2, bottom: $0.bottom, top: $0.top) }
            + [Band(time: last.step.end, bottom: last.bottom, top: last.top)]
    }

    private func resourceUse(_ amount: Double) -> ResourceUse { ResourceUse(resource: resource, amount: amount, capacity: capacity) }
}

extension ServerTimeline.Container {
    func use(of resource: LoadResource) -> ServerTimeline.Use { resource == .cpu ? percentOfOneCore : megabytes }
}

private extension LoadTimeline.Use {
    init?(_ stored: ServerTimeline.Use, at index: Int, scale: Double = 1) {
        guard let average = stored.average[index] else { return nil }
        self.init(average: average * scale, peak: (stored.peak[index] ?? average) * scale)
    }
}

private extension LoadResource {
    var storedName: String { self == .cpu ? "cpuPercent" : "memoryPercent" }
    var amountPerStoredUnit: Double { self == .cpu ? 0.01 : 1e6 }
}
