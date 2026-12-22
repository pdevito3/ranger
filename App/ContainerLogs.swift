import Foundation

struct ContainerLogs: Equatable, Sendable {
    struct Line: Identifiable, Equatable, Sendable {
        let id: Int
        let container: String
        let text: String
    }

    let lines: [Line]
    let failures: [String]

    private static let lineLimit = 200
    private static let byteLimit = 2000

    /// Each output line is `<time> <container number> <text>`, or `failed <container number> <message>`.
    init(_ output: String, names: [String]) throws {
        var lines: [Line] = [], failures: [String] = []
        for (index, row) in output.utf8.split(separator: UInt8(ascii: "\n")).enumerated() {
            let fields = row.split(separator: UInt8(ascii: " "), maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, let number = Int(String(Substring(fields[1]))), names.indices.contains(number) else { continue }
            let text = Self.plain(fields[2])
            if fields[0].elementsEqual("failed".utf8) {
                let reason = text.withoutDaemonPrefix
                failures.append(names[number] + ": " + (reason.isEmpty ? "Docker did not return its logs." : reason))
            } else {
                lines.append(Line(id: index, container: names[number], text: text))
            }
        }
        guard failures.count < names.count || !lines.isEmpty else { throw RangerError(failures.joined(separator: "\n")) }
        self.lines = lines
        self.failures = failures
    }

    func matching(_ query: String) -> [Line] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? lines : lines.filter {
            $0.text.localizedCaseInsensitiveContains(text) || $0.container.localizedCaseInsensitiveContains(text)
        }
    }

    private static func plain(_ bytes: Substring.UTF8View) -> String {
        let text = String(Substring(bytes))
            .replacing("\u{FFFD}…", with: "…")
            .replacing(#/\x{1B}(?:\[[0-?]*[ -/]*[@-~]?|\][^\x{07}\x{1B}]*(?:\x{07}|\x{1B}\\)?|[ -/]*[0-~]?)/#.matchingSemantics(.unicodeScalar), with: "")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\t" || $0.properties.generalCategory != .control }))
    }

    /// The server does the merge and cuts each line, so the answer stays below the SSH response limit for any log.
    /// A line shows only the text after its last carriage return, as a terminal does.
    static func script(ids: [String]) throws -> String {
        """
        # ranger-logs-v1
        \(SSHProbe.shell)
        number=0
        for id in \(try SSHProbe.arguments(ids)); do
            { docker_within 8 logs --timestamps --tail \(lineLimit) "$id" 2>&1 || printf '\\nranger-log-failed\\n'; } |
                tr -d '\\000' | awk -v number="$number" '
                    $0 == "ranger-log-failed" { failed = 1; next }
                    {
                        sub(/\\r+$/, "")
                        text = $0
                        if (match($0, /^[0-9]+-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z /)) {
                            time = substr($0, 1, RLENGTH - 1)
                            text = substr($0, RLENGTH + 1)
                        } else if (text != "") message = text
                        sub(/.*\\r/, "", text)
                        if (length(text) > \(byteLimit)) text = substr(text, 1, \(byteLimit)) "\\342\\200\\246"
                        if (time != "") print time, number, text
                    }
                    END { if (failed) print "failed", number, substr(message, 1, 300) }'
            number=$((number + 1))
        done | sort -s -k1,1 | tail -n \(lineLimit)
        """
    }
}
