import Foundation
import Testing
@testable import Ranger

struct StoredReadingsTests {
    private static let day = 86_400.0, now = 1_798_000_050.0

    private func reading(_ time: Double, temperature: Double? = 40, cpu: Double? = nil) -> Reading {
        Reading(timestamp: time, temperature: temperature, memoryPercent: 50, diskPercent: 50, load: 1, freshFor: 300, cpuPercent: cpu)
    }

    private func observe(_ time: Double, temperature: Double = 40, in history: inout LocalHistory) {
        history.observe(reading(time, temperature: temperature, cpu: 1), containers: [], containersError: nil, controlsEnabled: false, at: time)
    }

    private func history(at times: [Double] = [now]) -> LocalHistory {
        var history = LocalHistory()
        for time in times { observe(time, in: &history) }
        return history
    }

    /// The age in seconds and the CPU usage of each reading. The phone measures 1%, and the server stored 2%.
    private func ages(_ history: LocalHistory) -> [[Double]] {
        (history.snapshot?.history ?? []).map { [Self.now - $0.timestamp, $0.cpuPercent ?? -1] }
    }

    private func stored(_ ages: [Double], clock: Double = now) -> StoredReadings {
        StoredReadings(now: clock, readings: ages.map { reading(clock - $0, cpu: 2) })
    }

    @Test func storedReadingsFillTheGapAndTheReadingsOfThePhoneStay() throws {
        var history = history(at: [Self.now - 300, Self.now])
        let sample = history.snapshot?.sample
        history.merge(stored([360, 310, 240, 180, 120, 60, 5]), at: Self.now)
        #expect(ages(history) == [[360, 2], [300, 1], [240, 2], [180, 2], [120, 2], [60, 2], [0, 1]])
        #expect(history.snapshot?.sample == sample)
        #expect(history.newestStoredServerTime == Self.now - 5)
        let segments = history.snapshot?.history.segments(maximumGap: LocalHistory.maximumGap) { $0.cpuPercent }
        #expect(segments?.count == 1)
    }

    @Test func aDelayedAnswerLeavesNoGap() {
        let minute = 1_798_000_020.0
        var history = history(at: [minute + 20, minute + 200])
        let answer = StoredReadings(now: minute + 198, readings: [119, 148, 178].map { reading(minute + $0, cpu: 2) })
        history.merge(answer, at: minute + 200)
        let segments = history.snapshot?.history.segments(maximumGap: LocalHistory.maximumGap) { $0.cpuPercent }
        #expect(segments?.map(\.count) == [4])
        history.merge(answer, at: minute + 200)
        #expect(history.snapshot?.history.count == 4)
    }

    @Test func aLongChartKeepsItsPeaksWithFewerPoints() {
        let peaks = [700: 99.0, 900: 1.0]
        let day = (0..<1_440).map { minute -> HistoryPoint in
            let usual: Double = minute.isMultiple(of: 2) ? 50 : 51
            return HistoryPoint(timestamp: Double(minute) * 60, value: peaks[minute] ?? usual)
        }
        let points = day.extremes(every: 360)
        #expect(points.count == 480 && points.contains(day[700]) && points.contains(day[900]))
        #expect(points.map(\.timestamp) == points.map(\.timestamp).sorted())
        #expect(Array(day.prefix(60)).extremes(every: 15) == Array(day.prefix(60)))
    }

    @Test func theSameAnswerChangesNothingTheSecondTime() {
        var history = history()
        let answer = stored([180, 120, 60])
        history.merge(answer, at: Self.now)
        let first = ages(history)
        history.merge(answer, at: Self.now)
        #expect(ages(history) == first && first.count == 4)
    }

    @Test func onlyTheLast24HoursAndNothingInTheFuture() {
        var history = history()
        history.merge(stored([Self.day + 60, Self.day, Self.day - 1, 60, -1, -90]), at: Self.now)
        #expect(ages(history) == [[Self.day - 1, 2], [60, 2], [0, 1]])
    }

    @Test(arguments: [-7_200.0, 7_200])
    func anotherClockOnTheServerDoesNotMoveTheReadings(difference: Double) {
        var history = history()
        history.merge(stored([120, 60], clock: Self.now + difference), at: Self.now)
        #expect(ages(history) == [[120, 2], [60, 2], [0, 1]])
        #expect(history.newestStoredServerTime == Self.now + difference - 60)
    }

    @Test func theNextRequestContinuesAfterTheServerClockWentBack() {
        var history = history()
        history.merge(stored([60]), at: Self.now)
        history.merge(StoredReadings(now: Self.now, readings: []), at: Self.now)
        #expect(history.newestStoredServerTime == Self.now - 60)
        history.merge(StoredReadings(now: Self.now - 7_200, readings: []), at: Self.now)
        #expect(history.newestStoredServerTime == Self.now - 7_200)
        history.merge(stored([60], clock: Self.now - 10_000), at: Self.now)
        #expect(history.newestStoredServerTime == Self.now - 10_060)
    }

    @Test func aHotServerInStoredReadingsRaisesNoAlert() {
        let start = Self.now - 900
        var merged = LocalHistory(), plain = LocalHistory()
        observe(start, in: &merged)
        observe(start, in: &plain)
        for minute in 1...15 {
            let time = start + Double(minute * 60)
            let hot = (1...20).map { reading(time - Double($0 * 60), temperature: 95) }
            merged.merge(StoredReadings(now: time, readings: hot.reversed()), at: time)
            #expect(merged.snapshot?.alerts == plain.snapshot?.alerts)
            observe(time, temperature: minute < 6 ? 40 : 85, in: &merged)
            observe(time, temperature: minute < 6 ? 40 : 85, in: &plain)
            #expect(merged.snapshot?.alerts == plain.snapshot?.alerts)
            #expect(merged.snapshot?.alerts.contains(LocalHistory.heatAlert) == (minute >= 11))
        }
    }

    @Test func aFileOfAnOlderVersionTakesStoredReadings() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let json = """
        {"snapshot":{"sample":{"timestamp":\(Self.now),"cpuPercent":1},"history":[{"timestamp":\(Self.now),"cpuPercent":1}],
         "alerts":[],"containers":[]},"hotSince":\(Self.now)}
        """
        try Data(json.utf8).write(to: file)
        var history = try LocalHistory.read(from: file, at: Self.now)
        #expect(history.newestStoredServerTime == nil)
        history.merge(stored([60]), at: Self.now)
        try history.write(to: file)
        history = try LocalHistory.read(from: file, at: Self.now)
        #expect(ages(history) == [[60, 2], [0, 1]] && history.newestStoredServerTime == Self.now - 60)
    }

    @Test func nothingIsStoredBeforeTheFirstReadingOfThePhone() {
        var history = LocalHistory()
        history.merge(stored([60]), at: Self.now)
        #expect(history.snapshot == nil && history.newestStoredServerTime == nil)
    }

    @Test func readsTheAnswerOfTheSender() throws {
        let answer: StoredReadings = try AlertSender.answer(in: """
        Welcome
        {"now":200.5,"readings":[{"timestamp":60.25,"load":0.5},{"timestamp":120,"cpuPercent":3.5,"network":{"down":2000,"up":100},"diskIO":{"down":0,"up":1}}]}

        """)
        #expect(answer.now == 200.5 && answer.readings.map(\.timestamp) == [60.25, 120])
        #expect(answer.readings[0].cpuPercent == nil && answer.readings[0].network == nil)
        #expect(answer.readings[1].network == Throughput(down: 2_000, up: 100) && answer.readings[1].diskIO == Throughput(down: 0, up: 1))
    }

    @Test(arguments: [
        ("ranger-sender-missing\n", "The alert sender does not run on this server."),
        ("\nfailed=Usage: ranger_monitor.py [register|unregister <base64 of JSON>]\n", "Usage: ranger_monitor.py [register|unregister <base64 of JSON>]"),
        ("{\"now\":1}\n", "The alert sender did not answer.")
    ])
    func aSenderWithoutStoredReadingsIsAnError(output: String, reason: String) {
        #expect(throws: RangerError(reason)) { let _: StoredReadings = try AlertSender.answer(in: output) }
    }
}
