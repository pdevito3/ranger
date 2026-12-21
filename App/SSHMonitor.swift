import Foundation

enum SSHMonitor {
    static func sample(url: URL, password: String, fingerprint: String) async throws -> (Reading, [ManagedContainer], String?) {
        let output = try await SSHConnection.run(probe, url: url, password: password, fingerprint: fingerprint)
        var fields: [String: String] = [:]
        var containers: [ManagedContainer] = []
        var invalidList = false
        for line in output.split(separator: "\n") {
            if line.first == "{" {
                do {
                    let row = try JSONDecoder().decode(DockerRow.self, from: Data(line.utf8))
                    guard validContainerID(row.ID) else { throw RangerError("Invalid Docker container ID.") }
                    containers.append(ManagedContainer(id: row.ID, name: row.Names, image: row.Image, state: row.State, status: row.Status))
                } catch {
                    invalidList = true
                }
            } else if let separator = line.firstIndex(of: "=") {
                fields[String(line[..<separator])] = String(line[line.index(after: separator)...])
            }
        }
        func number(_ name: String, within range: ClosedRange<Double>) -> Double? {
            guard let text = fields[name], let value = Double(text), range.contains(value) else { return nil }
            return value
        }
        guard let timestamp = number("timestamp", within: 1...Double.greatestFiniteMagnitude) else {
            throw RangerError("The SSH server did not return a Linux sample.")
        }
        let reading = Reading(timestamp: timestamp, temperature: number("temperature", within: -50...200),
                              memoryPercent: number("memory", within: 0...100), diskPercent: number("disk", within: 0...100),
                              load: number("load", within: 0...Double.greatestFiniteMagnitude), freshFor: nil)
        guard fields["docker"] == "ok", !invalidList else {
            return (reading, [], "Docker is unavailable or this SSH account cannot list containers.")
        }
        return (reading, containers, nil)
    }

    static func command(_ action: String, id: String, url: URL, password: String, fingerprint: String) async throws {
        guard ["start", "stop", "restart"].contains(action), validContainerID(id) else {
            throw RangerError("Invalid Docker command or container ID.")
        }
        _ = try await SSHConnection.run("docker \(action) \(id)", url: url, password: password, fingerprint: fingerprint)
    }

    private struct DockerRow: Decodable {
        let ID, Names, Image, State: String
        let Status: String?
    }

    private static func validContainerID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static let probe = #"""
    # ranger-sample-v1
    export LC_ALL=C
    [ "$(uname -s)" = Linux ] && [ -r /proc/meminfo ] || exit 1
    printf 'timestamp=%s\n' "$(date +%s)"
    awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2; found=1} END {if (t>0 && found) printf "memory=%.2f\n",100*(1-a/t)}' /proc/meminfo
    df -Pk / | awk 'NR==2 && $3+$4>0 {printf "disk=%.2f\n",100*$3/($3+$4)}'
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
    if command -v timeout >/dev/null 2>&1; then set -- timeout 5 docker; else set -- docker; fi
    if "$@" ps -a --no-trunc --format '{{json .}}' 2>/dev/null; then echo docker=ok; else echo docker=unavailable; fi
    """#
}
