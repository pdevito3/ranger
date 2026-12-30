import Foundation

struct ComposeSource: Hashable, Sendable {
    let directory: String
    let files: [String]
    let environmentFiles: [String]

    init?(directory: String?, files: String?, environmentFiles: String?) {
        guard let directory, directory.hasPrefix("/"), let files, files != "-" else { return nil }
        self.directory = directory
        self.files = Self.paths(files, in: directory)
        self.environmentFiles = environmentFiles.map { Self.paths($0, in: directory) } ?? []
    }

    init?(_ container: ManagedContainer) {
        self.init(directory: container.composeDirectory, files: container.composeFile, environmentFiles: container.composeEnvironmentFile)
    }

    /// Compose joins the paths with commas and does not escape a comma in a path. Compose 1 can write relative paths.
    private static func paths(_ label: String, in directory: String) -> [String] {
        let parts = label.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard label.hasPrefix("/") else { return parts.map { directory + "/" + $0 } }
        return parts.reduce(into: []) { paths, part in
            if part.hasPrefix("/") { paths.append(part) } else { paths[paths.count - 1] += "," + part }
        }
    }

    var paths: [String] { files + environmentFiles }
    var fileNames: String { paths.map { String($0.trimmingPrefix(directory + "/")) }.joined(separator: ", ") }

    var arguments: String {
        (["--project-directory", directory.shellQuoted] + environmentFiles.flatMap { ["--env-file", $0.shellQuoted] }
            + files.flatMap { ["--file", $0.shellQuoted] }).joined(separator: " ")
    }
}

extension ComposeProject {
    /// A container of `docker run` has the project label too if Compose built its image, but it has no `oneoff` label.
    var composeContainers: [ManagedContainer] { containers.filter { $0.isOneOff == false } }

    var sources: [ComposeSource] {
        composeContainers.compactMap(ComposeSource.init).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// `docker compose up` replaces only the containers that change, so containers of one project can name different files.
    /// Nothing on the server records which files are current.
    var source: ComposeSource? {
        let sources = Set(composeContainers.map(ComposeSource.init))
        return sources.count == 1 ? sources.first.flatMap(\.self) : nil
    }

    var filePaths: [String] { sources.flatMap(\.files).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }

    /// Portainer keeps each stack in a folder with the number of the stack.
    var isPortainerStack: Bool { filePaths.contains { $0.isPortainerPath } }

    func containersScript(format: String = "{{.ID}}") throws -> String {
        """
        # The `timeout` of BusyBox leaves a process behind, which must not keep the lock.
        containers() {
            (exec 9>&-; docker_within 10 ps --all --no-trunc --filter label=com.docker.compose.project=\(try Self.argument(name)) --filter label=com.docker.compose.oneoff=False --format \(format.shellQuoted) | sort)
        }
        has_containers() { [ "$(containers)" = "$(printf '%s\\n' "$@" | sort)" ]; }
        """
    }

    static let changed = "The containers of this project changed after you opened this action. Ranger did not send the command. Try again."

    static func argument(_ name: String) throws -> String {
        guard name.wholeMatch(of: #/[a-z0-9][a-z0-9_-]*/#) != nil else { throw RangerError("Docker Compose does not accept the name of this project.") }
        return name.shellQuoted
    }
}

private extension String {
    var isPortainerPath: Bool { prefixMatch(of: #/\/data\/compose\/\d+\//#) != nil }
}

struct ComposeFile: Identifiable, Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case text(String)
        case unreadable(String)
    }

    let path: String
    let content: Content
    var id: String { path }

    static let largestTotal = 300_000

    /// iOS draws nothing for one text of some thousand lines.
    static func blocks(of text: String) -> [String] {
        let lines = text.trimmingCharacters(in: .newlines).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return stride(from: 0, to: lines.count, by: 100).map { lines[$0..<min($0 + 100, lines.count)].joined(separator: "\n") }
    }

    static func script(for project: ComposeProject) -> String {
        """
        # ranger-compose-file-v1
        \(SSHProbe.shell)
        \(FileAccess.script)
        total=0
        for file in \(project.filePaths.map(\.shellQuoted).joined(separator: " ")); do
            access "$file"
            [ "$access" = ok ] || continue
            size=$(wc -c <"$file")
            if [ "$((total + size))" -gt \(largestTotal) ]; then echo text=large; continue; fi
            total=$((total + size))
            printf 'text=%s\\n' "$(base64 <"$file" | tr -d '\\n')"
        done
        """
    }

    static func files(in output: String) throws -> [ComposeFile] {
        var files: [ComposeFile] = [], path = ""
        for line in output.split(separator: "\n") {
            if let access = FileAccess(line) {
                path = access.path
                if let problem = access.problem { files.append(ComposeFile(path: path, content: .unreadable(problem))) }
            } else if line == "text=large" {
                files.append(ComposeFile(path: path, content: .unreadable("This file is too large to show.")))
            } else if line.hasPrefix("text="), let data = Data(base64Encoded: String(line.dropFirst(5))) {
                files.append(ComposeFile(path: path, content: .text(String(decoding: data, as: UTF8.self))))
            }
        }
        guard !files.isEmpty else { throw RangerError("The server did not return the compose file.") }
        return files
    }
}

struct FileAccess: Equatable, Sendable {
    private enum Status: String { case ok, denied, missing }

    let path: String
    private let status: Status

    init?(_ line: some StringProtocol) {
        guard line.hasPrefix("file=") else { return nil }
        let parts = line.dropFirst(5).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let status = Status(rawValue: String(parts[0])) else { return nil }
        self.status = status
        path = String(parts[1])
    }

    var problem: String? {
        switch status {
        case .ok: nil
        case .denied: "This SSH account has no permission to read \(path)."
        case .missing where path.isPortainerPath:
            "Portainer probably manages this project. It keeps \(path) in its own container, where this SSH account cannot read it. Update the stack in Portainer."
        case .missing: "\(path) does not exist on this server, or this SSH account cannot open its folder."
        }
    }

    static let script = """
    access() {
        if { [ -f "$1" ] || [ "$1" = /dev/null ]; } && [ -r "$1" ]; then access=ok; elif [ -e "$1" ]; then access=denied; else access=missing; fi
        printf 'file=%s %s\\n' "$access" "$1"
    }
    """
}
