import Foundation

struct ComposeDownRequest: Equatable, Sendable {
    let project: ComposeProject
    let host: Host

    var target: ComposeTarget { ComposeTarget(hostID: host.id, name: project.name) }
    var containers: [ManagedContainer] { project.composeContainers }

    var consequences: String {
        let count = containers.count, kept = project.containers.filter { $0.isOneOff == true }
        var sentences = ["This removes \(count == 1 ? "1 container" : "\(count) containers") and the networks of the project from \(host.name).",
                         "Volumes stay, but a new start does not use a volume without a name again. Data that is not in a volume will be lost."]
        if !kept.isEmpty {
            let network = kept.contains(where: \.isRunning) ? ", and so does a network that one of them uses" : ""
            sentences.append("\(kept.count == 1 ? "1 container" : "\(kept.count) containers") of docker compose run \(kept.count == 1 ? "stays" : "stay")\(network).")
        }
        sentences.append("Ranger cannot start the project again. " + (project.isPortainerStack ? "For that, redeploy the stack in Portainer." : "For that, run docker compose up on the server."))
        return sentences.joined(separator: " ")
    }

    /// Without `--file`, Compose finds the containers and networks by their labels. This also works if the account cannot read the
    /// compose file, and it includes the services that the file no longer has.
    func script() throws -> String {
        let name = try ComposeProject.argument(project.name)
        return """
        # ranger-compose-down-v1
        \(SSHProbe.shell)
        \(DockerLock.exclusive.script)
        \(try project.containersScript)
        has_containers \(try SSHProbe.arguments(containers.map(\.id))) || { echo down=changed; exit 0; }
        unset COMPOSE_FILE
        \(ComposeUpdate.keepsOrphans)
        output=$(cd / && without_lock docker compose --project-name \(name) down 2>&1)
        printf 'down=%s left=%s\\n' "$?" "$(containers | grep -c .)"
        printf '%s\\n' "$output" | tail -n 20 | cut -c1-300
        exit 0
        """
    }

    func failure(in output: String) -> String? {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines.contains("down=changed") {
            return "The containers of this project changed after you opened this action. Ranger did not send the command. Try again."
        }
        guard let report = lines.firstIndex(where: { $0.wholeMatch(of: #/down=\d+ left=\d+/#) != nil }),
              let match = lines[report].wholeMatch(of: #/down=(\d+) left=(\d+)/#), let left = Int(match.2) else { return "Docker did not answer." }
        let messages = lines[(report + 1)...], networkStays = messages.first { $0.hasSuffix("Resource is still in use") }
        let isExpected = project.containers.contains { $0.isOneOff == true && $0.isRunning }
        guard match.1 != "0" || left > 0 || networkStays != nil && !isExpected else { return nil }
        let reason = messages.first { $0.hasPrefix("Error") || $0.hasPrefix("failed") } ?? networkStays ?? messages.last
        let result = left > 0 ? "\(containers.count - left) of \(containers.count) containers removed."
            : "Docker removed the containers, but not everything else of the project."
        return result + (reason.map { " Docker reported: " + $0.withoutDaemonPrefix } ?? "")
    }
}
