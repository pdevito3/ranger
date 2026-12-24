import Foundation

/// The commands that the app waits for. `DockerLock` also covers a command that continues without its connection.
struct RunningCommands: Equatable, Sendable {
    private(set) var requests: [ContainerRequest] = []
    private(set) var cleanups: [CleanupRequest] = []

    func action(on containers: [ManagedContainer], of hostID: UUID) -> ContainerAction? {
        requests.first { $0.changes(anyOf: containers, on: hostID) }?.action
    }

    func hasAction(on hostID: UUID) -> Bool { requests.contains { $0.host.id == hostID } }
    func cleanup(on hostID: UUID) -> CleanupRequest? { cleanups.first { $0.host.id == hostID } }

    mutating func start(_ request: ContainerRequest) -> Bool {
        guard action(on: request.containers, of: request.host.id) == nil, cleanup(on: request.host.id) == nil else { return false }
        requests.append(request)
        return true
    }

    mutating func start(_ request: CleanupRequest) -> Bool {
        guard !hasAction(on: request.host.id), cleanup(on: request.host.id) == nil else { return false }
        cleanups.append(request)
        return true
    }

    mutating func finish(_ request: ContainerRequest) { requests.removeAll { $0 == request } }
    mutating func finish(_ request: CleanupRequest) { cleanups.removeAll { $0 == request } }
}
