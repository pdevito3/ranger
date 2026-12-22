import Foundation

enum SSHMonitor {
    static func sample(url: URL, password: String, fingerprint: String) async throws -> ServerSample {
        try SSHProbe.parse(await SSHConnection.run(SSHProbe.script, url: url, password: password, fingerprint: fingerprint))
    }

    static func command(_ action: ContainerAction, id: String, url: URL, password: String, fingerprint: String) async throws {
        guard SSHProbe.isContainerID(id) else { throw RangerError("Invalid container ID.") }
        _ = try await SSHConnection.run("docker \(action.rawValue) \(id)", url: url, password: password, fingerprint: fingerprint)
    }
}
