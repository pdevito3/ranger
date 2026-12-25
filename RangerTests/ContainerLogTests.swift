import Testing
@testable import Ranger

struct ContainerLogTests {
    private let web = ManagedContainer(id: String(repeating: "a", count: 64), name: "web", image: "web", state: "running")
    private let db = ManagedContainer(id: String(repeating: "b", count: 64), name: "db", image: "db", state: "running")

    private func time(_ number: Int) -> Int { 1_767_225_600_000_000_000 + number }

    private func logs(_ frames: [String]...) -> ContainerLogs {
        var logs = ContainerLogs()
        for rows in frames { logs.append(.init(rows.joined(separator: "\n"), from: [web, db])) }
        return logs
    }

    @Test func linesKeepTheirTimeContainerAndOrder() {
        let logs = logs(["\(time(1)) 1 ready", "\(time(2)) 0 GET  /a b", "\(time(3)) 0 ", "mark 0 \(time(3)) 1", "mark 1 \(time(1)) 1"])
        #expect(logs.lines.map(\.time) == [time(1), time(2), time(3)])
        #expect(logs.lines.map(\.container) == ["db", "web", "web"])
        #expect(logs.lines.map(\.text) == ["ready", "GET  /a b", ""])
    }

    @Test(arguments: [
        ("\u{1B}[1;31mred\u{1B}[0m text", "red text"), ("\u{1B}]0;title\u{07}shell", "shell"), ("\u{1B}(Bplain", "plain"),
        ("cut \u{1B}[3…", "cut …"), ("a\tb\u{08}\u{0}", "a\tb"), ("bad \u{FFFD} byte", "bad \u{FFFD} byte"), ("half \u{FFFD}…", "half …"),
        ("next\u{2028}line \u{1F1FA}\u{1F1F8}", "next\u{2028}line \u{1F1FA}\u{1F1F8}")
    ])
    func terminalCodesAreRemoved(raw: String, shown: String) {
        #expect(logs(["\(time(1)) 0 " + raw]).lines.map(\.text) == [shown])
    }

    @Test func aFrameAddsItsLinesInTheOrderOfTheirTimes() {
        let logs = logs(["\(time(1)) 0 first", "\(time(5)) 0 fifth"], [], ["\(time(3)) 1 late", "\(time(5)) 0 same time", "\(time(6)) 1 last"])
        #expect(logs.lines.map(\.text) == ["first", "late", "fifth", "same time", "last"])
        #expect(Set(logs.lines.map(\.id)).count == 5)
        #expect(!logs.hasDroppedLines)
    }

    @Test func linesAfterAClockMovedBackStayAtTheEnd() {
        let second = 1_000_000_000
        let logs = logs(["\(time(3_600 * second)) 0 ahead"], ["\(time(9 * second)) 1 one", "\(time(10 * second)) 0 two"],
                        (11...2_010).map { "\(time($0 * second)) 0 line \($0)" })
        #expect(logs.lines.count == ContainerLogs.limit)
        #expect(logs.lines.first?.text == "line 11" && logs.lines.last?.text == "line 2010")
    }

    @Test func oldLinesOfAContainerThatRangerReadLateGoToTheirPlace() {
        let day = 86_400_000_000_000
        let logs = logs(["\(time(4 * day)) 0 now"], ["\(time(1)) 1 old", "\(time(2)) 1 old 2", "\(time(4 * day + 1)) 0 next"])
        #expect(logs.lines.map(\.text) == ["old", "old 2", "now", "next"])
    }

    @Test func aTimeBefore1970IsNotALine() {
        #expect(logs(["1 0 one", "\(Int.min) 0 broken"]).lines.map(\.text) == ["one"])
    }

    @Test func aClockThatMovedBackAlsoCountsForAContainerWithoutLines() {
        let second = 1_000_000_000
        let logs = logs(["\(time(3_600 * second)) 0 ahead", "mark 0 \(time(3_600 * second)) 1", "mark 1 \(time(3_500 * second)) 1"],
                        ["\(time(9 * second)) 1 new"])
        #expect(logs.lines.map(\.text) == ["ahead", "new"])
    }

    @Test func theGapStaysAtTheEndWhenAnOldLineMovesUp() {
        let logs = logs(["\(time(5)) 0 five", "mark 0 \(time(5)) 1"], ["\(time(1)) 1 old", "\(time(9)) 0 nine", "skipped"])
        #expect(logs.lines.map(\.text) == ["old", "five", "nine"])
        #expect(logs.lines.map(\.followsGap) == [false, false, true])
    }

    @Test func timesAreInUTC() {
        #expect(logs(["\(time(86_399_000_000_042)) 0 end of the day"]).lines.map(\.utc) == ["2026-01-01T23:59:59.000000042Z"])
    }

    @Test func onlyTheNewestLinesStay() {
        let logs = logs((1...1_500).map { "\(time($0)) 0 line \($0)" }, (1_501...2_010).map { "\(time($0)) 0 line \($0)" })
        #expect(logs.lines.count == ContainerLogs.limit)
        #expect(logs.lines.first?.text == "line 11" && logs.lines.last?.text == "line 2010")
        #expect(logs.hasDroppedLines)
    }

    @Test func moreLinesStayWhileTheUserReadsThem() {
        var logs = ContainerLogs()
        for start in stride(from: 1, through: 2_001, by: 1_000) {
            let rows = (start..<start + 1_000).map { "\(time($0)) 0 line \($0)" }
            logs.append(.init(rows.joined(separator: "\n"), from: [web, db]), limit: ContainerLogs.limitWhileReading)
        }
        #expect(logs.lines.count == 3_000 && !logs.hasDroppedLines)
        logs.append(.init("\(time(3_001)) 0 line 3001", from: [web, db]))
        #expect(logs.lines.count == ContainerLogs.limit && logs.hasDroppedLines)
    }

    @Test func skippedLinesShowAsAGap() {
        let first = ["\(time(1)) 0 one", "skipped", "mark 0 \(time(1)) 1"]
        #expect(!logs(first).lines[0].followsGap)
        let logs = logs(first, ["\(time(8)) 0 eight", "\(time(9)) 0 nine", "skipped", "mark 0 \(time(9)) 1"])
        #expect(logs.lines.map(\.followsGap) == [false, true, false])
        #expect(logs.matching("nine").map(\.followsGap) == [true])
    }

    @Test func theFilterReadsTextAndContainers() {
        let logs = logs(["\(time(1)) 1 ready", "\(time(2)) 0 GET /a", "\(time(3)) 0 "])
        #expect(logs.matching("get").count == 1 && logs.matching("DB").count == 1 && logs.matching(" ").count == 3)
    }

    @Test func failuresShowUntilTheNextFrame() {
        let failed = ["\(time(1)) 0 ready", "failed 1 Error response from daemon: configured logging driver does not support reading"]
        #expect(logs(failed).lines.count == 1)
        #expect(logs(failed).failures == ["db: configured logging driver does not support reading"])
        #expect(logs(["failed 1 "]).failures == ["db: Docker did not return its logs."])
        #expect(logs(["failed 1 No such container: " + db.id, "failed 0 "]).failures == ["web: Docker did not return its logs.", "db: No such container: bbbbbbbbbbbb"])
        #expect(logs(failed, []).failures.isEmpty)
    }

    @Test func theNextScriptContinuesFromTheLastLines() throws {
        let first = try ContainerLogs().script(for: [web, db])
        #expect(first.contains("logs='0,\(web.id),-,0 1,\(db.id),-,0'\nlimit=200\n"))
        let logs = logs(["\(time(7)) 0 seven", "mark 0 \(time(7)) 2", "mark 1 - 0"], ["failed 0 ", "mark 1 '; reboot 1"])
        #expect(try logs.script(for: [db, web]).contains("logs='0,\(db.id),-,0 1,\(web.id),\(time(7)),2'\nlimit=2000\n"))
    }

    @Test func commandsAcceptOnlyFullContainerIDs() throws {
        #expect(try ContainerLogs().script(for: [web]).contains("ids='aaaa"))
        for id in ["web", "b; reboot", String(repeating: "A", count: 64)] {
            #expect(throws: RangerError.self) {
                try ContainerLogs().script(for: [web, ManagedContainer(id: id, name: "x", image: "x", state: "running")])
            }
        }
        #expect(throws: RangerError.self) { try ContainerLogs().script(for: []) }
    }
}
