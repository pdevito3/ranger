import Foundation

enum ContainerFilter: String, CaseIterable, Sendable {
    case all = "All", running = "Running", stopped = "Stopped"

    func includes(_ container: ManagedContainer) -> Bool {
        switch self {
        case .all: true
        case .running: container.isRunning
        case .stopped: !container.isRunning
        }
    }
}

extension [ManagedContainer] {
    func count(_ filter: ContainerFilter) -> Int { count(where: filter.includes) }

    /// Nil when Docker reported no usage at all, so an unknown total never reads as zero.
    var totalCPUPercent: Double? { total(\.cpuPercent) }
    var totalMemoryBytes: Double? { total(\.memoryBytes) }

    fileprivate var byName: Self {
        sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func total(_ value: (ManagedContainer) -> Double?) -> Double? {
        let known = compactMap(value)
        return known.isEmpty ? nil : known.reduce(0, +)
    }
}

struct ComposeProject: Identifiable, Equatable, Sendable {
    struct Service: Identifiable, Equatable, Sendable {
        let name: String
        let containers: [ManagedContainer]
        var id: String { name }
    }

    let name: String
    let containers: [ManagedContainer]

    var id: String { name }
    var runningCount: Int { containers.count(.running) }
    var severity: Severity { containers.map(\.severity).max() ?? .normal }

    var fileNames: String? {
        containers.lazy.compactMap(\.composeFile).first.map { paths in
            paths.split(separator: ",").map { $0.split(separator: "/").last.map(String.init) ?? String($0) }
                .joined(separator: ", ")
        }
    }

    var services: [Service] {
        Dictionary(grouping: containers) { $0.service ?? $0.name }
            .map { Service(name: $0.key, containers: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct ContainerInventory: Equatable, Sendable {
    let standalone: [ManagedContainer]
    let projects: [ComposeProject]

    init(_ containers: [ManagedContainer]) {
        standalone = containers.filter { $0.project == nil }.byName
        projects = Dictionary(grouping: containers.filter { $0.project != nil }) { $0.project ?? "" }
            .map { ComposeProject(name: $0.key, containers: $0.value.byName) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private init(standalone: [ManagedContainer], projects: [ComposeProject]) {
        self.standalone = standalone
        self.projects = projects
    }

    var isEmpty: Bool { standalone.isEmpty && projects.isEmpty }

    /// A project stays whole when one of its containers matches, so its running count keeps its meaning.
    func matching(_ filter: ContainerFilter, query: String) -> ContainerInventory {
        let text = query.trimmingCharacters(in: .whitespaces)
        func matches(_ container: ManagedContainer) -> Bool {
            filter.includes(container) && (text.isEmpty || [container.name, container.image, container.project, container.service]
                .contains { $0?.localizedCaseInsensitiveContains(text) == true })
        }
        return ContainerInventory(standalone: standalone.filter(matches),
                                  projects: projects.filter { $0.containers.contains(where: matches) })
    }
}
