import Foundation

struct DockerSystem: Equatable, Sendable {
    let engine: DockerEngine
    let diskUse: [DockerDiskUse]?
    let events: [DockerEvent]?

    init(_ output: String) throws {
        let lines = output.split(separator: "\n")
        func rows<Row: Decodable>(_ name: String) throws -> [Row] {
            try lines.filter { $0.hasPrefix(name + "={") }
                .map { try JSONDecoder().decode(Row.self, from: Data($0.dropFirst(name.count + 1).utf8)) }
        }
        let engines: [DockerEngine] = (try? rows("engine")) ?? []
        guard let engine = engines.first, !engine.version.isEmpty else {
            throw RangerError("Docker is unavailable or this SSH account cannot read it.")
        }
        self.engine = engine
        let usage: [DockerDiskUse.Row]? = lines.contains("disk=ok") ? try? rows("disk") : nil
        diskUse = usage.map { $0.compactMap(DockerDiskUse.init) }
        let recent: [DockerEvent.Row]? = lines.contains("events=ok") ? try? rows("event") : nil
        events = recent.map { $0.reversed().enumerated().map(DockerEvent.init) }
    }

    /// `docker info` can hold registry and proxy settings, and an event holds all labels of its container,
    /// so the script asks only for the fields that the app shows. The command lines of `exec_*` events can hold secrets.
    static let script = """
    # ranger-docker-system-v1
    \(SSHProbe.shell)
    engine=$(docker_within 10 info --format '{"ServerVersion":{{json .ServerVersion}},\
    "OperatingSystem":{{json .OperatingSystem}},"NCPU":{{json .NCPU}},"MemTotal":{{json .MemTotal}},"Images":{{json .Images}},\
    "KernelVersion":{{json .KernelVersion}},"Architecture":{{json .Architecture}},"Driver":{{json .Driver}},\
    "CgroupDriver":{{json .CgroupDriver}},"CgroupVersion":{{json .CgroupVersion}},"LoggingDriver":{{json .LoggingDriver}},\
    "DockerRootDir":{{json .DockerRootDir}}}' 2>/dev/null) || exit 0
    printf 'engine=%s\\n' "$engine"
    # Docker names a volume in the ID of its events.
    if events=$(docker_within 10 events --since 24h --until "$(date +%s)" --format 'event={"time":{{.Time}},"type":{{json .Type}},\
    "action":{{json .Action}},"name":{{with index .Actor.Attributes "name"}}{{json .}}{{else}}{{json $.Actor.ID}}{{end}}}' 2>/dev/null); then
        printf '%s\\n' "$events" | grep -v '"action":"exec_' | tail -n \(DockerEvent.limit)
        echo events=ok
    fi
    # Docker measures each volume, and that can take long.
    docker_within 45 system df --format 'disk={{json .}}' 2>/dev/null && echo disk=ok
    exit 0
    """
}

struct DockerEngine: Decodable, Equatable, Sendable {
    let version, os, kernel, architecture, storageDriver, cgroupDriver, cgroupVersion, loggingDriver, rootDirectory: String
    let cpus, images: Int
    let memoryBytes: Double

    private enum CodingKeys: String, CodingKey {
        case version = "ServerVersion", os = "OperatingSystem", kernel = "KernelVersion", architecture = "Architecture"
        case storageDriver = "Driver", cgroupDriver = "CgroupDriver", cgroupVersion = "CgroupVersion"
        case loggingDriver = "LoggingDriver", rootDirectory = "DockerRootDir", cpus = "NCPU", images = "Images", memoryBytes = "MemTotal"
    }
}

struct DockerDiskUse: Equatable, Sendable {
    enum Kind: String, Sendable {
        case images = "Images", containers = "Containers", volumes = "Local Volumes", buildCache = "Build Cache"
    }

    fileprivate struct Row: Decodable {
        let kind, TotalCount, Active, Size, Reclaimable: String

        private enum CodingKeys: String, CodingKey { case kind = "Type", TotalCount, Active, Size, Reclaimable }
    }

    let kind: Kind
    let count: Int
    let activeCount: Int
    let bytes: Double?
    let reclaimableBytes: Double?

    fileprivate init?(_ row: Row) {
        guard let kind = Kind(rawValue: row.kind), let count = Int(row.TotalCount), let activeCount = Int(row.Active) else { return nil }
        self.kind = kind
        self.count = count
        self.activeCount = activeCount
        bytes = SSHProbe.bytes(row.Size)
        reclaimableBytes = SSHProbe.bytes(row.Reclaimable.prefix { $0 != " " })
    }
}

extension [DockerDiskUse] {
    var totalBytes: Double? { sum(\.bytes) }
    var reclaimableBytes: Double? { sum(\.reclaimableBytes) }

    var reclaimableShare: Double {
        guard let totalBytes, let reclaimableBytes, totalBytes > 0 else { return 0 }
        return Swift.min(reclaimableBytes / totalBytes, 1)
    }

    private func sum(_ value: (DockerDiskUse) -> Double?) -> Double? {
        let known = compactMap(value)
        return known.count == count && !isEmpty ? known.reduce(0, +) : nil
    }
}

struct DockerEvent: Identifiable, Equatable, Sendable {
    static let limit = 50

    fileprivate struct Row: Decodable {
        let time: Double
        let type, action, name: String
    }

    let id: Int
    let date: Date
    let type: String
    let action: String
    let name: String

    fileprivate init(_ position: Int, _ row: Row) {
        id = position
        date = Date(timeIntervalSince1970: row.time)
        type = row.type
        action = row.action
        name = Self.shortened(row.name)
    }

    /// Images without a tag and anonymous volumes have an ID as their name.
    private static func shortened(_ name: String) -> String {
        let id = String(name.trimmingPrefix("sha256:"))
        return SSHProbe.isContainerID(id) ? String(id.prefix(12)) : name
    }
}

extension [DockerEvent] {
    func matching(_ query: String) -> Self {
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? self : filter { event in
            [event.type, event.action, event.name].contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }
}
