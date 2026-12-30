import Foundation

struct ComposeTarget: Hashable, Codable, Sendable {
    let hostID: UUID
    let name: String
}

struct ComposeUpdateRequest: Equatable, Sendable {
    let project: ComposeProject
    let plan: ComposePlan
    let host: Host

    var target: ComposeTarget { ComposeTarget(hostID: host.id, name: project.name) }

    var consequences: String {
        var sentences = ["This gets new images and starts the project on \(host.name) with them. Docker replaces each container that has a new image or new settings."]
        if !plan.unconfirmedServices.isEmpty {
            sentences.append("Ranger cannot confirm that \(plan.unconfirmedServices.sentenceList) \(plan.unconfirmedServices.count == 1 ? "keeps its" : "keep their") settings.")
        }
        if !plan.newServices.isEmpty { sentences.append("Docker also creates \(plan.newServices.sentenceList), which \(plan.newServices.count == 1 ? "has" : "have") no container now.") }
        if let keptImages = plan.keptImages { sentences.append(keptImages) }
        if project.serviceContainers.contains(where: { container in !container.isRunning && plan.enabledServices.contains { $0 == container.service } }) { sentences.append("Stopped containers of the project start too.") }
        return sentences.joined(separator: " ")
    }
}

struct ComposeUpdate: Equatable, Sendable {
    enum Step: String, Sendable { case pull, up }

    enum State: Equatable, Sendable {
        case running(Step)
        case succeeded
        case failed(Step, reason: String?)
        case lost(Step)
        case changed
    }

    let number: Int
    let state: State
    let date: Date

    var isRunning: Bool { if case .running = state { true } else { false } }

    var failure: String? {
        switch state {
        case .running, .succeeded: nil
        case .failed(.pull, _): "Docker could not get the new images. No container changed."
        case .failed(.up, _): "Docker got the new images, but could not start the whole project with them. Some containers can be new."
        case .lost(let step):
            "The update ended without a result, for example because the server restarted. "
                + (step == .pull ? "No container changed." : "Some containers can be new.") + " Start the update again."
        case .changed: "The containers of this project changed while Docker got the new images, so Ranger did not start the project with them. Try again."
        }
    }

    var dockerReport: String? { if case .failed(_, let reason) = state { reason } else { nil } }

    init(number: Int, state: State, date: Date) {
        self.number = number
        self.state = state
        self.date = date
    }

    init?(_ output: String, at now: Date) {
        let lines = output.split(separator: "\n").map(String.init)
        guard let match = lines.lazy.compactMap({ $0.wholeMatch(of: #/update=(\w+) step=(\w+) number=(\d+) age=(-?\d+)/#) }).first,
              let step = Step(rawValue: String(match.2)), let number = Int(match.3), let age = Double(match.4) else { return nil }
        let state: State
        switch match.1 {
        case "running": state = .running(step)
        case "succeeded": state = .succeeded
        case "failed":
            let messages = lines.filter { $0.hasPrefix("reason=") }
                .map { String($0.dropFirst(7).trimmingPrefix(#/[\s*]+/#)) }.filter { !$0.isEmpty }
            state = .failed(step, reason: (messages.first { $0.hasPrefix("Error") } ?? messages.last).map { String($0.withoutDaemonPrefix.prefix(300)) })
        case "lost": state = .lost(step)
        case "changed": state = .changed
        default: return nil
        }
        self.init(number: number, state: state, date: now.addingTimeInterval(-max(0, age)))
    }

    static func stateScript(project: String) throws -> String {
        #"""
        project=\#(try ComposeProject.argument(project))
        states="$HOME/.ranger-compose-$(uname -n)"
        newest() {
            newest=0
            for state in "$states/$project".*; do
                case ${state##*.} in *[!0-9]*) continue ;; esac
                [ "${state##*.}" -le "$newest" ] || newest=${state##*.}
            done
        }
        # A later process can get the same ID, so the identity also has the start time of the process and the ID of the boot.
        identify() {
            identity=
            { read -r process <"/proc/$1/stat"; } 2>/dev/null || return 0
            set -- "$1" ${process##*") "}
            [ "$2" = Z ] || identity="$1 ${21} $(cat /proc/sys/kernel/random/boot_id)"
        }
        report() {
            lost= current=
            set --
            for attempt in 1 2 3 4 5; do
                newest
                [ "$newest" -gt 0 ] || { echo update=none; return; }
                content=$(cat "$states/$project.$newest" 2>/dev/null) || continue
                set -- $(printf '%s\n' "$content" | head -n 1)
                [ "$#" = 6 ] || { set -- lost up "$(date +%s)"; break; }
                [ "$1" = running ] && identify "$4" && [ "$identity" != "$4 $5 $6" ] || break
                [ "$lost" != "$newest" ] || { set -- lost "$2" "$3"; break; }
                lost=$newest
            done
            [ "$#" -ge 3 ] || set -- lost up "$(date +%s)"
            current=$1
            printf 'update=%s step=%s number=%s age=%s\n' "$1" "$2" "$newest" "$(($(date +%s) - $3))"
            [ "$1" != failed ] || printf '%s\n' "$content" | sed -e 1d -e 's/^/reason=/'
        }
        """#
    }

    /// With this variable, Compose also removes the containers of `docker compose run` and of services that left the file.
    /// The environment has priority over the `.env` file of the project.
    static let keepsOrphans = "export COMPOSE_REMOVE_ORPHANS=false"

    static func startScript(_ plan: ComposePlan, of project: ComposeProject) throws -> String {
        let scales = plan.scales.sorted { $0.key < $1.key }.map { "--scale " + "\($0.key)=\($0.value)".shellQuoted }.joined(separator: " ")
        let job = """
        \(SSHProbe.shell)
        \(try stateScript(project: project.name))
        \(try project.containersScript)
        \(keepsOrphans)
        trap '' HUP PIPE
        umask 077
        write() {
            line="$1 $2 $(date +%s) $self"
            { printf '%s\\n' "$line"; [ -z "$3" ] || printf '%s\\n' "$3" | tail -n 20 | cut -c1-300; } >"$draft"
            [ "$(head -n 1 "$draft")" = "$line" ]
        }
        save() { write "$@" && mv -f "$draft" "$file" || { rm -f "$draft"; exit; }; }
        run() {
            step=$1
            shift
            # A process that Docker leaves behind must not keep the lock.
            output=$(exec 9>&-; cd \(plan.source.directory.shellQuoted) 2>&1 && export PWD && docker compose --project-name "$project" \(plan.source.arguments) "$@" 2>&1)
            [ "$?" = 0 ] || { save failed "$step" "$output"; exit; }
        }
        report >/dev/null
        if [ "$current" = running ]; then report; exit; fi
        identify "$$"
        number=$((newest + 1))
        self=$identity draft="$states/.$project.$$" file="$states/$project.$number"
        # A hard link creates the next file only once, so two phones cannot start the same update twice.
        mkdir -p "$states" && write running pull '' && ln "$draft" "$file" 2>/dev/null
        started=$?
        rm -f "$draft"
        newest
        [ "$started" != 0 ] || [ "$newest" = "$number" ] || { rm -f "$file"; started=1; }
        report
        [ "$started" = 0 ] || exit
        exec </dev/null >/dev/null 2>&1
        for state in "$states/$project".*; do [ "$state" = "$file" ] || rm -f "$state"; done
        # Compose cannot pull an image that only a build on this server makes.
        run pull pull $(docker compose pull --help 2>/dev/null | grep -o -e --ignore-buildable | head -n 1)
        has_containers \(try SSHProbe.arguments(plan.containerIDs)) || { save changed up ''; exit; }
        save running up ''
        run up up --detach \(scales)
        save succeeded up ''
        """
        return """
        # ranger-compose-update-v1
        \(SSHProbe.shell)
        exec 9</dev/null
        \(DockerLock.shared.script)
        # A new shell has no copy of the output of this one, so SSH can close the channel while the update runs.
        # `cat` ends when the update closes its output.
        { sh -c \(job.shellQuoted) 9<&9 & } | cat
        exit 0
        """
    }

    static func followScript(of project: String) throws -> String {
        """
        # ranger-compose-follow-v1
        \(SSHProbe.shell)
        \(try stateScript(project: project))
        while report; do
            echo frame=end
            [ "$current" = running ] || break
            sleep 2
        done
        exit 0
        """
    }
}
