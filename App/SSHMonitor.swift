import Foundation

enum SSHMonitor {
    static func sample(url: URL, password: String, fingerprint: String) async throws -> ServerSample {
        try SSHProbe.parse(await SSHConnection.run(SSHProbe.script, url: url, password: password, fingerprint: fingerprint))
    }

    static func perform(_ action: ContainerAction, on containers: [ManagedContainer], host: Host) async throws {
        let command = try "docker \(action.rawValue) \(SSHProbe.arguments(containers.map(\.id))) 2>&1; exit 0"
        // `docker restart` waits for each container in turn, by default up to 10 seconds.
        let output = try await run(command, on: host, seconds: 60 + 15 * Int64(containers.count))
        if let failure = action.failure(in: output, for: containers) { throw RangerError(failure) }
    }

    private static func run(_ command: String, on host: Host, seconds: Int64 = 30) async throws -> String {
        guard host.isSSH, let pin = host.fingerprint else { throw RangerError("Select a verified SSH host.") }
        return try await SSHConnection.run(command, url: host.url, password: Credentials.read(host.credentialKey),
                                           fingerprint: pin, timeout: .seconds(seconds))
    }
}
