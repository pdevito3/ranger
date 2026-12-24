import Foundation
import Testing
@testable import Ranger

@Suite(.serialized) struct LogExportTests {
    private func export(title: String = "media", namesContainers: Bool = true) -> LogExport {
        let containers = ["web", "db"].enumerated().map { index, name in
            ManagedContainer(id: "\(index)", name: name, image: name, state: "running")
        }
        var logs = ContainerLogs()
        logs.append(.init("1767225600000000001 0 ready\n1767225600000000002 1 \nmark 0 1767225600000000001 1", from: containers))
        logs.append(.init("1767225609000000001 0 GET  /a\nskipped", from: containers))
        return LogExport(title: title, lines: logs.lines, namesContainers: namesContainers)
    }

    @Test func eachLineHasItsTimeAndContainer() {
        #expect(export().text == """
        2026-01-01T00:00:00.000000001Z web ready
        2026-01-01T00:00:00.000000002Z db \("")
        Some lines were skipped.
        2026-01-01T00:00:09.000000001Z web GET  /a
        """)
    }

    @Test func theLinesOfOneContainerDoNotRepeatItsName() {
        let export = export(namesContainers: false)
        #expect(export.text.hasPrefix("2026-01-01T00:00:00.000000001Z ready\n"))
    }

    @Test func aFileOfOneLineNamesSkippedLinesButACopiedLineDoesNot() {
        let line = "2026-01-01T00:00:09.000000001Z GET  /a", last = Array(export().lines.suffix(1))
        #expect(LogExport(title: "web", lines: last, namesContainers: false).text == "Some lines were skipped.\n" + line)
        #expect(LogExport(title: "web", lines: last, namesContainers: false, namesGaps: false).text == line)
    }

    @Test(arguments: [
        ("jellyfin", "jellyfin"), ("web,db/alias", "web-db-alias"), ("../etc: x", "-etc- x"), (".hidden", "hidden"), ("média 2", "média 2"),
        ("...", "logs"), (String(repeating: "a", count: 300), String(repeating: "a", count: 60))
    ])
    func theFileNameIsSafe(title: String, name: String) throws {
        let date = Date(timeIntervalSince1970: 1_769_868_300), zone = try #require(TimeZone(identifier: "Etc/GMT-1"))
        #expect(export(title: title).fileName(at: date, in: zone) == name + " 2026-01-31 15.05.log")
    }

    @Test func onlyTheLastSharedFileStays() throws {
        let old = try export(title: "old").write(), file = try export().write()
        #expect(try String(contentsOf: file, encoding: .utf8) == export().text + "\n")
        #expect(!FileManager.default.fileExists(atPath: old.path))
        LogExport.removeFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
