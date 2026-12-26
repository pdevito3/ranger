import Foundation

@main
enum SampleScriptChecks {
    private static let memory = """
    MemTotal:       16000000 kB
    MemFree:         1000000 kB
    MemAvailable:    4976000 kB
    Buffers:          200000 kB
    Cached:          5000000 kB
    SwapCached:       900000 kB
    Shmem:            200000 kB
    SReclaimable:     480000 kB
    """
    private static let mounts = #"""
    overlay / overlay rw,upperdir=/volume/data 0 0
    /dev/sda1 /boot ext4 rw 0 0
    /dev/sda3 /volume btrfs rw 0 0
    /dev/loop0 /snap/large squashfs ro 0 0
    /dev/sdb1 /mnt/usb\040disk ext4 rw 0 0
    nas.example:/export /mnt/remote nfs4 rw 0 0
    """#
    private static let fileSystems = """
    overlay 19800000 2178000 17622000 /
    /dev/sda1 1000000 300000 700000 /boot
    /dev/sda3 11718750000 1939453125 9779296875 /volume
    /dev/loop0 90000000000 90000000000 0 /snap/large
    nas.example:/export 90000000000 1 89999999999 /mnt/remote
    tank/films 2500000000 2000000000 500000000 /tank/films
    tank/films@auto 2500000000 2000000000 500000000 /tank/films/.zfs/snapshot/auto
    tank/music 2400000000 1900000000 500000000 /tank/music
    tank/photos 2400000000 1900000000 500000000 /tank/photos
    """

    private struct FakeHost {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        init(memory: String = SampleScriptChecks.memory, mounts: String = SampleScriptChecks.mounts) throws {
            try write(memory, to: "proc/meminfo")
            try write(mounts, to: "proc/mounts")
            try write("5000.25 9000.00", to: "proc/uptime")
            try write("0.42 0.40 0.38 1/900 4242", to: "proc/loadavg")
            try write("cpu  100 0 50 800 50 0 0 0 0 0\ncpu0 100 0 50 800 50 0 0 0 0 0", to: "proc/stat")
            try write("Inter-|\n face |\n  eth0: 1000 0 0 0 0 0 0 0 2000 0", to: "proc/net/dev")
            try write("ID=debian\nPRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\"", to: "etc/os-release")
            try write(fileSystems, to: "filesystems")
            try writeCommand("uname", "echo Linux")
            try writeCommand("docker", "exit 1")
            try writeCommand("df", """
            shift
            echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'
            for path in "$@"; do
                echo "$path" >> '\(root.path)/df-paths'
                awk -v path="$path" '$5==path {print $1, $2, $3, $4, "0%", $5}' '\(root.path)/filesystems'
            done
            """)
        }

        func write(_ text: String, to path: String) throws {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (text + "\n").write(to: file, atomically: true, encoding: .utf8)
        }

        private func writeCommand(_ name: String, _ body: String) throws {
            try write("#!/bin/sh\n" + body, to: "bin/" + name)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "bin/" + name).path)
        }

        static func sample(in shell: String, memory: String = SampleScriptChecks.memory,
                           mounts: String = SampleScriptChecks.mounts) throws -> [String: String] {
            let host = try FakeHost(memory: memory, mounts: mounts)
            defer { try? FileManager.default.removeItem(at: host.root) }
            return try host.run(in: shell, frames: 1).frames[0]
        }

        func run(in shell: String, frames count: Int, setup: String = "") throws -> (frames: [[String: String]], stopped: Bool) {
            // The startup files of zsh can replace PATH, so the script sets it.
            var script = "PATH='\(root.path)/bin:/usr/bin:/bin'\n\(setup)\n" + SSHProbe.script
            for directory in ["/proc/", "/sys/", "/etc/"] {
                script = script.replacingOccurrences(of: directory, with: root.path + directory)
            }
            let process = Process(), output = Pipe()
            process.executableURL = URL(filePath: shell)
            process.arguments = ["-c", script]
            process.standardOutput = output
            try process.run()
            defer { process.terminate() }
            var text = ""
            while text.components(separatedBy: "frame=end\n").count <= count {
                let next = output.fileHandleForReading.availableData
                if next.isEmpty { break }
                text += String(decoding: next, as: UTF8.self)
            }
            try output.fileHandleForReading.close()
            let deadline = Date(timeIntervalSinceNow: 60)
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            let frames = text.components(separatedBy: "frame=end\n").prefix(count).map { frame in
                let lines = frame.split(separator: "\n").map { $0.split(separator: "=", maxSplits: 1) }
                return Dictionary(lines.filter { $0.count == 2 }.map { (String($0[0]), String($0[1])) }) { first, _ in first }
            }
            return (frames, !process.isRunning)
        }
    }

    static func main() throws {
        var failures = 0
        func expect(_ actual: String?, _ expected: String?, _ what: String) {
            guard actual != expected else { return }
            failures += 1
            print("FAIL \(what): expected \(expected ?? "no value"), got \(actual ?? "no value")")
        }
        for shell in ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh"] {
            let host = try FakeHost()
            defer { try? FileManager.default.removeItem(at: host.root) }
            let (frames, stopped) = try host.run(in: shell, frames: 2)
            let sample = frames[1]
            expect(sample["memory"], "59.50", "\(shell) memory without buffers, cache and reclaimable slab")
            expect(sample["memorykb"], "16000000", "\(shell) total memory")
            expect(sample["disk"], "16.55", "\(shell) usage of the largest local file system")
            expect(sample["diskkb"], "11718750000", "\(shell) size of the largest local file system")
            expect(sample["rootdisk"], "11.00", "\(shell) usage of the root file system")
            expect(sample["load"], "0.42", "\(shell) load")
            let paths = try String(contentsOf: host.root.appending(path: "df-paths"), encoding: .utf8)
            expect(paths.contains("/mnt/remote") ? "read" : nil, nil, "\(shell) network mount")
            expect(stopped ? nil : "runs", nil, "\(shell) script after the connection ended")
            let ignoresPipeSignal = try host.run(in: shell, frames: 1, setup: "trap '' PIPE; exec 2>/dev/null")
            expect(ignoresPipeSignal.stopped ? nil : "runs", nil, "\(shell) script that ignores SIGPIPE after the connection ended")
        }
        let host = try FakeHost()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let withDocker = try host.run(in: "/bin/sh", frames: 7, setup: "sleep() { :; }").frames.map { $0["docker"] ?? "none" }
        expect(withDocker.joined(separator: " "), "none unavailable none none none none unavailable", "frames with a Docker section")

        func without(_ fields: String...) -> String {
            memory.split(separator: "\n").filter { line in !fields.contains { line.hasPrefix($0 + ":") } }.joined(separator: "\n")
        }
        expect(try FakeHost.sample(in: "/bin/sh", memory: without("SReclaimable", "Shmem"))["memory"], "61.25", "memory of an older kernel")
        for field in ["MemFree", "Buffers", "Cached"] {
            expect(try FakeHost.sample(in: "/bin/sh", memory: without(field))["memory"], nil, "memory without \(field)")
        }
        let onlyRoot = try FakeHost.sample(in: "/bin/sh", mounts: "overlay / overlay rw 0 0")
        expect(onlyRoot["disk"], "11.00", "usage without a local file system")
        expect(onlyRoot["diskkb"], "19800000", "size without a local file system")
        let smallBoot = try FakeHost.sample(in: "/bin/sh", mounts: "overlay / overlay rw 0 0\n/dev/sda1 /boot ext4 rw 0 0")
        expect(smallBoot["diskkb"], "19800000", "size of a root file system that is larger than the local ones")
        let pool = try FakeHost.sample(in: "/bin/sh", mounts: "overlay / overlay rw 0 0\ntank/data /volume zfs rw 0 0\n/dev/sda1 /boot ext4 rw 0 0")
        expect(pool["disk"], "16.55", "usage of a ZFS file system")
        let datasets = ["films", "music", "photos", "films"].map { "tank/\($0) /tank/\($0) zfs rw 0 0" }
        let snapshot = "tank/films@auto /tank/films/.zfs/snapshot/auto zfs ro 0 0"
        let sharedPool = try FakeHost.sample(in: "/bin/sh", mounts: (datasets + [snapshot]).joined(separator: "\n"))
        expect(sharedPool["disk"], "92.06", "usage of a ZFS pool with several datasets and a snapshot")
        expect(sharedPool["diskkb"], "6300000000", "size of a ZFS pool with several datasets and a snapshot")

        guard failures == 0 else { exit(1) }
        print("Sample script checks passed.")
    }
}
