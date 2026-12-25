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

    static func logs(of containers: [ManagedContainer], after logs: ContainerLogs,
                     on host: Host) throws -> AsyncMapSequence<AsyncThrowingStream<String, Error>, ContainerLogs.Frame> {
        let command = try logs.script(for: containers), login = try login(to: host)
        return SSHConnection.frames(of: command, url: host.url, password: login.password, fingerprint: login.pin)
            .map { ContainerLogs.Frame($0, from: containers) }
    }

    static func perform(_ action: ContainerAction, on containers: [ManagedContainer], host: Host) async throws {
        // `docker restart` waits for each container in turn, by default up to 10 seconds.
        let output = try await change(action.script(ids: containers.map(\.id)), on: host, seconds: 60 + 15 * Int64(containers.count))
        if let failure = action.failure(in: output, for: containers) { throw RangerError(failure) }
    }

    static func cleanUp(_ request: CleanupRequest, seconds: Int64 = 600) async throws -> CleanupResult {
        try await CleanupResult(change(request.script, on: request.host, seconds: seconds), of: request)
    }

    private static func change(_ script: String, on host: Host, seconds: Int64) async throws -> String {
        let output: String
        do {
            output = try await run(script, on: host, seconds: seconds)
        } catch let error as RangerError where error == SSHConnection.timedOut {
            throw RangerError("Docker did not finish in time. It can still be working. Refresh to see the current state.")
        } catch let error as RangerError where [SSHConnection.connectionLost, SSHConnection.notConfirmed].contains(error) {
            throw RangerError("The connection ended before Docker finished. Docker can still be working. Refresh to see the current state.")
        }
        guard !output.split(whereSeparator: \.isNewline).contains(Substring(DockerLock.refusal)) else {
            throw RangerError("Another Docker command from Ranger still runs on this server. Try again when it ends.")
        }
        return output
    }

    private static func run(_ command: String, on host: Host, seconds: Int64 = 30) async throws -> String {
        let login = try login(to: host)
        return try await SSHConnection.run(command, url: host.url, password: login.password, fingerprint: login.pin, timeout: .seconds(seconds))
    }

    private static func login(to host: Host) throws -> (password: String, pin: String) {
        guard host.isSSH, let pin = host.fingerprint else { throw RangerError("Select a verified SSH host.") }
        return (try Credentials.read(host.credentialKey), pin)
    }
}
