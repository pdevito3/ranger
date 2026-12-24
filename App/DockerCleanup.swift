import Foundation

enum CleanupPart: String, CaseIterable, Sendable {
    case stoppedContainers = "stopped containers", danglingImages = "dangling images", unusedImages = "all unused images"
    case unusedNetworks = "unused networks", unusedVolumes = "unused volumes", buildCache = "build cache"

    static let selectedAtFirst: Set = [danglingImages, buildCache]

    fileprivate var shortName: String { String(rawValue.trimmingPrefix("all ").trimmingPrefix("unused ")) }

    fileprivate var command: String {
        switch self {
        case .stoppedContainers: "container prune"
        case .danglingImages: "image prune"
        case .unusedImages: "image prune --all"
        case .unusedNetworks: "network prune"
        // Since Docker 23, only `--all` includes named volumes. The help shows the flag only if the client and the server know it.
        case .unusedVolumes: "volume prune $(docker volume prune --help 2>/dev/null | grep -o -e --all | head -n 1)"
        case .buildCache: "builder prune"
        }
    }
}

extension [CleanupPart] {
    var list: String { map(\.rawValue).list }
}

private extension [String] {
    var list: String { formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) }
}

struct CleanupRequest: Equatable, Sendable {
    let parts: [CleanupPart]
    let host: Host

    init(_ selection: Set<CleanupPart>, host: Host) {
        parts = CleanupPart.allCases.filter(selection.contains)
        self.host = host
    }

    var consequences: String {
        var sentences = ["This removes \(parts.list) from \(host.name)."]
        let lost = parts.filter { [.stoppedContainers, .unusedVolumes].contains($0) }.map(\.shortName)
        if !lost.isEmpty { sentences.append("The data in the \(lost.list) will be lost.") }
        if parts.contains(.unusedImages) { sentences.append("To use an image again, you must download or build it again.") }
        if parts.contains(.stoppedContainers) {
            let images = parts.contains(.unusedImages) ? CleanupPart.unusedImages : .danglingImages
            let freed = parts.filter { [images, .unusedNetworks, .unusedVolumes].contains($0) }.map(\.shortName)
            if !freed.isEmpty {
                sentences.append("Docker removes the stopped containers first, so it also removes the \(freed.list) that only they used.")
            }
        } else if parts.contains(.unusedNetworks) {
            sentences.append("A stopped container cannot start again if its network is removed.")
        }
        return sentences.joined(separator: " ")
    }

    var script: String {
        """
        # ranger-docker-cleanup-v1
        \(SSHProbe.shell)
        \(DockerLock.exclusive.script)
        prune() {
            part=$1
            shift
            output=$(without_lock docker "$@" --force 2>&1)
            printf 'status=%s part=%s\\n' "$?" "$part"
            printf '%s\\n' "$output" | tail -n 5 | cut -c1-300
        }
        \(parts.map { "prune '\($0.rawValue)' \($0.command)" }.joined(separator: "\n"))
        exit 0
        """
    }
}

struct CleanupResult: Equatable, Sendable {
    let freedBytes: Double?
    let failures: [String]
    private let isTotalFailure: Bool

    init(_ output: String, of request: CleanupRequest) {
        var reports: [String: (succeeded: Bool, lines: [String])] = [:], current = ""
        for line in output.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            if let match = line.wholeMatch(of: #/status=(\d+) part=(.+)/#) {
                current = String(match.2)
                reports[current] = (match.1 == "0", [])
            } else {
                reports[current]?.lines.append(line)
            }
        }
        let failed = request.parts.filter { reports[$0.rawValue]?.succeeded != true }
        let reasons = failed.map { part in
            let lines = reports[part.rawValue]?.lines ?? []
            return (lines.first { $0.uppercased().hasPrefix("ERROR") } ?? lines.last ?? "no reason").withoutDaemonPrefix
        }
        failures = reasons.enumerated().filter { reasons.firstIndex(of: $1) == $0 }.map { _, reason in
            "Docker did not finish removing \(zip(failed, reasons).filter { $1 == reason }.map(\.0).list). Docker reported: \(reason)"
        }
        let freed = request.parts.filter { !failed.contains($0) }
            .compactMap { reports[$0.rawValue]?.lines.compactMap(Self.reclaimedBytes).last }
        freedBytes = freed.isEmpty ? nil : freed.reduce(0, +)
        isTotalFailure = failed == request.parts
    }

    var title: String {
        guard !isTotalFailure else { return "Cleanup failed" }
        guard let freedBytes else { return "Cleanup finished" }
        return freedBytes > 0 ? "Docker freed " + ReadingText.size(freedBytes) : "The selected parts held no space to free"
    }

    /// Docker prints `Total reclaimed space: 1.2GB`, and its Buildx plugin prints `Total:	1.2GB`.
    private static func reclaimedBytes(_ line: String) -> Double? {
        line.wholeMatch(of: #/Total(?: reclaimed space)?:\s*(\S+)/#).flatMap { SSHProbe.bytes($0.1) }
    }
}
