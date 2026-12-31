import Foundation
import Network

struct Host: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let url: URL
    var fingerprint: String? = nil
    var sshControlsEnabled: Bool? = nil
    var credentialID: UUID? = nil

    var isSSH: Bool { url.scheme == "ssh" }
    var credentialKey: UUID { credentialID ?? id }

    func hasSameEndpoint(as other: Host) -> Bool {
        url == other.url && fingerprint == other.fingerprint
    }

    static func ssh(id: UUID, name: String, address: String, username: String, port: Int,
                    fingerprint: String, controlsEnabled: Bool) throws -> Host {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { throw RangerError("Enter a server name.") }
        let url = try sshURL(address: address, username: username, port: port)
        let pin = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = String(pin.dropFirst(7))
        guard pin.hasPrefix("SHA256:"), digest.count == 43,
              let bytes = Data(base64Encoded: digest + "="), bytes.count == 32,
              bytes.base64EncodedString() == digest + "=" else {
            throw RangerError("Enter the full OpenSSH SHA256 host key fingerprint.")
        }
        return Host(id: id, name: label, url: url, fingerprint: pin, sshControlsEnabled: controlsEnabled)
    }

    static func sshURL(address: String, username: String, port: Int) throws -> URL {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !user.contains(where: { $0.isWhitespace || $0.isNewline }),
              !user.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw RangerError("Enter an SSH username.")
        }
        guard (1...65535).contains(port) else { throw RangerError("Enter an SSH port between 1 and 65535.") }
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var components = URLComponents()
        components.scheme = "ssh"
        if host.contains(":") {
            let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            guard IPv6Address(literal) != nil else { throw RangerError("Enter a valid IPv6 address.") }
            components.host = "[\(literal)]"
        } else {
            guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else {
                throw RangerError("Enter a hostname or IP address.")
            }
            components.host = host
        }
        components.user = user
        components.port = port
        guard let url = components.url, url.host?.isEmpty == false else { throw RangerError("Enter a hostname or IP address.") }
        return url
    }
}

struct Reading: Codable, Equatable, Sendable {
    private(set) var timestamp: Double
    let temperature: Double?
    let memoryPercent: Double?
    let diskPercent: Double?
    let load: Double?
    private(set) var freshFor: Double?
    private(set) var cpuPercent: Double? = nil
    private(set) var network: Throughput? = nil
    private(set) var diskIO: Throughput? = nil
    private(set) var rootDiskPercent: Double? = nil

    var freshnessWindow: Double { freshFor ?? WidgetHostSummary.freshFor }
    var isStale: Bool { Date().timeIntervalSince1970 - timestamp >= freshnessWindow }

    func recorded(at now: TimeInterval) -> Reading {
        var reading = self
        reading.timestamp = now
        reading.freshFor = nil
        return reading
    }
}

struct SystemInfo: Codable, Equatable, Sendable {
    private(set) var osID: String? = nil
    private(set) var osName: String? = nil
    private(set) var cores: Int? = nil
    private(set) var memoryBytes: Double? = nil
    private(set) var diskBytes: Double? = nil
    private(set) var uptimeSeconds: Double? = nil
    private(set) var dockerVersion: String? = nil
    private(set) var imageCount: Int? = nil

    var shortName: String? {
        osName?.replacing(" GNU/Linux", with: "").replacing(" LTS", with: "").replacing(#/ \(.*\)$/#, with: "")
    }
}

struct Snapshot: Codable, Sendable {
    let sample: Reading
    private(set) var history: [Reading]
    let alerts: [String]
    let containers: [ManagedContainer]
    let controlsEnabled: Bool?
    let containersError: String?
    private(set) var system: SystemInfo? = nil

    var inventory: [ManagedContainer]? { containersError == nil ? containers : nil }

    func replacingHistory(_ readings: [Reading]) -> Snapshot {
        var snapshot = self
        snapshot.history = readings
        return snapshot
    }
}

struct AlertDelivery {
    let retained: [String]
    let pending: [String]

    init(previous: [String], active: [String], inventoryKnown: Bool) {
        retained = previous.filter { active.contains($0) || (!inventoryKnown && $0.hasPrefix(ManagedContainer.alertPrefix)) }
        pending = active.filter { !previous.contains($0) }
    }
}

struct PublishedPort: Codable, Hashable, Sendable {
    let host: String
    let container: String
    let transport: String

    var label: String { "\(host):\(container)" + (transport == "tcp" ? "" : "/" + transport) }
}

enum ContainerAction: String, Sendable {
    case start, stop, restart
}

struct ManagedContainer: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let image: String
    let state: String
    private(set) var status: String? = nil
    private(set) var ports: [PublishedPort]? = nil
    private(set) var project: String? = nil
    private(set) var service: String? = nil
    private(set) var composeFile: String? = nil
    private(set) var composeDirectory: String? = nil
    private(set) var composeEnvironmentFile: String? = nil
    private(set) var isOneOff: Bool? = nil
    private(set) var cpuPercent: Double? = nil
    private(set) var memoryBytes: Double? = nil
    private(set) var memoryLimitBytes: Double? = nil
    private(set) var isAlertSender: Bool? = nil

    static let alertPrefix = "Docker: "

    enum RunState: String, Sendable {
        case created, running, paused, restarting, removing, exited, dead, unknown
    }

    enum Health: String, Sendable {
        case healthy, unhealthy, starting
    }

    var runState: RunState { RunState(rawValue: state.lowercased()) ?? .unknown }
    var isRunning: Bool { runState == .running }

    var health: Health? {
        guard let status else { return nil }
        if status.hasSuffix("(healthy)") { return .healthy }
        if status.hasSuffix("(unhealthy)") { return .unhealthy }
        return status.hasSuffix("(health: starting)") ? .starting : nil
    }

    var alert: String? {
        switch runState {
        case .dead: Self.alertPrefix + "\(name) is dead"
        case .restarting: Self.alertPrefix + "\(name) is restarting"
        case .running where health == .unhealthy: Self.alertPrefix + "\(name) is unhealthy"
        default: nil
        }
    }

    var severity: Severity {
        if alert != nil { return .critical }
        return isRunning ? .normal : .elevated
    }

    var memoryLimitPercent: Double? {
        guard let memoryBytes, let memoryLimitBytes else { return nil }
        return 100 * memoryBytes / memoryLimitBytes
    }

    var isNearMemoryLimit: Bool { memoryLimitPercent.map { $0 >= 90 } ?? false }

    var actions: [ContainerAction] {
        switch runState {
        case .running: [.restart, .stop]
        case .paused, .restarting: [.stop]
        case .created, .exited: [.start]
        case .removing, .dead, .unknown: []
        }
    }
}

extension String {
    var shellQuoted: String { "'" + replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
}

extension [ManagedContainer] {
    var runningAlertSender: ManagedContainer? { first { $0.isAlertSender == true && $0.isRunning } }
}

struct RangerError: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
