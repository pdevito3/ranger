import Foundation

@main
enum DockerScriptChecks {
    /// macOS has no `flock` command, but it has the same system call.
    private static let flockCommand = """
    #!/usr/bin/python3
    import fcntl, sys
    mode = {"-s": fcntl.LOCK_SH, "-x": fcntl.LOCK_EX}[sys.argv[1]]
    assert sys.argv[2] == "-n"
    try:
        fcntl.flock(int(sys.argv[3]), mode | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(1)
    """

    private struct FakeDocker {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        var home: URL { root.appending(path: "home") }
        var lock: URL { home.appending(path: ".ranger-docker-\(FakeDocker.serverName).lock") }
        private static let serverName: String = {
            var system = utsname()
            uname(&system)
            return withUnsafeBytes(of: &system.nodename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        }()

        init(_ cases: String, flock: String? = nil) throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            if let flock { try write(flock, to: "flock") }
            try write("""
            #!/bin/sh
            echo "$*" >> '\(root.path)/calls'
            case "$*" in
            \(cases)
            esac
            """, to: "docker")
        }

        private func write(_ command: String, to name: String) throws {
            let file = root.appending(path: name)
            try command.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        /// Takes the lock as another command does. The lock is free again when the result is closed.
        func take(_ mode: Int32) -> FileHandle? {
            let file = FileHandle(fileDescriptor: open(lock.path, O_RDWR | O_CREAT, 0o600), closeOnDealloc: true)
            return flock(file.fileDescriptor, mode | LOCK_NB) == 0 ? file : nil
        }

        func run(_ script: String, in shell: String) throws -> (output: String, calls: [String]) {
            let process = Process(), output = Pipe()
            process.executableURL = URL(filePath: shell)
            // The startup files of zsh can replace PATH, so the script sets it.
            process.arguments = ["-c", "PATH='\(root.path):/usr/bin:/bin' HOME='\(home.path)'\n" + script]
            process.standardOutput = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RangerError("\(shell) ended with \(process.terminationStatus)") }
            let calls = (try? String(contentsOf: root.appending(path: "calls"), encoding: .utf8)) ?? ""
            return (text, calls.split(separator: "\n").map(String.init))
        }
    }

    private static let info = #"info*) echo '{"ServerVersion":"29.1.0","OperatingSystem":"Debian","NCPU":4,"MemTotal":8,"Images":2,"KernelVersion":"6","Architecture":"x86_64","Driver":"overlay2","CgroupDriver":"systemd","CgroupVersion":"2","LoggingDriver":"json-file","DockerRootDir":"/srv/docker"}' ;;"#
    private static let events = #"""
    events*)
        for number in $(seq 1 60); do
            printf '%s\n' "event={\"time\":$number,\"type\":\"container\",\"action\":\"exec_start: curl -H secret\",\"name\":\"web\"}"
            printf '%s\n' "event={\"time\":$number,\"type\":\"container\",\"action\":\"start\",\"name\":\"web\"}"
        done ;;
    """#

    static func main() throws {
        var failures = 0
        func expect<Value: Equatable>(_ actual: Value, _ expected: Value, _ what: String) {
            guard actual != expected else { return }
            failures += 1
            print("FAIL \(what): expected \(expected), got \(actual)")
        }
        let host = Host(id: UUID(), name: "NAS", url: URL(string: "ssh://ada@nas.example")!)
        for shell in ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh", "/bin/ksh"] {
            let slowDisk = try FakeDocker([info, events, "system*) exit 124 ;;"].joined(separator: "\n"))
            defer { try? FileManager.default.removeItem(at: slowDisk.root) }
            let answer = try slowDisk.run(DockerSystem.script, in: shell).output
            let system = try DockerSystem(answer)
            expect(system.engine.version, "29.1.0", "\(shell) engine")
            expect(system.diskUse == nil, true, "\(shell) disk use that takes too long")
            expect(system.events?.count, 50, "\(shell) number of events")
            expect(system.events?.first?.date, Date(timeIntervalSince1970: 60), "\(shell) newest event")
            expect(answer.contains("secret"), false, "\(shell) command line of a health check")

            let noDocker = try FakeDocker("*) exit 1 ;;")
            defer { try? FileManager.default.removeItem(at: noDocker.root) }
            expect(try noDocker.run(DockerSystem.script, in: shell).output, "", "\(shell) answer without Docker")

            let request = CleanupRequest(Set(CleanupPart.allCases), host: host)
            let prunes = "network*) echo 'Error response from daemon: busy' >&2; exit 1 ;;\n*) echo 'Total reclaimed space: 1MB' ;;"
            for (help, flag) in [("  -a, --all   Remove all unused volumes", " --all"), ("      --filter filter", "")] {
                let docker = try FakeDocker("'volume prune --help') echo '\(help)' ;;\n\(prunes)")
                defer { try? FileManager.default.removeItem(at: docker.root) }
                let (output, calls) = try docker.run(request.script, in: shell)
                expect(calls.filter { !$0.hasSuffix("--help") }, [
                    "container prune --force", "image prune --force", "image prune --all --force", "network prune --force",
                    "volume prune\(flag) --force", "builder prune --force"
                ], "\(shell) prune commands")
                let result = CleanupResult(output, of: request)
                expect(result.freedBytes, 5_000_000, "\(shell) freed space")
                expect(result.failures, ["Docker did not finish removing unused networks. Docker reported: busy"], "\(shell) failed part")
            }

            let id = String(repeating: "a", count: 64), restart = try ContainerAction.restart.script(ids: [id])
            let done = "restart*) echo \(id) ;;\n*) echo 'Total reclaimed space: 1MB' ;;"
            let prune = CleanupRequest([.stoppedContainers], host: host).script
            for (command, script, call) in [("action", restart, "restart \(id)"), ("cleanup", prune, "container prune --force")] {
                let docker = try FakeDocker(done, flock: flockCommand)
                defer { try? FileManager.default.removeItem(at: docker.root) }
                var held = docker.take(LOCK_EX)
                expect(held != nil, true, "\(shell) lock of another cleanup")
                var answer = try docker.run(script, in: shell)
                expect(answer.output, "\nranger-docker-locked\n", "\(shell) \(command) during a cleanup")
                expect(answer.calls, [], "\(shell) Docker calls of the \(command) during a cleanup")
                try held?.close()
                held = docker.take(LOCK_SH)
                expect(held != nil, true, "\(shell) lock of another action")
                answer = try docker.run(script, in: shell)
                expect(answer.calls, command == "action" ? [call] : [], "\(shell) Docker calls of the \(command) during an action")
                try held?.close()
                expect(try docker.run(script, in: shell).calls.last, call, "\(shell) \(command) after the others")
                expect(docker.take(LOCK_EX) != nil, true, "\(shell) lock after the \(command)")
            }

            // The client tries the lock while it runs, and leaves a process behind.
            let probing = try FakeDocker("""
            *)
                flock -x -n 8 8<>"$HOME/.ranger-docker-$(uname -n).lock" || echo held >> "$HOME/../calls"
                sleep 20 >/dev/null 2>&1 & ;;
            """, flock: flockCommand)
            defer { try? FileManager.default.removeItem(at: probing.root) }
            let cleanup = CleanupRequest([.stoppedContainers, .unusedNetworks], host: host).script
            for (script, count) in [(restart, 1), (cleanup, 2)] {
                try? FileManager.default.removeItem(at: probing.root.appending(path: "calls"))
                expect(try probing.run(script, in: shell).calls.count { $0 == "held" }, count, "\(shell) lock while Docker works")
                expect(probing.take(LOCK_EX) != nil, true, "\(shell) lock with a process that Docker left behind")
            }

            let noFlock = try FakeDocker(done), noLocks = try FakeDocker(done, flock: "#!/bin/sh\necho 'Bad file descriptor' >&2\nexit 1")
            let noPlace = try FakeDocker(done, flock: flockCommand), noHome = try FakeDocker(done, flock: flockCommand)
            defer { for docker in [noFlock, noLocks, noPlace, noHome] { try? FileManager.default.removeItem(at: docker.root) } }
            try FileManager.default.createDirectory(at: noPlace.lock, withIntermediateDirectories: false)
            try FileManager.default.removeItem(at: noHome.home)
            for (server, docker) in [("flock", noFlock), ("file locks", noLocks), ("a place for the lock", noPlace), ("a home", noHome)] {
                expect(try docker.run(restart, in: shell).output, id + "\n", "\(shell) action without \(server)")
                expect(try docker.run(prune, in: shell).calls.last, "container prune --force", "\(shell) cleanup without \(server)")
            }

            let sender = String(repeating: "b", count: 64), isKnown = #"{"containers":true,"temperature":false,"disk":true,"apple":null}"#
            let phone = AlertSender.Request(server: host.id, token: "ab", key: Data(repeating: 1, count: 32), topic: "com.example.app",
                                            team: "TEAM", environment: "sandbox")
            func senderAnswer(_ cases: String) throws -> (answer: Result<AlertSender.Answer, Error>, calls: [String]) {
                let docker = try FakeDocker("ps*) printf '%s\\n' \(sender) other ;;\n" + cases)
                defer { try? FileManager.default.removeItem(at: docker.root) }
                let (output, calls) = try docker.run(AlertSender.register(phone), in: shell)
                return (Result { try AlertSender.answer(in: "Welcome\n" + output) }, calls)
            }
            func reason(_ answer: Result<AlertSender.Answer, Error>) -> String? {
                if case .failure(let error) = answer { error.localizedDescription } else { nil }
            }
            var sent = try senderAnswer("exec*) echo 'a warning' >&2; echo '\(isKnown)' ;;")
            expect(try? sent.answer.get().temperature, false, "\(shell) answer of the alert sender")
            expect(sent.calls.count, 2, "\(shell) Docker calls for a registration")
            let call = "exec \(sender) python /app/ranger_monitor.py register "
            expect(sent.calls.last?.hasPrefix(call), true, "\(shell) registration")
            let body = sent.calls.last.flatMap { Data(base64Encoded: String($0.dropFirst(call.count))) }
            expect(body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }, [
                "server": host.id.uuidString, "token": "ab", "key": Data(repeating: 1, count: 32).base64EncodedString(),
                "topic": "com.example.app", "team": "TEAM", "environment": "sandbox"
            ], "\(shell) request")
            sent = try senderAnswer("exec*) printf 'Traceback\\nSet RANGER_APNS_KEY first.\\n' >&2; exit 1 ;;")
            expect(reason(sent.answer), "Set RANGER_APNS_KEY first.", "\(shell) error of the alert sender")
            sent = try senderAnswer("exec*) exit 1 ;;")
            expect(reason(sent.answer), "The alert sender did not answer.", "\(shell) error without a message")
            for (cases, now, failure) in [("exec*) echo '{\"now\":9,\"readings\":[]}' ;;", 9.0, nil),
                                          ("exec*) echo 'Usage: ranger_monitor.py' >&2; exit 1 ;;", nil, "Usage: ranger_monitor.py")] {
                let docker = try FakeDocker("ps*) echo \(sender) ;;\n" + cases)
                defer { try? FileManager.default.removeItem(at: docker.root) }
                let (output, calls) = try docker.run(AlertSender.history(after: 70.25), in: shell)
                let stored = Result<StoredReadings, Error> { try AlertSender.answer(in: output) }
                expect(try? stored.get().now, now, "\(shell) stored readings")
                if case .failure(let error) = stored { expect(error.localizedDescription, failure, "\(shell) sender without stored readings") }
                expect(calls.last, "exec \(sender) python /app/ranger_monitor.py history \(Data(#"{"after":70.25}"#.utf8).base64EncodedString())",
                       "\(shell) request for stored readings")
            }
            let refused = #"{"now":9,"step":300,"times":[0],"server":{},"containers":[],"problem":"refused"}"#
            for (cases, problem, failure) in [("exec*) echo '\(refused)' ;;", "refused", nil),
                                              ("exec*) echo 'Usage: ranger_monitor.py [register]' >&2; exit 1 ;;", nil, AlertSender.outdated.errorDescription)] {
                let docker = try FakeDocker("ps*) echo \(sender) ;;\n" + cases)
                defer { try? FileManager.default.removeItem(at: docker.root) }
                let (output, calls) = try docker.run(AlertSender.timeline(.init(seconds: 604_800, step: 1_800)), in: shell)
                let timeline = Result { try AlertSender.timeline(in: output) }
                expect(try? timeline.get().problem, problem, "\(shell) timeline")
                if case .failure(let error) = timeline { expect(error.localizedDescription, failure, "\(shell) sender without a timeline") }
                let request = calls.last?.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) }
                expect(calls.last?.hasPrefix("exec \(sender) python /app/ranger_monitor.py timeline "), true, "\(shell) command for the timeline")
                expect(request.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Int] }, ["seconds": 604_800, "step": 1_800], "\(shell) request for the timeline")
            }
            let stopped = try FakeDocker("ps*) ;;")
            defer { try? FileManager.default.removeItem(at: stopped.root) }
            expect(reason(Result { try AlertSender.answer(in: stopped.run(AlertSender.register(phone), in: shell).output) }),
                   "The alert sender does not run on this server.", "\(shell) stopped alert sender")

            // The file of another account must keep its content.
            let linked = try FakeDocker(done, flock: flockCommand), other = linked.root.appending(path: "other")
            defer { try? FileManager.default.removeItem(at: linked.root) }
            try "content".write(to: other, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: linked.lock, withDestinationURL: other)
            expect(try linked.run(prune, in: shell).calls.last, "container prune --force", "\(shell) cleanup with a prepared link")
            expect(try String(contentsOf: other, encoding: .utf8), "content", "\(shell) file behind a prepared link")
        }
        guard failures == 0 else { exit(1) }
        print("Docker script checks passed.")
    }
}
