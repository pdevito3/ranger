import Foundation

extension SSHMonitor {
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

    static func check(_ project: ComposeProject, on host: Host) async throws -> ComposeCheck {
        try await ComposeCheck(run(ComposeCheck.script(for: project), on: host), of: project)
    }

    static func files(of project: ComposeProject, on host: Host) async throws -> [ComposeFile] {
        try await ComposeFile.files(in: run(ComposeFile.script(for: project), on: host))
    }

    static func update(_ request: ComposeUpdateRequest) async throws -> ComposeUpdate? {
        let output: String
        do {
            output = try await run(ComposeUpdate.startScript(request), on: request.host)
        } catch let error as RangerError where endedEarly(error) || error == SSHConnection.timedOut {
            return nil
        }
        try requireLock(output)
        guard !output.split(whereSeparator: \.isNewline).contains(Substring(ComposeUpdate.changed)) else { throw RangerError(ComposeProject.changed) }
        guard let update = ComposeUpdate(output, at: .now), update.isRunning else {
            throw RangerError("The server could not save the state of the update, so Ranger did not start it.")
        }
        return update
    }

    static func updates(of project: ComposeTarget, on host: Host) throws -> AsyncMapSequence<AsyncThrowingStream<String, Error>, ComposeUpdate?> {
        let command = try ComposeUpdate.followScript(of: project.name), login = try login(to: host)
        return SSHConnection.frames(of: command, url: host.url, password: login.password, fingerprint: login.pin)
            .map { ComposeUpdate($0, at: .now) }
    }

    static func takeDown(_ request: ComposeDownRequest) async throws {
        // Compose stops a container after the containers that need it, and by default waits up to 10 seconds for each.
        let output = try await change(request.script(), on: request.host, seconds: 60 + 15 * Int64(request.containers.count))
        if let failure = request.failure(in: output) { throw RangerError(failure) }
    }

    static func register(_ request: AlertSender.Request, on host: Host) async throws -> AlertSender.Answer {
        try AlertSender.answer(in: await run(AlertSender.register(request), on: host, seconds: 60))
    }

    static func storedReadings(after time: TimeInterval, on host: Host) async throws -> StoredReadings {
        try AlertSender.answer(in: await run(AlertSender.history(after: time), on: host))
    }

    static func timeline(_ request: AlertSender.TimelineRequest, on host: Host) async throws -> ServerTimeline {
        try AlertSender.timeline(in: await run(AlertSender.timeline(request), on: host, seconds: 60, limit: AlertSender.largestTimeline))
    }

    static func unregister(_ host: Host) async throws {
        _ = try await run(AlertSender.unregister(host.id), on: host, seconds: 60)
    }

    private static func change(_ script: String, on host: Host, seconds: Int64) async throws -> String {
        let output: String
        do {
            output = try await run(script, on: host, seconds: seconds)
        } catch let error as RangerError where error == SSHConnection.timedOut {
            throw RangerError("Docker did not finish in time. It can still be working. Refresh to see the current state.")
        } catch let error as RangerError where endedEarly(error) {
            throw RangerError("The connection ended before Docker finished. Docker can still be working. Refresh to see the current state.")
        }
        try requireLock(output)
        return output
    }

    private static func endedEarly(_ error: RangerError) -> Bool { [SSHConnection.connectionLost, SSHConnection.notConfirmed].contains(error) }

    private static func requireLock(_ output: String) throws {
        guard !output.split(whereSeparator: \.isNewline).contains(Substring(DockerLock.refusal)) else {
            throw RangerError("Another Docker command from Ranger still runs on this server. Try again when it ends.")
        }
    }

    private static func run(_ command: String, on host: Host, seconds: Int64 = 30, limit: Int = SSHConnection.usualLimit) async throws -> String {
        let login = try login(to: host)
        return try await SSHConnection.run(command, url: host.url, password: login.password, fingerprint: login.pin, timeout: .seconds(seconds), limit: limit)
    }

    private static func login(to host: Host) throws -> (password: String, pin: String) {
        guard host.isSSH, let pin = host.fingerprint else { throw RangerError("Select a verified SSH host.") }
        return (try Credentials.read(host.credentialKey), pin)
    }
}
