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

struct Reading: Codable {
    let timestamp: Double
    let temperature: Double?
    let memoryPercent: Double?
    let diskPercent: Double?
    let load: Double?

    let freshFor: Double?
    var freshnessWindow: Double { freshFor ?? WidgetHostSummary.freshFor }
    var isStale: Bool { Date().timeIntervalSince1970 - timestamp >= freshnessWindow }
}

struct Snapshot: Codable {
    let sample: Reading
    let history: [Reading]
    let alerts: [String]
    let containers: [ManagedContainer]
    let controlsEnabled: Bool?
    let containersError: String?
}

struct AlertDelivery {
    let retained: [String]
    let pending: [String]

    init(previous: [String], active: [String], inventoryKnown: Bool) {
        retained = previous.filter { active.contains($0) || (!inventoryKnown && $0.hasPrefix(ManagedContainer.alertPrefix)) }
        pending = active.filter { !previous.contains($0) }
    }
}

struct ManagedContainer: Codable, Identifiable {
    let id: String
    let name: String
    let image: String
    let state: String
    var status: String? = nil

    static let alertPrefix = "Docker: "

    var alert: String? {
        switch state.lowercased() {
        case "dead": return Self.alertPrefix + "\(name) is dead"
        case "restarting": return Self.alertPrefix + "\(name) is restarting"
        case "running" where status?.hasSuffix("(unhealthy)") == true:
            return Self.alertPrefix + "\(name) is unhealthy"
        default: return nil
        }
    }
}

struct RangerError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
