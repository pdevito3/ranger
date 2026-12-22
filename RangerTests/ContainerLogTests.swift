import Testing
@testable import Ranger

struct ContainerLogTests {
    private func logs(_ rows: String..., names: [String] = ["web", "db"]) throws -> ContainerLogs {
        try ContainerLogs(rows.joined(separator: "\n"), names: names)
    }

    @Test func linesKeepTheirContainerAndOrder() throws {
        let logs = try logs("2026-01-01T00:00:00.000000001Z 1 ready", "2026-01-01T00:00:00.000000002Z 0 GET  /a b", "2026-01-01T00:00:00.000000003Z 0 ")
        #expect(logs.lines.map(\.container) == ["db", "web", "web"])
        #expect(logs.lines.map(\.text) == ["ready", "GET  /a b", ""])
        #expect(logs.matching("get").count == 1 && logs.matching("DB").count == 1 && logs.matching(" ").count == 3)
    }

    @Test(arguments: [
        ("\u{1B}[1;31mred\u{1B}[0m text", "red text"), ("\u{1B}]0;title\u{07}shell", "shell"), ("\u{1B}(Bplain", "plain"),
        ("cut \u{1B}[3…", "cut …"), ("a\tb\u{08}\u{0}", "a\tb"), ("bad \u{FFFD} byte", "bad \u{FFFD} byte"), ("half \u{FFFD}…", "half …"),
        ("next\u{2028}line \u{1F1FA}\u{1F1F8}", "next\u{2028}line \u{1F1FA}\u{1F1F8}")
    ])
    func terminalCodesAreRemoved(raw: String, shown: String) throws {
        #expect(try logs("2026-01-01T00:00:00.000000001Z 0 " + raw).lines.map(\.text) == [shown])
    }

    @Test func oneUnreadableContainerDoesNotHideTheOthers() throws {
        let failure = "failed 1 Error response from daemon: configured logging driver does not support reading"
        let logs = try logs("2026-01-01T00:00:00.000000001Z 0 ready", failure)
        #expect(logs.lines.count == 1)
        #expect(logs.failures == ["db: configured logging driver does not support reading"])
        #expect(try self.logs(failure).lines.isEmpty)
        #expect(throws: RangerError.self) { try self.logs("failed 0 ", names: ["web"]) }
    }

    @Test func aLogThatRangerDidNotReadSaysWhy() throws {
        #expect(try logs("2026-01-01T00:00:00.000000001Z 0 ready", "failed 1 The other logs took too long.").failures
            == ["db: The other logs took too long."])
    }

    @Test func commandsAcceptOnlyFullContainerIDs() throws {
        #expect(try ContainerLogs.script(ids: [String(repeating: "a", count: 64)]).contains("for id in aaaa"))
        for ids in [[], ["web"], [String(repeating: "a", count: 64), "b; reboot"], [String(repeating: "A", count: 64)]] {
            #expect(throws: RangerError.self) { try ContainerLogs.script(ids: ids) }
        }
    }
}
