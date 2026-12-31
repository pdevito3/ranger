import Foundation
import Testing
@testable import Ranger

struct ServerTimelineTests {
    private typealias Values = [Double?]

    private func use(_ average: Values, peak: Values? = nil) -> ServerTimeline.Use { ServerTimeline.Use(average: average, peak: peak ?? average) }

    private func container(_ name: String, cpu: Values) -> ServerTimeline.Container {
        ServerTimeline.Container(name: name, percentOfOneCore: use(cpu), megabytes: use(cpu.map { $0.map { $0 / 10 } }))
    }

    private func answer(_ times: [Double], _ containers: [String: Values] = [:], cpu: Values? = nil, now: Double? = nil, problem: String? = nil) -> ServerTimeline {
        ServerTimeline(now: now ?? (times.last ?? 0) + 400, step: 300, times: times, server: cpu.map { ["cpuPercent": use($0)] } ?? [:],
                       containers: containers.sorted { $0.key < $1.key }.map { container($0.key, cpu: $0.value) }, problem: problem)
    }

    private func cpu(_ timeline: ServerTimeline) -> [String: Values] {
        Dictionary(uniqueKeysWithValues: timeline.containers.map { ($0.name, $0.percentOfOneCore.average) })
    }

    @Test func readsTheAnswerOfTheSender() throws {
        let timeline = try AlertSender.timeline(in: """
        Welcome
        {"now":1798000100.5,"step":300,"times":[1797999300,1797999600],"server":{"cpuPercent":{"average":[12.5,31],"peak":[20.1,88]}},"containers":[{"name":"web","cpu":{"average":[null,150],"peak":[null,380]},"memory":{"average":[null,512],"peak":[null,530]}}],"problem":null}

        """)
        #expect(timeline.now == 1_798_000_100.5 && timeline.times == [1_797_999_300, 1_797_999_600] && timeline.problem == nil)
        #expect(timeline.server["cpuPercent"] == use([12.5, 31], peak: [20.1, 88]))
        #expect(timeline.containers == [.init(name: "web", percentOfOneCore: use([nil, 150], peak: [nil, 380]), megabytes: use([nil, 512], peak: [nil, 530]))])
    }

    @Test(arguments: [
        #"{"now":9,"step":300,"times":[0,300],"server":{"cpuPercent":{"average":[1],"peak":[1,2]}},"containers":[]}"#,
        #"{"now":9,"step":300,"times":[300,0],"server":{},"containers":[]}"#
    ])
    func anAnswerWhoseListsDoNotFitIsNotRead(text: String) {
        #expect(throws: RangerError("The alert sender did not answer.")) { try AlertSender.timeline(in: text) }
    }

    @Test func anOldSenderNeedsAnUpdate() {
        #expect(throws: AlertSender.outdated) {
            try AlertSender.timeline(in: "\nfailed=Usage: ranger_monitor.py [register|unregister|history <base64 of JSON>]\n")
        }
        #expect(throws: RangerError(LocalHistory.senderAlert + ".")) { try AlertSender.timeline(in: "ranger-sender-missing\n") }
    }

    @Test func newStepsFollowTheSavedStepsAndReplaceTheUnfinishedOne() {
        let saved = answer([0, 300, 600], ["web": [1, 2, 3]], cpu: [10, 20, 30])
        let timeline = saved.continued(by: answer([600, 900], ["web": [4, 5]], cpu: [40, 50]), keeping: 86_400)
        #expect(timeline.times == [0, 300, 600, 900] && cpu(timeline) == ["web": [1, 2, 4, 5]])
        #expect(timeline.server["cpuPercent"]?.average == [10, 20, 40, 50])
        #expect(timeline.continued(by: answer([], now: 1_300), keeping: 86_400).times == timeline.times)
    }

    @Test func aContainerThatIsNotInAnAnswerDidNotRun() {
        let saved = answer([0, 300], ["old": [1, 2], "web": [nil, 3]])
        let timeline = saved.continued(by: answer([600, 900], ["new": [nil, 5], "web": [nil, 6]]), keeping: 86_400)
        #expect(cpu(timeline) == ["old": [1, 2, nil, 0], "web": [nil, 3, nil, 6], "new": [0, 0, nil, 5]])
    }

    @Test func oldStepsAndTheirContainersLeave() {
        let saved = answer([0, 300, 600], ["old": [1, 0, 0], "web": [1, 2, 3]])
        let timeline = saved.continued(by: answer([900], ["web": [4]], now: 1_250), keeping: 1_000)
        #expect(timeline.times == [300, 600, 900] && cpu(timeline) == ["web": [2, 3, 4]])
    }

    @Test func stepsFromTheFutureLeaveWhenTheServerClockGoesBack() {
        let saved = SavedTimeline(answer([600, 900, 90_000]), of: .day, after: nil, at: 90_400)
        #expect(SavedTimeline.requestForNewSteps(for: .day, after: saved, at: 50_000) == .init(seconds: 86_400, step: 300))
        #expect(saved.answer.continued(by: answer([], now: 1_300), keeping: 86_400).times == [600, 900])
    }

    @Test func asksOnlyForNewSteps() {
        let clockDifference = 3_600.0, start = 1_798_000_200.0
        #expect(SavedTimeline.requestForNewSteps(for: .week, after: nil, at: start) == .init(seconds: 604_800, step: 1_800))
        let saved = SavedTimeline(answer([start - 300, start], now: start + 400), of: .day, after: nil, at: start + 400 + clockDifference)
        func request(after seconds: Double) -> AlertSender.TimelineRequest { SavedTimeline.requestForNewSteps(for: .day, after: saved, at: start + clockDifference + seconds) }
        #expect(request(after: 700.2) == .init(seconds: 701, step: 300))
        #expect(request(after: 5) == .init(seconds: 300, step: 300))
        #expect(request(after: 90_000) == .init(seconds: 86_400, step: 300))
    }

    @Test func readsAgainWhenANewStepIsReady() {
        func isDue(_ range: TimelineRange, _ containers: [String: Values], problem: String? = nil, after seconds: Double) -> Bool {
            let step = range.step, answer = ServerTimeline(now: 9_000, step: step, times: [0], server: [:],
                                                           containers: containers.map { container($0.key, cpu: $0.value) }, problem: problem)
            return SavedTimeline(answer, of: range, after: nil, at: 5_000).isDue(at: 5_000 + seconds)
        }
        #expect(!isDue(.day, ["web": [1]], after: 299) && isDue(.day, ["web": [1]], after: 300))
        #expect(!isDue(.week, ["web": [1]], after: 1_799) && isDue(.week, ["web": [1]], after: 1_800))
        #expect(isDue(.week, [:], after: 300) && isDue(.week, ["web": [1]], problem: "refused", after: 300))
        #expect(isDue(.day, ["web": [1]], after: -60))
    }

    @Test func theSavedFileGivesTheSameTimeline() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/a.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(SavedTimeline.read(from: file) == nil)
        let saved = SavedTimeline(answer([0, 300], ["web": [nil, 2]], cpu: [1, nil], problem: "refused"), of: .week, after: nil, at: 5_000)
        try SavedTimeline.write(JSONEncoder().encode(saved), to: file)
        #expect(SavedTimeline.read(from: file) == saved)
        try Data("{}".utf8).write(to: file)
        #expect(SavedTimeline.read(from: file) == nil)
    }

    @Test func theWeekInHistoryIsDividedAtAGapAndKeepsThePeaks() throws {
        let values = ServerTimeline.Use(average: [1, 2, nil, 4, 5], peak: [1, 90, nil, 4, 5])
        let answer = ServerTimeline(now: 2_100, step: 300, times: [0, 300, 600, 900, 1_800], server: ["cpuPercent": values], containers: [], problem: nil)
        let saved = SavedTimeline(answer, of: .week, after: nil, at: 2_100), line = try #require(HistoryMetric.cpu.lines.first)
        #expect(saved.segments(of: line, from: 0, to: 2_100) == [
            [HistoryPoint(timestamp: 150, value: 1, peak: 1), HistoryPoint(timestamp: 450, value: 2, peak: 90)],
            [HistoryPoint(timestamp: 1_050, value: 4, peak: 4)], [HistoryPoint(timestamp: 1_950, value: 5, peak: 5)]
        ])
        #expect(saved.segments(of: line, from: 200, to: 1_300).joined().map(\.value) == [2, 4])
        #expect(try saved.segments(of: #require(HistoryMetric.load.lines.first), from: 0, to: 2_100).isEmpty)
    }

    @Test func aTimeInThePastNamesItsDay() throws {
        let now = try Date("2026-03-10T00:30:00Z", strategy: .iso8601), hour = 3_600.0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func day(_ hours: Double) -> String { ReadingText.moment(now - hours * hour, at: now, calendar: calendar).components(separatedBy: ", ")[0] }
        #expect(day(0.4) == "Today" && day(1) == "Yesterday" && day(24) == "Yesterday")
        #expect(!["Today", "Yesterday"].contains(day(25)))
    }

    @MainActor
    @Test func anotherLoginOfAServerDoesNotGetTheSavedTimeline() async throws {
        let host = Host(id: UUID(), name: "NAS", url: URL(filePath: "/nas"), credentialID: UUID())
        let edited = Host(id: host.id, name: "NAS", url: host.url, credentialID: UUID())
        let file = SavedTimeline.file(of: host, .week), saved = SavedTimeline(answer([0], ["web": [1]]), of: .week, after: nil, at: 400)
        defer { try? FileManager.default.removeItem(at: file) }
        try SavedTimeline.write(JSONEncoder().encode(saved), to: file)
        let reader = TimelineReader()
        await reader.follow(host, canRead: false)
        #expect(reader.saved == [.week: saved] && reader.state == .unavailable)
        await reader.follow(edited, canRead: false)
        #expect(reader.saved.isEmpty)
    }

    private let sender = ManagedContainer(id: "s", name: "ranger", image: "r", state: "running", isAlertSender: true)
    private let stoppedSender = ManagedContainer(id: "s", name: "ranger", image: "r", state: "exited", isAlertSender: true)

    private func message(_ answer: ServerTimeline?, _ state: TimelineState = .read, of resource: LoadResource = .cpu, age: Double = 0, inventory: [ManagedContainer]?) -> String? {
        answer.map { SavedTimeline($0, of: .day, after: nil, at: $0.now) }
            .reasonForMissingContainers(of: resource, until: (answer?.now ?? 0) + age, state: state, inventory: inventory)
    }

    @Test func anOldFileDoesNotTellWhatTheSenderHas() {
        let old = answer([0, 300], ["web": [1, 2]]), day = 86_400.0
        #expect(message(old, .reading, age: day, inventory: [sender]) == "Reading the past load…")
        #expect(message(old, .unavailable, age: day, inventory: [sender]) == "Ranger has not read the past load of this server.")
        #expect(message(old, .unavailable, age: day - 200, inventory: [sender]) == nil)
    }

    @Test func aSenderWithoutMemoryValuesHasAMessageForMemoryOnly() {
        let stoppedFirst = ServerTimeline.Container(name: "job", percentOfOneCore: use([0, 5]), megabytes: use([0, nil]))
        let answer = ServerTimeline(now: 700, step: 300, times: [0, 300], server: [:],
                                    containers: [stoppedFirst, .init(name: "web", percentOfOneCore: use([1, 1]), megabytes: use([nil, nil]))], problem: nil)
        #expect(message(answer, of: .memory, inventory: [sender]) == "The alert sender has no memory values of the containers.")
        #expect(message(answer, inventory: [sender]) == nil)
    }

    @MainActor
    @Test func aRefreshRepeatsOnlyAFailedRead() async throws {
        let reader = TimelineReader()
        reader.retryAfterFailure()
        #expect(reader.state == .reading && reader.retries == 0)
        let hostWithoutLogin = Host(id: UUID(), name: "NAS", url: URL(filePath: "/nas"), credentialID: UUID())
        let reading = Task { await reader.follow(hostWithoutLogin, canRead: true) }
        while reader.state == .reading { try await Task.sleep(for: .milliseconds(10)) }
        reading.cancel()
        await reading.value
        reader.retryAfterFailure()
        #expect(reader.retries == 1)
    }

    @Test func eachReasonForAMissingHistoryHasAMessage() {
        let full = answer([0], ["web": [1]]), serverOnly = answer([0], cpu: [1])
        #expect(message(full, inventory: [sender]) == nil && message(full, .reading, inventory: [sender]) == nil && message(full, .unavailable, inventory: nil) == nil)
        #expect(message(nil, .unavailable, inventory: []) == "To see what used this server in the past, run the Ranger alert sender on it.")
        #expect(message(nil, .unavailable, inventory: nil) == "Ranger has not read the past load of this server.")
        #expect(message(full, .unavailable, inventory: [stoppedSender]) == "The alert sender does not run on this server.")
        #expect(message(nil, .reading, inventory: [sender]) == "Reading the past load…")
        #expect(message(nil, .failed(AlertSender.outdated), inventory: [sender]) == "Update the alert sender on this server to see what used it in the past.")
        #expect(message(serverOnly, inventory: [sender]) == "The first values of the containers arrive within 10 minutes.")
        #expect(message(answer([0], problem: "refused"), inventory: [sender])?.contains("is not permitted") == true)
        #expect(message(answer([0], problem: "a new problem"), inventory: [sender]) == "The alert sender cannot connect to Docker.")
        #expect(message(answer([0, 300], ["web": [1, nil]], problem: "refused"), inventory: [sender])?.contains("is not permitted") == true)
        #expect(message(answer([0], ["web": [1]], problem: "unavailable"), inventory: [sender]) == nil)
    }
}
