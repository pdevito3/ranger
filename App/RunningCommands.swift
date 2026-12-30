import Foundation

/// The commands that the app waits for. `DockerLock` also covers a command that continues without its connection.
struct RunningCommands: Equatable, Sendable {
    enum ComposeCommand: Equatable, Sendable { case update, down }

    private(set) var requests: [ContainerRequest] = []
    private(set) var cleanups: [CleanupRequest] = []
    private(set) var projects: [ComposeTarget: ComposeCommand] = [:]

    func action(on containers: [ManagedContainer], of hostID: UUID) -> ContainerAction? {
        requests.first { $0.changes(anyOf: containers, on: hostID) }?.action
    }

    func composeCommand(on containers: [ManagedContainer], of hostID: UUID) -> ComposeCommand? {
        containers.lazy.compactMap { $0.project.flatMap { projects[ComposeTarget(hostID: hostID, name: $0)] } }.first
    }

    func hasAction(on hostID: UUID) -> Bool {
        requests.contains { $0.host.id == hostID } || projects.keys.contains { $0.hostID == hostID }
    }

    func cleanup(on hostID: UUID) -> CleanupRequest? { cleanups.first { $0.host.id == hostID } }

    private func areFree(_ containers: [ManagedContainer], on hostID: UUID) -> Bool {
        action(on: containers, of: hostID) == nil && composeCommand(on: containers, of: hostID) == nil && cleanup(on: hostID) == nil
    }

    private func canStopDuringUpdate(_ request: ContainerRequest) -> Bool {
        request.action == .stop && !request.isWholeProject && action(on: request.containers, of: request.host.id) == nil
            && composeCommand(on: request.containers, of: request.host.id) == .update
    }

    mutating func start(_ request: ContainerRequest) -> Bool {
        guard areFree(request.containers, on: request.host.id) || canStopDuringUpdate(request) else { return false }
        requests.append(request)
        return true
    }

    mutating func start(_ request: CleanupRequest) -> Bool {
        guard !hasAction(on: request.host.id), cleanup(on: request.host.id) == nil else { return false }
        cleanups.append(request)
        return true
    }

    mutating func start(_ request: ComposeUpdateRequest) -> Bool {
        guard areFree(request.project.containers, on: request.host.id) else { return false }
        projects[request.target] = .update
        return true
    }

    mutating func start(_ request: ComposeDownRequest) -> Bool {
        guard !hasAction(on: request.host.id), cleanup(on: request.host.id) == nil else { return false }
        projects[request.target] = .down
        return true
    }

    mutating func track(updateOf target: ComposeTarget) { projects[target] = .update }

    mutating func finish(_ request: ContainerRequest) { requests.removeAll { $0 == request } }
    mutating func finish(_ request: CleanupRequest) { cleanups.removeAll { $0 == request } }
    mutating func finish(_ target: ComposeTarget) { projects[target] = nil }
}
