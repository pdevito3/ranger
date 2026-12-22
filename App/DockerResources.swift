import Foundation

protocol DockerResource: Identifiable, Equatable, Sendable {
    var containerCount: Int { get }
    var searchTerms: [String] { get }
}

enum UsageFilter: String, CaseIterable, Sendable {
    case all = "All", inUse = "In use", unused = "Unused"

    func includes(_ resource: some DockerResource) -> Bool {
        switch self {
        case .all: true
        case .inUse: resource.containerCount > 0
        case .unused: resource.containerCount == 0
        }
    }
}

extension Array where Element: DockerResource {
    func count(_ filter: UsageFilter) -> Int { count(where: filter.includes) }

    func matching(_ filter: UsageFilter = .all, query: String) -> Self {
        let text = query.trimmingCharacters(in: .whitespaces)
        return self.filter { resource in
            filter.includes(resource) && (text.isEmpty || resource.searchTerms.contains { $0.localizedCaseInsensitiveContains(text) })
        }
    }
}

struct DockerImage: DockerResource {
    struct Reference: Hashable, Sendable {
        let repository: String
        let tag: String
    }

    static let untagged = "<none>"

    let id: String
    let references: [Reference]
    let bytes: Double?
    let age: String?
    let containerCount: Int

    var shortID: String { String(id.replacing(#/^sha256:/#, with: "").prefix(12)) }
    var searchTerms: [String] { references.map { $0.repository + ":" + $0.tag } + [id] }

    static let script = listingScript(
        // Docker 29 lists untagged images only on request.
        resources: """
        docker_within 5 image ls --no-trunc --format '{{json .}}' && \
        docker_within 5 image ls --no-trunc --filter dangling=true --format '{{json .}}'
        """,
        uses: "{{.Image}}")

    static func list(from output: String) throws -> [DockerImage] {
        struct Row: Decodable { let ID, Repository, Tag, Size, CreatedSince: String }
        let listing = try DockerListing<Row>(output, of: "images")
        var order: [String] = []
        let rows = Dictionary(grouping: listing.rows) { row in
            if !order.contains(row.ID) { order.append(row.ID) }
            return row.ID
        }
        let images = order.compactMap { id in
            rows[id].map { rows in
                var references: [Reference] = []
                for row in rows {
                    let reference = Reference(repository: row.Repository, tag: row.Tag)
                    if !references.contains(reference) { references.append(reference) }
                }
                return DockerImage(id: id, references: references, bytes: SSHProbe.bytes(rows[0].Size),
                                   age: rows[0].CreatedSince == "N/A" ? nil : rows[0].CreatedSince,
                                   containerCount: listing.containerCount(using: [id]))
            }
        }
        return images.enumerated().sorted { first, second in
            let names = (first.element.references[0].repository, second.element.references[0].repository)
            if (names.0 == untagged) != (names.1 == untagged) { return names.1 == untagged }
            let comparison = names.0.localizedStandardCompare(names.1)
            return comparison == .orderedSame ? first.offset < second.offset : comparison == .orderedAscending
        }
        .map(\.element)
    }
}

extension [DockerImage] {
    var totalBytes: Double? {
        let known = compactMap(\.bytes)
        return known.count == count ? known.reduce(0, +) : nil
    }
}

struct DockerVolume: DockerResource {
    let name: String
    let driver: String
    let containerCount: Int

    var id: String { name }
    var searchTerms: [String] { [name, driver] }

    static let script = listingScript(
        resources: #"docker_within 5 volume ls --format '{"Name":{{json .Name}},"Driver":{{json .Driver}}}'"#,
        uses: #"{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}"#)

    static func list(from output: String) throws -> [DockerVolume] {
        struct Row: Decodable { let Name, Driver: String }
        let listing = try DockerListing<Row>(output, of: "volumes")
        return listing.rows
            .map { DockerVolume(name: $0.Name, driver: $0.Driver, containerCount: listing.containerCount(using: [$0.Name])) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct DockerNetwork: DockerResource {
    let id: String
    let name: String
    let driver: String
    let subnets: [String]
    let containerCount: Int

    var isBuiltIn: Bool { ["bridge", "host", "none"].contains(name) }
    var searchTerms: [String] { [name, driver] + subnets }

    static let script = listingScript(
        resources: """
        networks=$(docker_within 5 network ls -q --no-trunc) && [ -n "$networks" ] && \
        docker_within 5 network inspect --format \
        '{"ID":{{json .ID}},"Name":{{json .Name}},"Driver":{{json .Driver}},"Subnets":{{json .IPAM.Config}}}' $networks
        """,
        // A container that never started has no network ID, and a restarted Docker gives `bridge` a new one.
        uses: "{{range $name, $endpoint := .NetworkSettings.Networks}}{{$endpoint.NetworkID}} {{$name}} {{end}}")

    static func list(from output: String) throws -> [DockerNetwork] {
        struct Row: Decodable {
            struct Subnet: Decodable { let Subnet: String? }
            let ID, Name, Driver: String
            let Subnets: [Subnet]?
        }
        let listing = try DockerListing<Row>(output, of: "networks")
        return listing.rows
            .map { row in
                DockerNetwork(id: row.ID, name: row.Name, driver: row.Driver,
                              subnets: (row.Subnets ?? []).compactMap(\.Subnet).filter { !$0.isEmpty },
                              containerCount: listing.containerCount(using: [row.ID, row.Name]))
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension [DockerNetwork] {
    var endpointCount: Int { map(\.containerCount).reduce(0, +) }
    var emptyCount: Int { count { !$0.isBuiltIn && $0.containerCount == 0 } }
}

/// Docker's own usage counts skip stopped containers or are not available, so each listing also asks
/// every container, in any state, which resources it uses.
private struct DockerListing<Row: Decodable> {
    let rows: [Row]
    private let containers: [Set<String>]

    init(_ output: String, of kind: String) throws {
        let lines = output.split(separator: "\n")
        guard lines.contains("docker=ok") else {
            throw RangerError("Docker is unavailable or this SSH account cannot list \(kind).")
        }
        do {
            rows = try lines.filter { $0.first == "{" }.map { try JSONDecoder().decode(Row.self, from: Data($0.utf8)) }
        } catch {
            throw RangerError("Ranger could not read the \(kind) that Docker listed.")
        }
        containers = lines.filter { $0.hasPrefix("uses=") }.map { Set($0.dropFirst(5).split(separator: " ").map(String.init)) }
    }

    func containerCount(using names: Set<String>) -> Int {
        containers.count { !$0.isDisjoint(with: names) }
    }
}

/// A container that disappears between the two commands makes `inspect` fail, so the listing starts again.
private func listingScript(resources: String, uses: String) -> String {
    """
    # ranger-docker-list-v1
    \(SSHProbe.shell)
    resources() {
        \(resources)
    }
    listing() {
        resources || return 1
        ids=$(docker_within 5 ps -aq --no-trunc) || return 1
        [ -z "$ids" ] || docker_within 5 container inspect --format 'uses=\(uses)' $ids
    }
    for attempt in 1 2 3; do
        output=$(listing 2>/dev/null) || continue
        printf '%s\\ndocker=ok\\n' "$output"
        exit 0
    done
    echo docker=unavailable
    """
}
