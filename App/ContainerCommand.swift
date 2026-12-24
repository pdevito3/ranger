import Foundation

struct ContainerRequest: Equatable, Sendable {
    let action: ContainerAction
    let name: String
    let containers: [ManagedContainer]
    let isWholeProject: Bool
    let host: Host

    func changes(anyOf others: [ManagedContainer], on hostID: UUID) -> Bool {
        host.id == hostID && !Set(containers.map(\.id)).isDisjoint(with: others.map(\.id))
    }
}

struct CommandFailure: Equatable, Sendable {
    let title: String
    let reason: String
}

extension [ManagedContainer] {
    func accepting(_ action: ContainerAction) -> Self { filter { $0.actions.contains(action) } }
}

extension ContainerAction {
    private var past: String {
        switch self {
        case .start: "started"
        case .stop: "stopped"
        case .restart: "restarted"
        }
    }

    func script(ids: [String]) throws -> String {
        """
        # ranger-container-action-v1
        \(SSHProbe.shell)
        \(DockerLock.shared.script)
        # If the client wrote to a lost connection, it would end before Docker is done, and free the lock.
        output=$(without_lock docker \(rawValue) \(try SSHProbe.arguments(ids)) 2>&1)
        printf '%s\\n' "$output"
        exit 0
        """
    }

    /// Docker prints the ID of each container it changed, and an error for each of the others.
    func failure(in output: String, for containers: [ManagedContainer]) -> String? {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let failed = containers.filter { !lines.contains($0.id) }
        guard !failed.isEmpty else { return nil }
        let names = failed.prefix(4).map(\.name).joined(separator: ", ") + (failed.count > 4 ? " and \(failed.count - 4) more" : "")
        var sentences = ["Docker did not \(rawValue) \(names)."]
        if containers.count > 1 {
            sentences.insert("\(containers.count - failed.count) of \(containers.count) containers \(past).", at: 0)
        }
        let messages = lines.filter { line in !line.isEmpty && !containers.contains { $0.id == line } }
        if let reason = messages.first(where: { $0.hasPrefix("Error") }) ?? messages.first {
            sentences.append("Docker reported: " + reason.withoutDaemonPrefix.prefix(300))
        }
        return sentences.joined(separator: " ")
    }
}

extension String {
    var withoutDaemonPrefix: String {
        String(trimmingPrefix("ERROR: ").trimmingPrefix("Error response from daemon: "))
    }
}
