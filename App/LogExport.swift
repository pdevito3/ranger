import Foundation

struct LogExport {
    let title: String
    let lines: [ContainerLogs.Line]
    let namesContainers: Bool
    var namesGaps = true

    private static let folder = FileManager.default.temporaryDirectory.appending(path: "SharedLogs", directoryHint: .isDirectory)

    var text: String {
        lines.map { line in
            (line.followsGap && namesGaps ? ContainerLogs.gap + "\n" : "")
                + [line.utc, namesContainers ? line.container : nil, line.text].compactMap { $0 }.joined(separator: " ")
        }.joined(separator: "\n")
    }

    func fileName(at date: Date, in zone: TimeZone = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = zone
        format.dateFormat = "yyyy-MM-dd HH.mm"
        let name = title.replacing(#/[^\p{L}\p{N}._ -]+/#, with: "-").prefix(60).drop { $0 == "." }
        return "\(name.isEmpty ? "logs" : name) \(format.string(from: date)).log"
    }

    func write(at date: Date = Date()) throws -> URL {
        Self.removeFiles()
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let file = Self.folder.appending(path: fileName(at: date))
        try Data((text + "\n").utf8).write(to: file, options: [.atomic, .completeFileProtection])
        return file
    }

    static func removeFiles() { try? FileManager.default.removeItem(at: folder) }
}
