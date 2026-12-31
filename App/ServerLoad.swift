import Foundation

enum LoadResource: String, CaseIterable, Sendable {
    case cpu = "CPU", memory = "Memory"
}

struct ResourceUse: Equatable, Sendable {
    let resource: LoadResource
    let amount: Double
    let capacity: Double

    var percent: Double { min(100 * amount / capacity, 100) }
    var shareText: String { ReadingText.share(percent) }

    var amountText: String {
        switch resource {
        case .cpu: ReadingText.usedCores(amount)
        case .memory: ReadingText.size(amount)
        }
    }

    var capacityText: String {
        switch resource {
        case .cpu: ReadingText.cores(Int(capacity)).lowercased()
        case .memory: ReadingText.size(capacity)
        }
    }

    fileprivate var shownPercent: Double { percent > 0 && percent < 1 ? 0.5 : percent.rounded(.toNearestOrEven) }

    fileprivate var amountForOrder: Double {
        switch resource {
        case .cpu: amount > 0 && amount <= 0.05 ? 0.5 : (amount * 10).rounded(.toNearestOrEven)
        case .memory: amount
        }
    }
}

extension SystemInfo {
    func use(of resource: LoadResource, by container: ManagedContainer) -> ResourceUse? {
        // Docker counts 100% for each core.
        let amount = switch resource {
        case .cpu: container.cpuPercent.map { $0 / 100 }
        case .memory: container.memoryBytes
        }
        guard let amount, let capacity = capacity(of: resource) else { return nil }
        return ResourceUse(resource: resource, amount: amount, capacity: capacity)
    }

    func capacity(of resource: LoadResource) -> Double? {
        let capacity = switch resource {
        case .cpu: cores.map(Double.init)
        case .memory: memoryBytes
        }
        return capacity.flatMap { $0 > 0 ? $0 : nil }
    }
}

struct ServerLoad: Equatable, Sendable {
    struct Item: Identifiable, Equatable, Sendable {
        let name: String
        let use: ResourceUse
        private(set) var peak: ResourceUse? = nil
        let currentContainer: ManagedContainer?
        /// Docker gives a container a new ID when it is created again, but its name stays.
        var id: String { name }
        var notablePeak: ResourceUse? { peak.flatMap { ServerLoad.isNotable(peak: $0.percent, average: use.percent) ? $0 : nil } }
    }

    struct BarPart: Equatable, Sendable {
        let color: ContainerColors.Choice
        let fractionOfServer: Double
    }

    let percent: Double?
    let notablePeakPercent: Double?
    let items: [Item]
    let containers: ResourceUse
    let outside: ResourceUse?

    var resource: LoadResource { containers.resource }
    var greatest: Item? { items.max { $0.use.amount < $1.use.amount } }

    init?(of resource: LoadResource, in snapshot: Snapshot) {
        let items = (snapshot.inventory ?? []).compactMap { container in
            snapshot.system?.use(of: resource, by: container).map { Item(name: container.name, use: $0, currentContainer: container) }
        }
        guard let capacity = items.first?.use.capacity else { return nil }
        self.init(of: resource, percent: resource == .cpu ? snapshot.sample.cpuPercent : snapshot.sample.memoryPercent, capacity: capacity, items: items)
    }

    init(of resource: LoadResource, percent: Double?, peakPercent: Double? = nil, capacity: Double, items: [Item]) {
        let used = items.map(\.use.amount).reduce(0, +)
        self.percent = percent
        notablePeakPercent = peakPercent.flatMap { Self.isNotable(peak: $0, average: percent ?? 0) ? $0 : nil }
        self.items = items.sorted {
            if $0.use.shownPercent != $1.use.shownPercent { return $0.use.shownPercent > $1.use.shownPercent }
            if $0.use.amountForOrder != $1.use.amountForOrder { return $0.use.amountForOrder > $1.use.amountForOrder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        containers = ResourceUse(resource: resource, amount: used, capacity: capacity)
        outside = items.isEmpty ? nil : percent.map { ResourceUse(resource: resource, amount: max($0 / 100 * capacity - used, 0), capacity: capacity) }
    }

    private static func isNotable(peak: Double, average: Double) -> Bool { peak - average >= 5 }

    var spoken: String {
        let first = items.prefix(3).map { "\($0.name) \($0.use.shareText)" }
        return ([percent.map(ReadingText.percent) ?? (items.isEmpty ? "No reading" : "Unavailable")] + first).joined(separator: ", ")
    }

    func bar(_ colors: ContainerColors) -> [BarPart] {
        Self.bar(of: items.map { (color: colors.choice(for: $0.id), percent: $0.use.percent) }, serverPercent: percent)
    }

    static func bar(of shares: [(color: ContainerColors.Choice, percent: Double)], serverPercent: Double?) -> [BarPart] {
        let sum = shares.map(\.percent).reduce(0, +), end = min(serverPercent ?? 100, 100)
        let shrinkToServer = sum > end ? end / sum : 1
        let scale = shrinkToServer / 100
        let others = shares.filter { $0.color == .others }.map(\.percent).reduce(0, +)
        let outside = shares.isEmpty || serverPercent == nil ? 0 : max(end - sum, 0)
        return shares.filter { $0.color != .others }.map { BarPart(color: $0.color, fractionOfServer: $0.percent * scale) }
            + [BarPart(color: .others, fractionOfServer: others * scale), BarPart(color: .outside, fractionOfServer: outside / 100)]
    }
}

extension Snapshot {
    var loads: [ServerLoad] { LoadResource.allCases.compactMap { ServerLoad(of: $0, in: self) } }

    var containersNearMemoryLimit: [ManagedContainer] {
        (inventory ?? []).filter(\.isNearMemoryLimit).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct ContainerColors: Equatable, Sendable {
    enum Choice: Hashable, Sendable {
        case own(Int), others, outside

        static let fromBottom = [.outside, .others] + (0..<count).reversed().map(own)
    }

    private static let count = 5
    private static let placesWithOwnColor = 2
    private var owners = [String?](repeating: nil, count: count)

    func choice(for id: String) -> Choice { owners.firstIndex(of: id).map(Choice.own) ?? .others }

    mutating func update(for loads: [ServerLoad]) {
        var ranking: [String] = []
        for place in 0..<(loads.map(\.items.count).max() ?? 0) {
            for load in loads where place < load.items.count && !ranking.contains(load.items[place].id) {
                ranking.append(load.items[place].id)
            }
        }
        let firstPlaces = Set(loads.flatMap { $0.items.prefix(Self.placesWithOwnColor).map(\.id) })
        let mustHaveColor = Set(ranking.filter(firstPlaces.contains).prefix(Self.count))
        owners = owners.map { $0.flatMap { ranking.contains($0) ? $0 : nil } }
        for id in ranking where !owners.contains(id) {
            let lowestOwner = mustHaveColor.contains(id) ? ranking.last { owners.contains($0) && !mustHaveColor.contains($0) } : nil
            if let place = owners.firstIndex(of: nil) ?? lowestOwner.flatMap(owners.firstIndex) { owners[place] = id }
        }
    }
}
