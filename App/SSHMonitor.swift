import Foundation

enum SSHMonitor {
    /// The SSH connection stays open until the caller stops reading.
    static func samples(url: URL, password: String, fingerprint: String) -> AsyncThrowingStream<ServerSample, Error> {
        var frames = SSHConnection.frames(of: SSHProbe.script, url: url, password: password, fingerprint: fingerprint).makeAsyncIterator()
        var live = LiveSamples()
        return AsyncThrowingStream {
            while let frame = try await frames.next() {
                if let sample = try live.consume(frame) { return sample }
            }
            return nil
        }
    }

    static func sample(url: URL, password: String, fingerprint: String) async throws -> ServerSample {
        for try await sample in samples(url: url, password: password, fingerprint: fingerprint) { return sample }
        throw CancellationError()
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

    private static func run(_ command: String, on host: Host, seconds: Int64 = 30) async throws -> String {
        guard host.isSSH, let pin = host.fingerprint else { throw RangerError("Select a verified SSH host.") }
        return try await SSHConnection.run(command, url: host.url, password: Credentials.read(host.credentialKey),
                                           fingerprint: pin, timeout: .seconds(seconds))
    }
}
