import Foundation

struct ComposeCheck: Equatable, Sendable {
    let hasCompose: Bool
    let updateProblem: String?
    let fileViewProblem: String?
    let update: ComposeUpdate?

    static func script(for project: ComposeProject) throws -> String {
        """
        # ranger-compose-check-v1
        \(SSHProbe.shell)
        \(try ComposeUpdate.stateScript(project: project.name))
        \(FileAccess.script)
        docker_within 5 compose version >/dev/null 2>&1 && echo compose=ok
        [ -O "$HOME" ] && [ -w "$HOME" ] && echo home=ok
        report
        for file in \(project.sources.flatMap(\.paths).map(\.shellQuoted).joined(separator: " ")); do access "$file"; done
        \(project.source.map { "(cd \($0.directory.shellQuoted)) 2>/dev/null && echo directory=ok" } ?? "")
        exit 0
        """
    }

    init(_ output: String, of project: ComposeProject, at now: Date = .now) throws {
        let lines = output.split(separator: "\n").map(String.init), sources = project.sources
        guard lines.contains(where: { $0.hasPrefix("update=") }) else { throw RangerError("The server did not return the state of this project.") }
        let accesses = lines.compactMap { FileAccess($0) }, fileProblem = accesses.lazy.compactMap(\.problem).first
        let views = accesses.filter { access in sources.contains { $0.files.contains(access.path) } }
        update = ComposeUpdate(output, at: now)
        hasCompose = lines.contains("compose=ok")
        fileViewProblem = sources.isEmpty ? Self.noRecord : views.contains { $0.problem == nil } ? nil : views.first?.problem
        updateProblem = if !hasCompose {
            Self.noCompose
        } else if !lines.contains("home=ok") {
            "An update keeps its state in the home directory of the SSH account, and this account does not own it or cannot write there."
        } else if sources.isEmpty {
            Self.noRecord
        } else if project.isPortainerStack {
            fileProblem ?? "Portainer probably manages this project. Update the stack in Portainer."
        } else if let source = project.source {
            fileProblem ?? (lines.contains("directory=ok") ? nil : "This SSH account cannot open \(source.directory).")
        } else {
            """
            The containers of this project name different compose files or env files, so Ranger cannot tell which ones are current. \
            Run docker compose up -d --force-recreate with the correct files on the server once.
            """
        }
    }

    static let noCompose = "This server has no Docker Compose plugin, or this SSH account cannot use it."
    private static let noRecord = "Docker has no record of the compose file of this project."

    func obstacles(allowsActions: Bool) -> String? {
        let missing: [(name: String, reason: String?)] = (allowsActions ? [("Update", updateProblem), ("Down", hasCompose ? nil : Self.noCompose)] : [])
            + [("the compose file", fileViewProblem)]
        let names = missing.filter { $0.reason != nil }.map(\.name)
        guard !names.isEmpty else { return nil }
        let reasons = missing.compactMap(\.reason).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let list = names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "\(list.prefix(1).uppercased() + list.dropFirst()) \(names.count == 1 ? "is" : "are") unavailable. " + reasons.joined(separator: " ")
    }
}
