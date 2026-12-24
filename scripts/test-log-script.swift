import Foundation

@main
enum LogScriptChecks {
    private static let web = ManagedContainer(id: String(repeating: "a", count: 64), name: "web", image: "web", state: "running")
    private static let db = ManagedContainer(id: String(repeating: "b", count: 64), name: "db", image: "db", state: "running")
    private static let cache = ManagedContainer(id: String(repeating: "c", count: 64), name: "cache", image: "cache", state: "running")

    /// Docker 19.03 to 23 compares every line with `--since`. Docker 24 and later stop at the first line that is not older.
    private enum SinceRule: String, CaseIterable { case everyLine, firstLine }

    private struct Row {
        /// Nanoseconds after the start of 2026.
        let time: Int
        let text: String
        var zone = 0

        var stored: String {
            let seconds = LogScriptChecks.start + time / 1_000_000_000
            let local = Date(timeIntervalSince1970: Double(seconds + zone * 3600)).formatted(.iso8601).dropLast()
            return "\(seconds) \(local)" + String(format: ".%09d", time % 1_000_000_000) + (zone == 0 ? "Z" : String(format: "%+03d:00", zone)) + " \(text)\n"
        }
    }

    /// `docker` reads one file for each container. Each row starts with its time in seconds.
    private final class FakeHost {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        private var process: Process?
        private var output = Pipe()
        private var text = ""
        private var hasFrame = false

        init(_ rule: SinceRule) throws {
            try FileManager.default.createDirectory(at: root.appending(path: "bin"), withIntermediateDirectories: true)
            try command("docker", """
            [ "$1 $2 $3" = "logs --timestamps --tail" ] || exit 64
            tail=$4 since=
            shift 4
            [ "$1" != --since ] || { since=$2; shift 2; }
            cd '\(root.path)' || exit 64
            now=$(($(cat clock) + $(cat delay)))
            echo $now > clock
            [ -f "$1" ] || { echo "Error response from daemon: No such container: $1" >&2; exit 1; }
            tail -n "$tail" "$1" | awk -v since="$since" -v rule=\(rule.rawValue) -v broken="$(cat broken)" '
                broken && NR > broken { exit }
                $1 >= since + 0 || (found && rule == "firstLine") { found = 1; sub(/^[0-9]+ /, ""); print }'
            [ "$(cat broken)" = 0 ] || { echo "Error response from daemon: broken log" >&2; exit 1; }
            """)
            try command("date", "cat '\(root.path)/clock'")
            try set("clock", to: LogScriptChecks.start + 3600)
            try set("delay", to: 0)
            try set("broken", to: 0)
        }

        private func command(_ name: String, _ script: String) throws {
            let file = root.appending(path: "bin/" + name)
            try ("#!/bin/sh\n" + script).write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        /// `clock` is the time of the server, `delay` the seconds that Docker needs for a container,
        /// and `broken` the number of rows after which Docker stops with an error.
        func set(_ name: String, to value: Int) throws {
            try "\(value)".write(to: root.appending(path: name), atomically: true, encoding: .utf8)
        }

        func write(_ rows: [Row], to container: ManagedContainer, replacing: Bool = false) throws {
            let file = root.appending(path: container.id), added = rows.map(\.stored).joined()
            let old = replacing ? "" : (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try (old + added).write(to: file, atomically: true, encoding: .utf8)
        }

        func remove(_ container: ManagedContainer) throws {
            try FileManager.default.removeItem(at: root.appending(path: container.id))
        }

        func connect(_ logs: ContainerLogs, to containers: [ManagedContainer], in shell: String = "/bin/sh", setup: String = "") throws {
            let process = Process()
            output = Pipe()
            text = ""
            hasFrame = false
            try? FileManager.default.removeItem(at: root.appending(path: "next"))
            process.executableURL = URL(filePath: shell)
            process.arguments = ["-c", "PATH='\(root.path)/bin:/usr/bin:/bin'\nsleep() { until rm next 2>/dev/null; do command sleep 0.05; done; }\n\(setup)\n" + (try logs.script(for: containers))]
            process.currentDirectoryURL = root
            process.standardOutput = output
            try process.run()
            self.process = process
        }

        /// The script waits for the test after each frame, so that a slow Mac does not change the result.
        func frame() -> String {
            if hasFrame { try? set("next", to: 1) }
            hasFrame = true
            while true {
                if let end = text.range(of: "\nframe=end\n") {
                    defer { text = String(text[end.upperBound...]) }
                    return String(text[..<end.lowerBound])
                }
                let next = output.fileHandleForReading.availableData
                if next.isEmpty { return "" }
                text += String(decoding: next, as: UTF8.self)
            }
        }

        func scriptEndsAfterDisconnect() throws -> Bool {
            try output.fileHandleForReading.close()
            try set("next", to: 1)
            let deadline = Date(timeIntervalSinceNow: 60)
            while process?.isRunning == true, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            defer { process?.terminate() }
            return process?.isRunning == false
        }
    }

    private static let start = 1_767_225_600

    private static func line(_ number: Int, at nanoseconds: Int? = nil, _ text: String? = nil) -> Row {
        Row(time: nanoseconds ?? number * 1_000, text: text ?? "line \(number)")
    }

    private static var failures = 0

    private static func expect<Value: Equatable>(_ actual: Value, _ expected: Value, _ what: String) {
        guard actual != expected else { return }
        failures += 1
        print("FAIL \(what): expected \(expected), got \(actual)")
    }

    private static func texts(_ logs: ContainerLogs) -> [String] { logs.lines.map(\.text) }

    private static func checkLateLines(_ rule: SinceRule) throws {
        let host = try FakeHost(rule)
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        func read() { logs.append(.init(host.frame(), from: [web])) }

        try host.write([line(1, at: 100), line(2, at: 300), line(3, at: 200)], to: web)
        try host.connect(logs, to: [web])
        read()
        try host.write([line(4, at: 400), line(5, at: 500)], to: web)
        read()
        try host.write([line(6, at: 450), line(7, at: 500), line(8, at: 500)], to: web)
        read()
        read()
        expect(texts(logs), [1, 3, 2, 4, 6, 5, 7, 8].map { "line \($0)" }, "\(rule) lines that are saved in the wrong order")
        expect(logs.lines.contains(where: \.followsGap), false, "\(rule) gap after lines in the wrong order")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")
    }

    private static func checkClock(_ rule: SinceRule) throws {
        let host = try FakeHost(rule), second = 1_000_000_000
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        func read() { logs.append(.init(host.frame(), from: [web, db])) }

        try host.write([line(1, at: 3_600 * second)], to: web)
        try host.write([line(1, at: 3_599 * second, "db 1")], to: db)
        try host.connect(logs, to: [web, db])
        read()
        // The clock was one hour ahead.
        try host.set("clock", to: start + 60)
        try host.write([line(2, at: 60 * second)], to: web)
        try host.write([line(2, at: 59 * second, "db 2")], to: db)
        read()
        expect(texts(logs), ["db 1", "line 1", "db 2", "line 2"], "\(rule) lines after the clock moved back")
        try host.write((3...2_100).map { line($0, at: (60 + $0 / 100) * second + $0) }, to: web)
        read()
        expect(texts(logs).suffix(1_990), (111...2_100).map { "line \($0)" }[...], "\(rule) many lines after the clock moved back")
        expect(logs.lines.contains { $0.text == "line 1" }, false, "\(rule) line from before the clock moved back")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")

        // The clock moves back again while there is no connection, and then passes the time of the last line.
        try host.write([line(2_101, at: 50 * second), line(2_102, at: 200 * second)], to: web)
        try host.set("clock", to: start + 300)
        try host.connect(logs, to: [web, db])
        read()
        expect(texts(logs).suffix(3), ["line 2100", "line 2101", "line 2102"], "\(rule) lines from before a new connection")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")

        // The clock moves back once more, and Docker fails at first in the new connection.
        try host.write([line(2_103, at: 100 * second), line(2_104, at: 350 * second)], to: web)
        try host.set("clock", to: start + 400)
        try host.set("broken", to: 1)
        try host.connect(logs, to: [web, db])
        read()
        expect(logs.failures.count, 2, "\(rule) Docker fails in a new connection")
        try host.set("broken", to: 0)
        read()
        expect(texts(logs).suffix(3), ["line 2102", "line 2103", "line 2104"], "\(rule) lines after Docker failed in a new connection")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")
    }

    /// Docker 23 and older use the time zone of the server for the `local` log driver.
    private static func checkZones(_ rule: SinceRule) throws {
        let host = try FakeHost(rule), second = 1_000_000_000
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        func read() { logs.append(.init(host.frame(), from: [web, db])) }

        try host.write([Row(time: 10 * second, text: "summer", zone: 2), Row(time: 20 * second, text: "winter", zone: 1)], to: web)
        try host.write([line(1, at: 15 * second, "UTC")], to: db)
        try host.connect(logs, to: [web, db])
        read()
        try host.write([Row(time: 58 * 86_400 * second + 5, text: "west", zone: -5)], to: web)
        read()
        expect(texts(logs), ["summer", "UTC", "winter", "west"], "\(rule) order of lines from different time zones")
        expect(logs.lines.map(\.utc), ["2026-01-01T00:00:10.000000000Z", "2026-01-01T00:00:15.000000000Z", "2026-01-01T00:00:20.000000000Z",
                                       "2026-02-28T00:00:00.000000005Z"], "\(rule) times in UTC")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")
    }

    private static func checkFailures(_ rule: SinceRule) throws {
        let host = try FakeHost(rule)
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        func read(from containers: [ManagedContainer]) { logs.append(.init(host.frame(), from: containers)) }

        try host.write((1...20).map { line($0) }, to: web)
        try host.connect(logs, to: [web])
        read(from: [web])
        try host.set("broken", to: 10)
        read(from: [web])
        expect(logs.failures, ["web: broken log"], "\(rule) Docker stops before the last known line")
        try host.write([line(21)], to: web)
        try host.set("broken", to: 0)
        read(from: [web])
        expect(texts(logs), (1...21).map { "line \($0)" }, "\(rule) lines after Docker stopped")
        expect(logs.lines.contains(where: \.followsGap), false, "\(rule) gap after Docker stopped")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")

        // Each container needs 9 seconds, and the limit for all of them is 16.
        let containers = [web, db, cache]
        try host.set("delay", to: 9)
        try host.write([line(1, "db 1")], to: db)
        try host.write([line(0, "cache 1")], to: cache)
        logs = ContainerLogs()
        try host.connect(logs, to: containers)
        read(from: containers)
        expect(logs.failures, ["cache: The other logs took too long."], "\(rule) slow containers")
        read(from: containers)
        expect(logs.failures, ["db: The other logs took too long."], "\(rule) slow containers in the next cycle")
        expect(texts(logs).first, "cache 1", "\(rule) old line of the container that Ranger read last")
        expect(try host.scriptEndsAfterDisconnect(), true, "\(rule) script ends with the connection")
    }

    /// The system can stop a command of the script, for example when the server has no free memory.
    private static func checkStoppedCommand(_ name: String) throws {
        let host = try FakeHost(.firstLine)
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        try host.write([line(1)], to: web)
        try host.connect(logs, to: [web], setup: "\(name)() { if [ -f '\(host.root.path)/stop' ]; then return 137; else command \(name) \"$@\"; fi; }")
        logs.append(.init(host.frame(), from: [web]))
        try host.set("stop", to: 1)
        try host.write([line(2)], to: web)
        while case let frame = host.frame(), !frame.isEmpty { logs.append(.init(frame, from: [web])) }
        expect(try host.scriptEndsAfterDisconnect(), true, "script ends when \(name) stops")
        try host.connect(logs, to: [web])
        logs.append(.init(host.frame(), from: [web]))
        expect(texts(logs), ["line 1", "line 2"], "lines after \(name) stopped")
        expect(try host.scriptEndsAfterDisconnect(), true, "script ends with the connection")
    }

    private static func checkCutAnswer() throws {
        let host = try FakeHost(.firstLine)
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        func read() { logs.append(.init(host.frame(), from: [web])) }
        try host.write([line(1), line(2)], to: web)
        try host.connect(logs, to: [web], setup: "tr() { if [ -f '\(host.root.path)/stop' ]; then rm '\(host.root.path)/stop'; head -n 1; return 137; else command tr \"$@\"; fi; }")
        read()
        try host.set("stop", to: 1)
        read()
        expect(logs.failures, ["web: Docker did not return its logs."], "answer that stops before its end")
        try host.write([line(3)], to: web)
        read()
        expect(texts(logs), ["line 1", "line 2", "line 3"], "lines after an answer that stopped before its end")
        expect(try host.scriptEndsAfterDisconnect(), true, "script ends with the connection")
    }

    static func main() throws {
        func numbered(_ range: ClosedRange<Int>) -> [String] { range.map { "line \($0)" } }

        for (shell, rule) in ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh"].flatMap({ shell in SinceRule.allCases.map { (shell, $0) } }) {
            let host = try FakeHost(rule)
            defer { try? FileManager.default.removeItem(at: host.root) }
            var logs = ContainerLogs()
            func read(from containers: [ManagedContainer]) { logs.append(.init(host.frame(), from: containers)) }

            try host.write((1...250).map { line($0) }, to: web)
            try host.connect(logs, to: [web, db], in: shell)
            read(from: [web, db])
            expect(texts(logs), numbered(51...250), "\(shell) \(rule) first frame")
            expect(logs.failures, ["db: No such container: " + db.id.prefix(12)], "\(shell) \(rule) failure of one container")

            try host.write([line(251, at: 250_000), line(252, at: 249_999), line(253)], to: web)
            read(from: [web, db])
            expect(Set(texts(logs)), Set(numbered(51...253)), "\(shell) \(rule) lines at the boundary")
            expect(logs.lines.count, 203, "\(shell) \(rule) number of lines at the boundary")
            read(from: [web, db])
            expect(logs.lines.count, 203, "\(shell) \(rule) frame without new lines")

            // The log goes on after a restart, and the other container starts to write.
            try host.write([line(254, "started")], to: web)
            try host.write([line(1, at: 1, "ready")], to: db)
            read(from: [web, db])
            expect(texts(logs).last, "started", "\(shell) \(rule) line after a restart")
            expect(logs.lines.first?.text, "ready", "\(shell) \(rule) line of a container that was not there")
            expect(logs.failures, [], "\(shell) \(rule) failure that is over")
            expect(try host.scriptEndsAfterDisconnect(), true, "\(shell) \(rule) script ends with the connection")

            try host.write((255...1200).map { line($0) }, to: web)
            try host.connect(logs, to: [web, db], in: shell, setup: "trap '' PIPE; exec 2>/dev/null")
            read(from: [web, db])
            expect(logs.lines.count, 205 + 946, "\(shell) \(rule) lines after a new connection")
            expect(Set(logs.lines.map(\.text)).count, logs.lines.count, "\(shell) \(rule) no line twice after a new connection")
            expect(logs.lines.contains(where: \.followsGap), false, "\(shell) \(rule) no gap after a new connection")
            expect(try host.scriptEndsAfterDisconnect(), true, "\(shell) \(rule) script that ignores SIGPIPE ends with the connection")
        }

        for rule in SinceRule.allCases {
            try checkLateLines(rule)
            try checkClock(rule)
            try checkZones(rule)
            try checkFailures(rule)
        }

        for command in ["sort", "awk"] { try checkStoppedCommand(command) }
        try checkCutAnswer()

        let host = try FakeHost(.firstLine)
        defer { try? FileManager.default.removeItem(at: host.root) }
        var logs = ContainerLogs()
        func read() -> String {
            let frame = host.frame()
            logs.append(.init(frame, from: [web, db]))
            return frame
        }
        let long = String(repeating: "x", count: 5_000)
        try host.write((1...300).map { line($0, long) }, to: web)
        try host.write([], to: db)
        try host.connect(logs, to: [web, db])
        expect(read().utf8.count < 512 * 1024, true, "size of a first frame of long lines")
        expect(logs.lines.count, 200, "first frame of long lines")
        expect(logs.lines.first?.text.count, 2_001, "length of a long line")
        expect(logs.lines.contains(where: \.followsGap), false, "gap in the first frame")

        try host.write((301...2600).map { line($0) }, to: web)
        _ = read()
        expect(texts(logs), numbered(601...2600), "burst")
        expect(logs.lines.first?.followsGap, true, "gap after a burst")
        expect(logs.hasDroppedLines, true, "older lines after a burst")

        try host.write((1...2100).map { line($0, "db \($0)") }, to: db)
        _ = read()
        try host.write((2601...2610).map { line($0) }, to: web)
        expect(read().contains("skipped"), false, "gap after lines that all fit")
        expect(texts(logs).suffix(10), numbered(2601...2610)[...], "lines after a burst")

        try host.write((2611...3000).map { line($0, long) }, to: web)
        expect(read().utf8.count < 512 * 1024, true, "size of a frame of long lines")
        expect(logs.lines.last?.time, start * 1_000_000_000 + 3_000_000, "newest line of a frame that is too large")
        expect(logs.lines.first(where: \.followsGap) != nil, true, "gap in a frame that is too large")

        // Docker deleted the older lines when it started a new log file.
        try host.write([line(3001)], to: web, replacing: true)
        _ = read()
        expect(logs.lines.last.map { "\($0.text) \($0.followsGap)" }, "line 3001 true", "first line of a new log file")
        try host.remove(web)
        _ = read()
        expect(logs.lines.last?.text, "line 3001", "lines of a removed container")
        expect(logs.failures, ["web: No such container: " + web.id.prefix(12)], "failure of a removed container")
        expect(try host.scriptEndsAfterDisconnect(), true, "script ends with the connection")

        guard failures == 0 else { exit(1) }
        print("Log script checks passed.")
    }
}
