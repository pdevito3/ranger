import Foundation

struct ServerSample: Equatable, Sendable {
    let reading: Reading
    let system: SystemInfo
    let containers: [ManagedContainer]
    let containersError: String?
}

struct LiveSamples {
    private var counters: Counters?
    private var details = ServerDetails([:], rows: nil, usage: [:])

    mutating func consume(_ frame: String) throws -> ServerSample? {
        var fields: [String: String] = [:]
        var rows: [DockerRow] = []
        var usage: [String: ContainerUsage] = [:]
        var invalidList = false
        for line in frame.split(whereSeparator: \.isNewline) {
            if line.first == "{" {
                if let row = try? JSONDecoder().decode(DockerRow.self, from: Data(line.utf8)), SSHProbe.isContainerID(row.ID) {
                    rows.append(row)
                } else {
                    invalidList = true
                }
            } else if let separator = line.firstIndex(of: "=") {
                let name = String(line[..<separator]), value = String(line[line.index(after: separator)...])
                if name == "stats" {
                    if let row = ContainerUsage(value) { usage[row.id] = row }
                } else {
                    fields[name] = value
                }
            }
        }
        func number(_ name: String, within range: ClosedRange<Double> = 0...Double.greatestFiniteMagnitude) -> Double? {
            SSHProbe.number(fields[name], within: range)
        }
        guard let timestamp = number("timestamp", within: 1...Double.greatestFiniteMagnitude) else {
            throw RangerError("The SSH server did not return a Linux sample.")
        }
        if let docker = fields["docker"] {
            details = ServerDetails(fields, rows: docker == "ok" && !invalidList ? rows : nil, usage: usage)
        }
        let current = Counters(fields)
        defer { counters = current }
        guard let counters else { return nil }
        let rates = CounterRates(before: counters, after: current,
                                 physicalInterfaces: Set((fields["physical"] ?? "").split(separator: " ").map(String.init)))
        let reading = Reading(timestamp: timestamp, temperature: number("temperature", within: -50...200),
                              memoryPercent: number("memory", within: 0...100), diskPercent: number("disk", within: 0...100),
                              load: number("load"), freshFor: nil, cpuPercent: rates.cpuPercent,
                              network: rates.network, diskIO: rates.diskIO, rootDiskPercent: number("rootdisk", within: 0...100))
        let system = SystemInfo(osID: details.osID, osName: details.osName, cores: details.cores,
                                memoryBytes: SSHProbe.serverMemory(fields), diskBytes: number("diskkb").map { $0 * 1024 },
                                uptimeSeconds: number("uptime", within: 0...1e11), dockerVersion: details.dockerVersion,
                                imageCount: details.imageCount)
        return ServerSample(reading: reading, system: system, containers: details.containers ?? [],
                            containersError: details.containers == nil ? "Docker is unavailable or this SSH account cannot list containers." : nil)
    }
}

private struct ServerDetails {
    let osID, osName, dockerVersion: String?
    let cores, imageCount: Int?
    let containers: [ManagedContainer]?

    init(_ fields: [String: String], rows: [DockerRow]?, usage: [String: ContainerUsage]) {
        osID = fields["os.ID"].map(SSHProbe.unquoted)
        osName = fields["os.PRETTY_NAME"].map(SSHProbe.unquoted)
        dockerVersion = fields["dockerversion"].flatMap { $0.isEmpty ? nil : $0 }
        cores = SSHProbe.number(fields["cores"], within: 1...100_000).map { Int($0) }
        imageCount = SSHProbe.number(fields["images"], within: 0...1_000_000).map { Int($0) }
        let serverMemory = SSHProbe.serverMemory(fields)
        containers = rows?.map { SSHProbe.container($0, usage: usage[$0.ID], serverMemory: serverMemory) }
    }
}

private struct DockerRow: Decodable {
    let ID, Names, Image, State: String
    let Status, Ports, Labels: String?
}

private struct ContainerUsage {
    let id: String
    let cpuPercent: Double?
    let memoryBytes: Double?
    private let memoryLimitBytes: Double?

    /// Reads `<id> 1.25% 312.4MiB / 7.6GiB`. Docker prints `--` for a value it does not have,
    /// and `0B / 0B` when the kernel does not account for container memory.
    init?(_ text: String) {
        let words = text.split(separator: " ")
        guard words.count >= 3 else { return nil }
        id = String(words[0])
        cpuPercent = words[1].hasSuffix("%") ? SSHProbe.number(String(words[1].dropLast()), within: 0...Double.greatestFiniteMagnitude) : nil
        memoryBytes = words.last == "0B" ? nil : SSHProbe.bytes(words[2])
        memoryLimitBytes = words.last == "0B" ? nil : words.last.flatMap(SSHProbe.bytes)
    }

    /// Without a limit, Docker prints the memory of the server, rounded to four digits.
    func memoryLimit(serverMemory: Double?) -> Double? {
        guard let memoryLimitBytes, let serverMemory, memoryLimitBytes < serverMemory * 0.999 else { return nil }
        return memoryLimitBytes
    }
}

enum SSHProbe {
    fileprivate static func number(_ text: String?, within range: ClosedRange<Double>) -> Double? {
        guard let text, let value = Double(text), range.contains(value) else { return nil }
        return value
    }

    fileprivate static func serverMemory(_ fields: [String: String]) -> Double? {
        number(fields["memorykb"], within: 0...Double.greatestFiniteMagnitude).map { $0 * 1024 }
    }

    static func isContainerID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func arguments(_ containerIDs: [String]) throws -> String {
        guard !containerIDs.isEmpty, containerIDs.allSatisfy(isContainerID) else { throw RangerError("Invalid container ID.") }
        return containerIDs.joined(separator: " ")
    }

    static func bytes(_ text: some StringProtocol) -> Double? {
        let unit = text.drop { $0.isNumber || $0 == "." }
        let scales = ["B": 1, "kB": 1e3, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12,
                      "KiB": 1024, "MiB": 1_048_576, "GiB": 1_073_741_824, "TiB": 1_099_511_627_776]
        guard let scale = scales[String(unit)], let value = Double(text.dropLast(unit.count)) else { return nil }
        return value * scale
    }

    fileprivate static func container(_ row: DockerRow, usage: ContainerUsage?, serverMemory: Double?) -> ManagedContainer {
        let labels = labels(row.Labels ?? ""), compose = { labels["com.docker.compose." + $0] }
        return ManagedContainer(id: row.ID, name: row.Names, image: row.Image, state: row.State, status: row.Status,
                                ports: publishedPorts(row.Ports ?? ""), project: compose("project"), service: compose("service"),
                                composeFile: compose("project.config_files"),
                                composeDirectory: compose("project.working_dir"), composeEnvironmentFile: compose("project.environment_file"),
                                isOneOff: compose("oneoff").map { $0 == "True" },
                                cpuPercent: usage?.cpuPercent, memoryBytes: usage?.memoryBytes,
                                memoryLimitBytes: usage?.memoryLimit(serverMemory: serverMemory),
                                isAlertSender: labels["ranger.sender"].map { $0 == "1" })
    }

    /// Docker joins labels with commas and does not escape commas inside a value,
    /// so a part without `=` continues the value before it.
    private static func labels(_ text: String) -> [String: String] {
        var labels: [String: String] = [:]
        var current: String?
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            if !part.hasPrefix("/"), let separator = part.firstIndex(of: "=") {
                let name = String(part[..<separator])
                current = name
                labels[name] = String(part[part.index(after: separator)...])
            } else if let current {
                labels[current, default: ""] += "," + part
            }
        }
        return labels.filter { !$0.value.isEmpty }
    }

    /// Reads `0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 443/tcp`. Ports that are only exposed have no arrow.
    private static func publishedPorts(_ text: String) -> [PublishedPort] {
        var ports: [PublishedPort] = []
        for entry in text.components(separatedBy: ", ") {
            guard let arrow = entry.range(of: "->") else { continue }
            let target = entry[arrow.upperBound...].split(separator: "/")
            guard let host = entry[..<arrow.lowerBound].split(separator: ":").last, let inside = target.first else { continue }
            let port = PublishedPort(host: String(host), container: String(inside), transport: target.dropFirst().first.map(String.init) ?? "tcp")
            if !ports.contains(port) { ports.append(port) }
        }
        return ports.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    fileprivate static func unquoted(_ text: String) -> String {
        guard text.count >= 2, let quote = text.first, "\"'".contains(quote), text.last == quote else { return text }
        return String(text.dropFirst().dropLast())
    }

    static let shell = #"""
    [ -z "${ZSH_VERSION:-}" ] || emulate sh
    export LC_ALL=C
    docker_within() {
        seconds=$1
        shift
        if command -v timeout >/dev/null 2>&1; then timeout "$seconds" docker "$@"; else docker "$@"; fi
    }
    """#

    static let script = #"""
    # ranger-sample-v1
    \#(shell)
    [ "$(uname -s)" = Linux ] && [ -r /proc/meminfo ] || exit 1
    readings() {
        physical=
        for device in /sys/class/net/*/device; do
            [ -e "$device" ] || continue
            device=${device%/device}
            physical="$physical ${device##*/}"
        done
        printf 'physical=%s\n' "$physical"
        awk '{print "uptime=" $1}' /proc/uptime
        awk '$1=="cpu" {sub(/^cpu +/, ""); print "cpu=" $0; exit}' /proc/stat
        awk 'NR>2 {sub(/:/, " "); print "net." $1 "=" $2 " " $10}' /proc/net/dev
        for disk in /sys/block/*; do
            [ -e "$disk/device" ] && awk -v name="${disk##*/}" '{print "disk." name "=" $3 " " $7}' "$disk/stat"
        done
        awk '{kb[$1]=$2} END {
            total=kb["MemTotal:"]
            if (total<=0) exit
            print "memorykb=" total
            if (("MemFree:" in kb) && ("Buffers:" in kb) && ("Cached:" in kb))
                printf "memory=%.2f\n", 100*(total-kb["MemFree:"]-kb["Buffers:"]-kb["Cached:"]-kb["SReclaimable:"]+kb["Shmem:"])/total
        }' /proc/meminfo
        # A dead network mount can block df, so df reads only the root and the local file systems.
        local_mounts=$(awk '($1 ~ "^/dev/" && $1 !~ "^/dev/loop" || $3=="zfs" && $1 !~ /@/) && $1 $2 !~ /\\/ {print $2}' /proc/mounts)
        { set -f; df -Pk / $local_mounts 2>/dev/null; } | awk '
            NR>1 && $3+$4>0 {
                if (NR==2) printf "rootdisk=%.2f\n", 100*$3/($3+$4)
                if ($2>size) {size=$2; percent=100*$3/($3+$4)}
            }
            # The datasets of a ZFS pool share its free space, and df counts that space in each of them.
            NR>2 && $1 !~ "^/dev/" && !seen[$1]++ {
                pool=$1
                sub("/.*", "", pool)
                used[pool]+=$3
                if ($4>free[pool]) free[pool]=$4
                total=used[pool]+free[pool]
                if (total>size) {size=total; percent=100*used[pool]/total}
            }
            END {if (size>0) printf "diskkb=%s\ndisk=%.2f\n", size, percent}'
        awk 'NR==1 {print "load=" $1}' /proc/loadavg
        {
            for chip in /sys/class/hwmon/hwmon*; do
                [ -r "$chip/name" ] || continue
                case "$(cat "$chip/name")" in
                    coretemp|k10temp|zenpower|cpu_thermal) cat "$chip"/temp*_input 2>/dev/null ;;
                esac
            done
            for zone in /sys/class/thermal/thermal_zone*; do
                [ -r "$zone/type" ] || continue
                case "$(tr '[:upper:]' '[:lower:]' < "$zone/type")" in
                    *cpu*|*soc*|*x86_pkg*) cat "$zone/temp" 2>/dev/null ;;
                esac
            done
        } | awk '/^-?[0-9]+$/ && $1>=-50000 && $1<=200000 {if (!seen || $1+0>t) t=$1+0; seen=1} END {if(seen) print "temperature=" t/1000}'
    }
    details() {
        for file in /etc/os-release /usr/lib/os-release; do
            [ -r "$file" ] || continue
            sed -n -e 's/^ID=/os.ID=/p' -e 's/^PRETTY_NAME=/os.PRETTY_NAME=/p' "$file"
            break
        done
        printf 'cores=%s\n' "$(grep -c '^cpu[0-9]' /proc/stat)"
        if docker_within 5 ps -a --no-trunc --format '{{json .}}' 2>/dev/null; then
            echo docker=ok
            version=$(docker_within 2 version --format '{{.Server.Version}}' 2>/dev/null) && printf 'dockerversion=%s\n' "$version"
            # Docker 29 lists untagged images only on request.
            images=$(docker_within 3 image ls -q --no-trunc 2>/dev/null && docker_within 3 image ls -q --no-trunc --filter dangling=true 2>/dev/null) &&
                printf '%s\n' "$images" | awk 'NF && !seen[$1]++ {count++} END {print "images=" count+0}'
            docker_within 5 stats --no-stream --no-trunc --format 'stats={{.ID}} {{.CPUPerc}} {{.MemUsage}}' 2>/dev/null
        else
            echo docker=unavailable
        fi
    }
    tick=0
    while printf 'timestamp=%s\n' "$(date +%s)"; do
        sleep 2 >/dev/null 2>&1 &
        readings
        echo frame=end
        [ $((tick % 5)) -ne 0 ] || details
        tick=$((tick + 1))
        wait
    done
    """#
}

private struct Counters {
    let uptime: Double?
    let cpu: [Double]
    let interfaces: [String: Throughput]
    let disks: [String: Throughput]

    init(_ fields: [String: String]) {
        func numbers(_ text: String) -> [Double] { text.split(separator: " ").compactMap { Double($0) } }
        func pairs(_ prefix: String) -> [String: Throughput] {
            Dictionary(uniqueKeysWithValues: fields.compactMap { name, text in
                let values = numbers(text)
                guard name.hasPrefix(prefix), values.count == 2 else { return nil }
                return (String(name.dropFirst(prefix.count)), Throughput(down: values[0], up: values[1]))
            })
        }
        uptime = fields["uptime"].flatMap(Double.init)
        cpu = Array(numbers(fields["cpu"] ?? "").prefix(8))
        interfaces = pairs("net.")
        disks = pairs("disk.")
    }
}

private struct CounterRates {
    let cpuPercent: Double?
    let network: Throughput?
    let diskIO: Throughput?

    init(before: Counters, after: Counters, physicalInterfaces: Set<String>) {
        cpuPercent = Self.cpuPercent(before.cpu, after.cpu)
        guard let start = before.uptime, let end = after.uptime, end > start else {
            network = nil
            diskIO = nil
            return
        }
        let seconds = end - start
        let counted: (String) -> Bool = physicalInterfaces.isEmpty ? { !Self.isVirtual($0) } : physicalInterfaces.contains
        network = Self.rate(before.interfaces.filter { counted($0.key) }, after.interfaces, unit: 1, seconds: seconds)
        let showsHostDisks = physicalInterfaces.isEmpty
        diskIO = showsHostDisks ? nil : Self.rate(before.disks, after.disks, unit: 512, seconds: seconds)
    }

    /// The fields are user, nice, system, idle, iowait, irq, softirq, steal. User time already includes guest time.
    private static func cpuPercent(_ before: [Double], _ after: [Double]) -> Double? {
        guard before.count == after.count, after.count >= 5 else { return nil }
        let total = after.reduce(0, +) - before.reduce(0, +)
        let idle = after[3] + after[4] - before[3] - before[4]
        guard total > 0, idle >= 0, idle <= total else { return nil }
        return 100 * (total - idle) / total
    }

    private static func rate(_ before: [String: Throughput], _ after: [String: Throughput], unit: Double, seconds: Double) -> Throughput? {
        let deltas = before.compactMap { name, start in
            after[name].map { Throughput(down: $0.down - start.down, up: $0.up - start.up) }
        }
        guard !deltas.isEmpty, deltas.allSatisfy({ $0.down >= 0 && $0.up >= 0 }) else { return nil }
        return Throughput(down: deltas.map(\.down).reduce(0, +) * unit / seconds, up: deltas.map(\.up).reduce(0, +) * unit / seconds)
    }

    private static func isVirtual(_ interface: String) -> Bool {
        interface == "lo" || ["veth", "br", "docker", "tailscale", "tun", "wg"].contains { interface.hasPrefix($0) }
    }
}
