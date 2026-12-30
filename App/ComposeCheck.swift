import Foundation

struct ComposePlan: Equatable, Sendable {
    let source: ComposeSource
    let containerIDs: [String]
    let enabledServices: [String]
    let unconfirmedServices: [String]
    let newServices: [String]
    let scales: [String: Int]
    let keptImageServices: [String]

    var keptImages: String? {
        keptImageServices.isEmpty ? nil : "Docker can keep the present image of \(keptImageServices.sentenceList), because the compose file has a build or a pull policy for \(keptImageServices.count == 1 ? "it" : "them")."
    }
}

extension [String] {
    var sentenceList: String { formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) }
}

struct ComposeCheck: Equatable, Sendable {
    enum Availability: Equatable, Sendable {
        case available(ComposePlan)
        case unavailable(String)
    }

    let hasCompose: Bool
    let availability: Availability
    let fileViewProblem: String?
    let update: ComposeUpdate?

    static func script(for project: ComposeProject) throws -> String {
        """
        # ranger-compose-check-v1
        \(SSHProbe.shell)
        \(try ComposeUpdate.stateScript(project: project.name))
        \(FileAccess.script)
        \(try project.containersScript)
        compose() { docker_within 20 compose --project-name "$project" "$@"; }
        configuration() {
            # Some versions print the hashes also when an env file is missing.
            messages=$(compose "$@" config --quiet 2>&1)
            exit=$?
            printf '%s\\nexit=%s\\n' "$messages" "$exit" | sed 's/^/config=/'
            [ "$exit" = 0 ] || return
            compose "$@" config --hash '*' 2>/dev/null | sed 's/^/hash=/'
            # Compose prints one value on each line. Commands, labels, options and the values of variables can hold secrets, so they stay on the server.
            printf 'model=%s\\n' "$(compose "$@" config --format json 2>/dev/null | awk '
                /^  "/ { part = $1 }
                /^      "/ { section = $1 }
                /^[{}]/ { print; next }
                part !~ /^"(services|volumes|networks|secrets|configs)":$/ { next }
                /^      / && section == "\\"build\\":" { if (/^      "/) print "\\"build\\": {},"; next }
                /^      / && section !~ /^"(name|file|environment|deploy|scale|pull_policy|network_mode|networks|volumes|volumes_from|secrets|configs)":$/ { next }
                part == "\\"services\\":" && section == "\\"environment\\":" && /^        "/ { sub(/": ".*/, "\\": \\"\\",") }
                { print }' | tr -d '\\n')"
        }
        images() { docker_within 10 inspect --format '{{.Image}}' $(containers) | sort -u; }
        variables() {
            docker_within 10 image inspect --format '{{$id := .Id}}{{range .Config.Env}}image {{$id}} {{json .}}{{"\\n"}}{{end}}' $(images)
            docker_within 10 inspect --format '{{$row := .}}{{range .Config.Env}}{{$row.Id}} {{$row.Image}} {{json .}}{{"\\n"}}{{end}}' $(containers)
        }
        docker_within 5 compose version >/dev/null 2>&1 && echo compose=ok
        [ -O "$HOME" ] && [ -w "$HOME" ] && echo home=ok
        report
        docker_within 10 inspect --format 'container={"id":{{json .Id}},"state":{{json .State.Status}},"labels":{{json .Config.Labels}},"mounts":{{json .Mounts}},"networks":[{{range $name, $_ := .NetworkSettings.Networks}}{{json $name}},{{end}}]}' $(containers) 2>/dev/null
        found=$(variables 2>/dev/null) && echo variables=ok
        # A name without `=` has no value.
        printf '%s\\n' "$found" | awk '
            $1 == "image" { sub(/^image /, ""); known[$0]; next }
            NF { id = $1; sub(/^[^ ]+ /, ""); origin = $0 in known ? "image" : "own"; sub(/^[^"]*"/, ""); if (sub(/=.*/, "")) print "variable=" id " " origin " " $0 }'
        for file in \(project.sources.flatMap(\.paths).map(\.shellQuoted).joined(separator: " ")); do access "$file"; done
        \(project.sources.first.map { source in
            """
            exec </dev/null
            if cd \(source.directory.shellQuoted) 2>/dev/null; then
                # mksh does not export PWD.
                export PWD
                configuration \(source.arguments)
            fi
            """
        } ?? "")
        exit 0
        """
    }

    init(_ output: String, of project: ComposeProject, at now: Date = .now) throws {
        let lines = output.split(separator: "\n").map(String.init), sources = project.sources
        guard lines.contains(where: { $0.hasPrefix("update=") }) else { throw RangerError("The server did not return the state of this project.") }
        let paths = Set(sources.flatMap(\.paths)), accesses = lines.compactMap { FileAccess($0) }.filter { paths.contains($0.path) }
        update = ComposeUpdate(output, at: now)
        hasCompose = lines.contains("compose=ok")
        let views = accesses.filter { access in sources.contains { $0.files.contains(access.path) } }
        fileViewProblem = sources.isEmpty ? Self.noRecord : views.contains { $0.problem == nil } ? nil : views.first?.problem
        availability = if !hasCompose {
            .unavailable(Self.noCompose)
        } else if !lines.contains("home=ok") {
            .unavailable("An update keeps its state in the home directory of the SSH account, and this account cannot write there.")
        } else if project.isPortainerStack, let problem = accesses.lazy.compactMap(\.problem).first {
            .unavailable(problem)
        } else {
            Self.availability(for: sources, containers: ServiceContainer.containers(in: lines), problem: accesses.lazy.compactMap(\.problem).first,
                              configuration: Configuration(lines))
        }
    }

    static let noCompose = "This server has no Docker Compose plugin, or this SSH account cannot use it."
    private static let noRecord = "Docker has no record of the compose file of this project."

    func obstacles(allowsActions: Bool) -> String? {
        let reason: String? = if case .unavailable(let reason) = availability { reason } else { nil }
        let missing: [(name: String, reason: String?)] = (allowsActions ? [("Update", reason), ("Down", hasCompose ? nil : Self.noCompose)] : [])
            + [("the compose file", fileViewProblem)]
        let names = missing.filter { $0.reason != nil }.map(\.name)
        guard !names.isEmpty else { return nil }
        let reasons = missing.compactMap(\.reason).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let list = names.sentenceList
        return "\(list.prefix(1).uppercased() + list.dropFirst()) \(names.count == 1 ? "is" : "are") unavailable. " + reasons.joined(separator: " ")
    }

    var warning: String? {
        if case .available(let plan) = availability { plan.keptImages } else { nil }
    }

    /// `docker compose up` replaces only the containers that change, so containers of one project can name different files.
    /// Nothing on the server records which files are current, so an update needs containers that all name the same files.
    private static func availability(for sources: [ComposeSource], containers: [ServiceContainer], problem: String?, configuration: Configuration) -> Availability {
        guard !containers.isEmpty else { return .unavailable("Docker did not return the containers of this project. Refresh the page.") }
        let recorded = Set(containers.map(\.source))
        guard recorded.count == 1, let source = containers[0].source else {
            return .unavailable(recorded == [nil] ? noRecord : """
            The containers of this project name different compose files, so Ranger cannot tell which files are current. \
            Run docker compose up -d --force-recreate with the correct files on the server once. \
            If a container still names other files after that, remove it.
            """)
        }
        guard sources == [source] else { return .unavailable("Docker names other compose files for this project than the list in Ranger. Refresh the page.") }
        if let problem { return .unavailable(problem) }
        return configuration.availability(in: source, for: containers)
    }
}

private struct ServiceContainer {
    let id: String
    let isStarted: Bool
    let source: ComposeSource?
    let service: String
    let hash: String?
    let number: String?
    /// The volumes and the files of the server that this container uses, by their path in the container.
    let mounts: [String: String]
    let networks: [String]
    /// The names of the variables with a value. The value is `true` if it is the value of the image.
    let variables: [String: Bool]

    private struct Row: Decodable {
        struct Mount: Decodable {
            let Name: String?
            let Source: String?
            let Destination: String
            let `Type`: String
        }

        let id: String
        let state: String
        let labels: [String: String]
        let mounts: [Mount]
        let networks: [String]
    }

    static func containers(in lines: [String]) -> [ServiceContainer] {
        guard lines.contains("variables=ok") else { return [] }
        let variables = lines.compactMap { $0.wholeMatch(of: #/variable=(\S+) (image|own) (.+)/#) }
        return lines.filter { $0.hasPrefix("container=") }.compactMap { try? ComposeModel.decoder.decode(Row.self, from: Data($0.dropFirst(10).utf8)) }.map { row in
            let own = variables.filter { $0.1 == row.id }.map { (String($0.3), $0.2 == "image") }
            return ServiceContainer(row, variables: Dictionary(own, uniquingKeysWith: { $0 && $1 }))
        }
    }

    private init(_ row: Row, variables: [String: Bool]) {
        func label(_ name: String) -> String? { row.labels["com.docker.compose." + name] }
        id = row.id
        isStarted = ManagedContainer.isStarted(state: row.state)
        source = ComposeSource(directory: label("project.working_dir"), files: label("project.config_files"), environmentFiles: label("project.environment_file"))
        service = label("service") ?? ""
        hash = label("config-hash")
        number = label("container-number")
        networks = row.networks
        self.variables = variables
        mounts = Dictionary(row.mounts.compactMap { mount in
            switch mount.Type {
            // Docker gives 64 hexadecimal digits to a volume without a name, and an update keeps such a volume.
            case "volume": mount.Name.flatMap { $0.wholeMatch(of: #/[0-9a-f]{64}/#) == nil ? (mount.Destination.cleanPath, $0) : nil }
            case "bind": mount.Source.map { (mount.Destination.cleanPath, $0.cleanPath) }
            default: nil
            }
        }, uniquingKeysWith: { $1 })
    }
}

/// The parts of `docker compose config --format json` that an update can take from a container.
private struct ComposeModel: Decodable {
    struct Service: Decodable {
        struct Mount: Decodable {
            let type: String
            let source: String?
            let target: String
        }

        struct Reference: Decodable {
            let source: String
            let target: String?
        }

        struct Deploy: Decodable { let replicas: Int? }
        struct Presence: Decodable {}

        let build: Presence?
        let deploy: Deploy?
        let scale: Int?
        let pull_policy: String?
        let environment: [String: String?]?
        let network_mode: String?
        let networks: [String: Presence?]?
        let volumes: [Mount]?
        let volumes_from: [String]?
        let secrets: [Reference]?
        let configs: [Reference]?

        var number: Int { scale ?? deploy?.replicas ?? 1 }
        var canKeepImage: Bool { build != nil || pull_policy.map { $0 != "always" } ?? false }
    }

    struct Resource: Decodable {
        let name: String?
        let file: String?
        let environment: String?
    }

    let services: [String: Service]
    let volumes: [String: Resource]?
    let networks: [String: Resource]?
    let secrets: [String: Resource]?
    let configs: [String: Resource]?

    /// The script removes lines, so a comma can stand before the end of a list.
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        return decoder
    }

    /// The variables that give a secret or a config its value.
    var sources: [String] {
        Set([secrets, configs].compactMap(\.self).flatMap(\.values).compactMap(\.environment)).sorted()
    }

    private func mounts(of name: String) -> [String: String] {
        guard let service = services[name] else { return [:] }
        let others = (service.volumes_from ?? []).map { mounts(of: String($0.prefix { $0 != ":" })) }
        var mounts = others.reduce(into: [:]) { $0.merge($1) { $1 } }
        for (references, resources, folder) in [(service.secrets, secrets, "/run/secrets/"), (service.configs, configs, "/")] {
            for reference in references ?? [] {
                let target = reference.target ?? reference.source
                mounts[(target.hasPrefix("/") ? target : folder + target).cleanPath] = resources?[reference.source]?.file?.plain.cleanPath
            }
        }
        for mount in service.volumes ?? [] {
            mounts[mount.target.plain.cleanPath] = mount.type == "volume" ? mount.source.flatMap { volumes?[$0]?.name?.plain } : mount.source?.plain.cleanPath
        }
        return mounts
    }

    /// A value that somebody set only in a shell leaves no record on the server, and Compose does not always warn about it.
    /// The containers show what an update takes from them: another name of a volume gives a service an empty volume.
    func lost(by container: ServiceContainer) -> [String] {
        guard let service = services[container.service] else { return [] }
        let mounts = mounts(of: container.service)
        let networks = (service.networks ?? [:]).keys.compactMap { self.networks?[$0]?.name?.plain } + [service.network_mode == "default" ? "bridge" : service.network_mode].compactMap(\.self)
        let variables = container.variables.filter { name, isOfImage in
            if let value = service.environment?[name] { return value == nil }
            // Compose adds the proxy variables of the Docker client, which are not in its configuration.
            return !isOfImage && !name.lowercased().hasSuffix("_proxy")
        }
        return container.mounts.filter { mounts[$0] != $1 }.map(\.value) + container.networks.filter { !networks.contains($0) } + variables.keys
    }
}

private extension String {
    /// Compose prints `$` as `$$`, so that its output is a compose file.
    var plain: String { replacing("$$", with: "$") }

    /// Docker removes double slashes and dots from a path, but Compose does not always do so.
    var cleanPath: String {
        "/" + split(separator: "/").reduce(into: [Substring]()) { parts, part in
            if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
        }.joined(separator: "/")
    }
}

private struct Configuration {
    private let hashes: [String: String]
    private let messages: [String]
    private let exit: String?
    private let model: ComposeModel?

    init(_ lines: [String]) {
        func values(_ prefix: String) -> [Substring] { lines.filter { $0.hasPrefix(prefix) }.map { $0.dropFirst(prefix.count) } }
        hashes = Dictionary(values("hash=").compactMap { $0.wholeMatch(of: #/(\S+) ([0-9a-f]{64})/#) }.map { (String($0.1), String($0.2)) }, uniquingKeysWith: { $1 })
        exit = values("config=exit=").last.map(String.init)
        messages = values("config=").filter { !$0.hasPrefix("exit=") }.map(String.init)
        model = values("model=").last.flatMap { try? ComposeModel.decoder.decode(ComposeModel.self, from: Data($0.utf8)) }
    }

    private var emptyVariables: [String] {
        Set(messages.compactMap { $0.firstMatch(of: #/The \\?"([^"\\]+)\\?" variable is not set/#).map { String($0.1) } }).sorted()
    }

    private var reason: String {
        guard let reason = messages.first(where: { !$0.hasPrefix("time=") && !$0.isEmpty }) else {
            return "Docker Compose did not check the files of this project in time."
        }
        return "Docker Compose cannot use the files of this project. It reported: " + reason.prefix(300)
    }

    /// A container with the hash of a service has the settings of that service. Another hash proves nothing, because many versions
    /// of Compose print a hash that differs from the label, for example for a service with an `env_file` or `network_mode: service:vpn`.
    private func matches(_ container: ServiceContainer) -> Bool { hashes[container.service] == container.hash }

    private static let profileAdvice = "Set COMPOSE_PROFILES in the env file of the project."

    func availability(in source: ComposeSource, for containers: [ServiceContainer]) -> ComposeCheck.Availability {
        guard let exit else { return .unavailable("This SSH account cannot open \(source.directory).") }
        guard exit == "0" else { return .unavailable(reason) }
        guard let model, model.services.keys.allSatisfy({ hashes[$0] != nil }) else {
            return .unavailable("This version of Docker Compose does not report the settings of the services. Install a newer version.")
        }
        if let reason = failure(of: model, for: containers) { return .unavailable(reason) }
        return .available(plan(model, for: containers, from: source))
    }

    private func failure(of model: ComposeModel, for containers: [ServiceContainer]) -> String? {
        let started = Set(containers.filter(\.isStarted).map(\.service)).subtracting(model.services.keys).sorted()
        if !started.isEmpty {
            return "\(started.sentenceList) \(started.count == 1 ? "runs" : "run"), but the compose file does not start \(started.count == 1 ? "it" : "them") without a profile. \(Self.profileAdvice) Or remove a container that the project no longer needs."
        }
        if model.services.isEmpty { return "Each service in the compose file needs a profile. " + Self.profileAdvice }
        let variables = emptyVariables
        if !variables.isEmpty {
            return "The compose file uses \(variables.sentenceList), but this SSH account has no value for \(variables.count == 1 ? "it" : "them"). Set each variable in the env file of the project, also if the value is empty."
        }
        let lost = Set(containers.flatMap(model.lost)).sorted()
        if !lost.isEmpty {
            return """
            The present containers use \(lost.sentenceList), but the compose file does not give \(lost.count == 1 ? "it" : "them") to the same service. \
            An update could start a service without its data or settings. \
            If a variable is missing, set it in the env file of the project. \
            If the file is correct, run docker compose up -d --force-recreate on the server. If this text stays, update the project there.
            """
        }
        // Without the variable, `up` removes the old container and cannot start the new one, and `config` gives no warning.
        if !model.sources.isEmpty {
            return "The compose file takes a secret or config from \(model.sources.sentenceList). Ranger cannot check that this SSH account has the value. Update the project on the server."
        }
        return nil
    }

    private func plan(_ model: ComposeModel, for containers: [ServiceContainer], from source: ComposeSource) -> ComposePlan {
        let known = containers.filter { model.services[$0.service] != nil }, enabled = model.services.keys.sorted()
        return ComposePlan(source: source,
                           containerIDs: containers.map(\.id).sorted(),
                           enabledServices: enabled,
                           unconfirmedServices: Set(known.filter { !matches($0) }.map(\.service)).sorted(),
                           newServices: enabled.filter { name in !known.contains { $0.service == name } },
                           // An `up` that ended too early leaves the old container and its replacement, both with the same number.
                           scales: Dictionary(grouping: known, by: \.service)
                               .mapValues { Set($0.map { $0.number ?? $0.id }).count }
                               // Compose 2.17 replaces a container for a `--scale` that changes nothing.
                               .filter { $0.value != model.services[$0.key]?.number },
                           keptImageServices: enabled.filter { model.services[$0]?.canKeepImage == true })
    }
}
