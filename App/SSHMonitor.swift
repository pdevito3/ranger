import Foundation

enum SSHMonitor {
    static func samples(url: URL, password: String, fingerprint: String) -> AsyncThrowingStream<ServerSample, Error> {
        AsyncThrowingStream { continuation in
            let reader = Task {
                var live = LiveSamples()
                do {
                    for try await frame in SSHConnection.frames(of: SSHProbe.script, url: url, password: password, fingerprint: fingerprint) {
                        if let sample = try live.consume(frame) { continuation.yield(sample) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    static func images(on host: Host) async throws -> [DockerImage] {
        try DockerImage.list(from: await run(DockerImage.script, on: host))
    }

    static func volumes(on host: Host) async throws -> [DockerVolume] {
        try DockerVolume.list(from: await run(DockerVolume.script, on: host))
    }

    static func networks(on host: Host) async throws -> [DockerNetwork] {
        try DockerNetwork.list(from: await run(DockerNetwork.script, on: host))
    }

    static func system(on host: Host) async throws -> DockerSystem {
        try DockerSystem(await run(DockerSystem.script, on: host, seconds: 75))
    }

    static func logs(of containers: [ManagedContainer], on host: Host) async throws -> ContainerLogs {
        try ContainerLogs(await run(ContainerLogs.script(ids: containers.map(\.id)), on: host), names: containers.map(\.name))
    }

    static func perform(_ action: ContainerAction, on containers: [ManagedContainer], host: Host) async throws {
        let command = try "docker \(action.rawValue) \(SSHProbe.arguments(containers.map(\.id))) 2>&1; exit 0"
        // `docker restart` waits for each container in turn, by default up to 10 seconds.
        let output: String
        do {
            output = try await run(command, on: host, seconds: 60 + 15 * Int64(containers.count))
        } catch let error as RangerError where error == SSHConnection.timedOut {
            throw RangerError("Docker did not finish in time. Some containers can be unchanged. Refresh to see their state.")
        }
        if let failure = action.failure(in: output, for: containers) { throw RangerError(failure) }
    }

    static func cleanUp(_ request: CleanupRequest) async throws -> CleanupResult {
        do {
            return try CleanupResult(await run(request.script, on: request.host, seconds: 600), of: request)
        } catch let error as RangerError where error == SSHConnection.timedOut {
            throw RangerError("Docker did not finish within 10 minutes. It can still be working. Refresh to see the disk use.")
        } catch let error as RangerError where [SSHConnection.connectionLost, SSHConnection.notConfirmed].contains(error) {
            throw RangerError("The connection ended before Docker finished. Docker can still be working. Refresh to see the disk use.")
        }
    }

    private static func run(_ command: String, on host: Host, seconds: Int64 = 30) async throws -> String {
        guard host.isSSH, let pin = host.fingerprint else { throw RangerError("Select a verified SSH host.") }
        return try await SSHConnection.run(command, url: host.url, password: Credentials.read(host.credentialKey),
                                           fingerprint: pin, timeout: .seconds(seconds))
    }
}
