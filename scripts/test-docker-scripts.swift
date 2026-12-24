import Foundation

@main
enum DockerScriptChecks {
    private struct FakeDocker {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        init(_ cases: String) throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let client = root.appending(path: "docker")
            try """
            #!/bin/sh
            echo "$*" >> '\(root.path)/calls'
            case "$*" in
            \(cases)
            esac
            """.write(to: client, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)
        }

        func run(_ script: String, in shell: String) throws -> (output: String, calls: [String]) {
            let process = Process(), output = Pipe()
            process.executableURL = URL(filePath: shell)
            // The startup files of zsh can replace PATH, so the script sets it.
            process.arguments = ["-c", "PATH='\(root.path):/usr/bin:/bin'\n" + script]
            process.standardOutput = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RangerError("\(shell) ended with \(process.terminationStatus)") }
            let calls = try String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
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
        for shell in ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh"] {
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
        }
        guard failures == 0 else { exit(1) }
        print("Docker script checks passed.")
    }
}
