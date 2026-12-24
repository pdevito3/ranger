import Foundation

struct ContainerLogs: Equatable, Sendable {
    struct Line: Identifiable, Equatable, Sendable {
        fileprivate(set) var id: Int
        /// Nanoseconds since 1970, as a `Date` is not exact enough.
        let time: Int
        let container: String
        let text: String
        fileprivate(set) var followsGap = false

        var utc: String {
            let (seconds, nanoseconds) = time.quotientAndRemainder(dividingBy: ContainerLogs.second)
            return Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601).dropLast() + String(format: ".%09dZ", nanoseconds)
        }
    }

    /// The last line that Docker returned. Docker keeps the order of the lines, so all lines after this one are new.
    /// More than one line can have its time. `place` is 1 for the first of them.
    fileprivate struct Mark: Equatable, Sendable {
        let time: Int
        let place: Int

        init?(_ text: Substring) {
            let fields = text.split(separator: " ").map { Int($0) }
            guard fields.count == 2, let time = fields[0], let place = fields[1], time >= 0, place >= 0 else { return nil }
            self.time = time
            self.place = place
        }
    }

    struct Frame: Sendable {
        fileprivate let lines: [Line]
        fileprivate let failures: [String]
        fileprivate let marks: [String: Mark]
        fileprivate let isIncomplete: Bool

        init(_ output: String, from containers: [ManagedContainer]) {
            var lines: [Line] = [], failures: [Int: String] = [:], marks: [String: Mark] = [:], isIncomplete = false
            for row in output.utf8.split(separator: UInt8(ascii: "\n")) {
                let fields = row.split(separator: UInt8(ascii: " "), maxSplits: 2, omittingEmptySubsequences: false)
                let kind = String(Substring(fields[0]))
                if kind == "skipped" { isIncomplete = true }
                guard fields.count == 3, let number = Int(String(Substring(fields[1]))), containers.indices.contains(number) else { continue }
                let container = containers[number]
                switch kind {
                case "mark":
                    marks[container.id] = Mark(Substring(fields[2]))
                case "failed":
                    let reason = ContainerLogs.plain(fields[2]).withoutDaemonPrefix.replacing(container.id, with: container.id.prefix(12))
                    failures[number] = container.name + ": " + (reason.isEmpty ? "Docker did not return its logs." : reason)
                default:
                    guard let time = Int(kind) else { continue }
                    lines.append(Line(id: lines.count, time: time, container: container.name, text: ContainerLogs.plain(fields[2])))
                }
            }
            self.lines = lines
            self.failures = failures.sorted { $0.key < $1.key }.map(\.value)
            self.marks = marks
            self.isIncomplete = isIncomplete
        }
    }

    static let gap = "Some lines were skipped."
    static let limit = 2000
    /// Dropping older lines moves the text, so more lines stay while the user reads them.
    static let limitWhileReading = 10_000
    private static let firstLimit = 200
    private static let lineBytes = 2000
    private static let frameBytes = 480_000
    private static let secondsForAllContainers = 16
    /// Docker can return a line this much later than a newer line. This is longer than one cycle of the script.
    private static let longestDelay = 30
    private static let second = 1_000_000_000
    private static let terminalCode = #/\x{1B}(?:\[[0-?]*[ -/]*[@-~]?|\][^\x{07}\x{1B}]*(?:\x{07}|\x{1B}\\)?|[ -/]*[0-~]?)/#.matchingSemantics(.unicodeScalar)

    private(set) var lines: [Line] = []
    private(set) var failures: [String] = []
    private(set) var hasDroppedLines = false
    private var marks: [String: Mark] = [:]
    private var nextID = 0

    mutating func append(_ frame: Frame, limit: Int = Self.limit) {
        let firstID = nextID
        failures = frame.failures
        for var line in frame.lines {
            line.id = nextID
            line.followsGap = line.id == firstID && frame.isIncomplete && !marks.isEmpty
            nextID += 1
            // A much older line comes from a clock that moved back, so it stays at the end.
            var index = lines.endIndex
            while index > 0, (1..<Self.longestDelay * Self.second).contains(lines[index - 1].time - line.time) { index -= 1 }
            lines.insert(line, at: index)
        }
        if lines.count > limit {
            lines.removeFirst(lines.count - limit)
            hasDroppedLines = true
        }
        marks.merge(frame.marks) { $1 }
    }

    func matching(_ query: String) -> [Line] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return lines }
        var shown: [Line] = [], followsGap = false
        for var line in lines {
            followsGap = followsGap || line.followsGap
            guard line.text.localizedCaseInsensitiveContains(text) || line.container.localizedCaseInsensitiveContains(text) else { continue }
            line.followsGap = followsGap
            followsGap = false
            shown.append(line)
        }
        return shown
    }

    private static func plain(_ bytes: Substring.UTF8View) -> String {
        let text = String(Substring(bytes))
            .replacing("\u{FFFD}…", with: "…")
            .replacing(terminalCode, with: "")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\t" || $0.properties.generalCategory != .control }))
    }

    /// `docker logs --follow` ends when its container restarts, so the script asks again every 2 seconds.
    /// `--since` only makes the answers shorter. Docker 19.03 to 23 compares each line with it, and later versions only the first lines.
    /// It can hide new lines when the clock moved back, so the first cycle and a last line from the future do not use it.
    func script(for containers: [ManagedContainer]) throws -> String {
        let ids = containers.map(\.id)
        let arguments = try SSHProbe.arguments(ids)
        let known = ids.map { marks[$0] }
        let logs = ids.indices.map { index in "\(index),\(ids[index])," + (known[index].map { "\($0.time),\($0.place)" } ?? "-,0") }
        return """
        # ranger-logs-v2
        \(SSHProbe.shell)
        ids='\(arguments)'
        logs='\(logs.joined(separator: " "))'
        limit=\(known.contains { $0 != nil } ? Self.limit : Self.firstLimit)
        is_first_cycle=1
        read_log() {
            since=
            tail=\(Self.limit)
            [ "$3" != - ] || tail=\(Self.firstLimit)
            last_second=${3%?????????}
            if [ -z "$is_first_cycle" ] && [ "$4" -gt 0 ] && [ "$last_second" -le "$(date +%s)" ]; then
                since="--since $((last_second - \(Self.longestDelay)))"
            fi
            { docker_within 8 logs --timestamps --tail "$tail" $since "$2" 2>&1 || printf '\\nranger-log-failed\\n'; } |
                tr -d '\\000' | awk -v number="$1" -v last="$3" -v place="$4" -v tail="$tail" '
                    function nanoseconds(stamp, year, month, days, offset, minutes) {
                        year = substr(stamp, 1, 4)
                        month = substr(stamp, 6, 2) + 0
                        if (month < 3) { year--; month += 12 }
                        days = 365 * year + int(year / 4) - int(year / 100) + int(year / 400) + int((153 * month - 457) / 5) + substr(stamp, 9, 2) - 719469
                        offset = substr(stamp, 31, 2) * 60 + substr(stamp, 34, 2)
                        if (substr(stamp, 30, 1) == "-") offset = -offset
                        minutes = days * 1440 + substr(stamp, 12, 2) * 60 + substr(stamp, 15, 2) - offset
                        return sprintf("%.0f", minutes * 60 + substr(stamp, 18, 2)) substr(stamp, 21, 9)
                    }
                    BEGIN { found = place == 0 }
                    $0 == "ranger-log-failed" { failed = 1; next }
                    !match($0, /^[0-9]+-[0-9][0-9]-[0-9][0-9]T[0-9:.]+(Z|[-+][0-9][0-9]:[0-9][0-9]) /) {
                        if ($0 != "") message = $0
                        next
                    }
                    {
                        time = nanoseconds(substr($0, 1, RLENGTH - 1))
                        if (++count[time] <= place && time == last) { found = 1; new = 0; next }
                        parts_count = split(substr($0, RLENGTH + 1), parts, "\\r")
                        while (parts_count > 1 && parts[parts_count] == "") parts_count--
                        text = parts[parts_count]
                        if (length(text) > \(Self.lineBytes)) text = substr(text, 1, \(Self.lineBytes)) "\\342\\200\\246"
                        times[++new] = time
                        texts[new] = text
                    }
                    END {
                        if (failed) print "failed", number, substr(message, 1, 300)
                        if (failed && !found) new = 0
                        if (new && last != "-" && (!found || new >= tail)) print "skipped"
                        for (row = 1; row <= new; row++) {
                            if (times[row] > newest) newest = times[row]
                            print newest, times[row], number, texts[row]
                        }
                        if (new) { last = time; place = count[time] }
                        if (last == "-" && !failed) last = 0
                        print "mark", number, last, place
                    }'
        }
        read_logs() {
            started=$(date +%s)
            for log in $logs; do
                IFS=,
                set -- $log
                unset IFS
                if [ $(($(date +%s) - started)) -ge \(Self.secondsForAllContainers) ]; then
                    printf 'failed %s The other logs took too long.\\nmark %s %s %s\\n' "$1" "$1" "$3" "$4"
                else
                    read_log "$@"
                fi
            done | sort -s -k1,1 | awk -v limit="$limit" '
                !/^[0-9]/ { print; next }
                {
                    sub(/^[0-9]+ /, "")
                    rows[++newest] = $0
                    bytes += length($0) + 1
                    while (newest - oldest > limit || bytes > \(Self.frameBytes)) {
                        bytes -= length(rows[++oldest]) + 1
                        delete rows[oldest]
                        cut = 1
                    }
                }
                END {
                    if (cut) print "skipped"
                    while (oldest < newest) print rows[++oldest]
                }'
        }
        while :; do
            rows=$(read_logs)
            printf '%s\\nframe=end\\n' "$rows" || exit
            # The next cycle starts at the next container, so that slow containers do not always stop the same ones.
            logs=$(printf '%s\\n' "$rows" | awk -v ids="$ids" '
                BEGIN { split(ids, id, " ") }
                $1 == "mark" {
                    log_state = $2 "," id[$2 + 1] "," $3 "," $4
                    if (first == "") first = log_state
                    else print log_state
                }
                END { print first }')
            limit=\(Self.limit)
            is_first_cycle=
            sleep 2
        done
        """
    }
}
