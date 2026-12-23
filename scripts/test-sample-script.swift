import Foundation

/// Runs the real sample script in each common shell against a synthetic Linux host.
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

        /// Returns the output up to the end of the first frame, or all of it when the script stops by itself.
        func sample(in shell: String) throws -> [String: String] {
            // The startup files of zsh can replace PATH, so the script sets it.
            var script = "PATH='\(root.path)/bin:/usr/bin:/bin'\n" + SSHProbe.script
            for directory in ["/proc/", "/sys/", "/etc/"] {
                script = script.replacingOccurrences(of: directory, with: root.path + directory)
            }
            let process = Process(), output = Pipe()
            process.executableURL = URL(filePath: shell)
            process.arguments = ["-c", script]
            process.standardOutput = output
            try process.run()
            defer { process.terminate() }
            var data = Data()
            while !String(decoding: data, as: UTF8.self).contains("frame=end\n") {
                let next = output.fileHandleForReading.availableData
                if next.isEmpty { break }
                data += next
            }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.split(separator: "=", maxSplits: 1) }
            return Dictionary(lines.filter { $0.count == 2 }.map { (String($0[0]), String($0[1])) }) { first, _ in first }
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
            let sample = try host.sample(in: shell)
            expect(sample["memory"], "59.50", "\(shell) memory without buffers, cache and reclaimable slab")
            expect(sample["memorykb"], "16000000", "\(shell) total memory")
            expect(sample["disk"], "16.55", "\(shell) usage of the largest local file system")
            expect(sample["diskkb"], "11718750000", "\(shell) size of the largest local file system")
            expect(sample["load"], "0.42", "\(shell) load")
            let paths = try String(contentsOf: host.root.appending(path: "df-paths"), encoding: .utf8)
            expect(paths.contains("/mnt/remote") ? "read" : nil, nil, "\(shell) network mount")
        }
        guard failures == 0 else { exit(1) }
        print("Sample script checks passed.")
    }
}
