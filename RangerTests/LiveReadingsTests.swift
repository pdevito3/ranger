import SwiftUI
import Testing
@testable import Ranger

struct LiveReadingsTests {
    private func reading(at time: Double) -> Reading {
        Reading(timestamp: time, temperature: nil, memoryPercent: nil, diskPercent: nil, load: 1, freshFor: nil)
    }

    private func snapshot(alerts: [String] = [], status: String = "Up 1 hour (healthy)", at time: Double = 0) -> Snapshot {
        Snapshot(sample: reading(at: time), history: [], alerts: alerts,
                 containers: [ManagedContainer(id: "a", name: "web", image: "web", state: "running", status: status)],
                 controlsEnabled: false, containersError: nil)
    }

    @Test func liveReadingsCoverTheLastTwoMinutes() {
        var live = LiveReadings()
        for second in stride(from: 0.0, through: 300, by: 2) { live.append(reading(at: second)) }
        #expect(live.readings.map(\.timestamp) == Array(stride(from: 180.0, through: 300, by: 2)))
        live.append(reading(at: 1_000))
        #expect(live.readings.map(\.timestamp) == [1_000])
    }

    @Test func liveReadingsStayBoundedWhenManyArrive() {
        var live = LiveReadings()
        for index in 0..<1_000 { live.append(reading(at: Double(index) / 100)) }
        #expect(live.readings.count == 120 && live.readings.last?.timestamp == 9.99)
    }

    @Test func aCorrectedClockLeavesNoReadingFromTheFuture() {
        var live = LiveReadings()
        for time in [100.0, 102, 50] { live.append(reading(at: time)) }
        #expect(live.readings.map(\.timestamp) == [50])
    }

    @MainActor
    @Test func aReadingThatArrivesDuringATapKeepsTheNewRange() throws {
        func panel(at time: Double) -> HistoryPanel {
            HistoryPanel(snapshot: snapshot(at: time), week: nil, maximumGap: LiveReadings.maximumGap, live: [], isOffline: false)
        }
        func control(in view: UIView) -> UISegmentedControl? {
            view as? UISegmentedControl ?? view.subviews.lazy.compactMap(control).first
        }
        let page = UIHostingController(rootView: panel(at: 0))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window.rootViewController = page
        window.isHidden = false
        window.layoutIfNeeded()
        let ranges = try #require(control(in: page.view))
        let oneHour = 1

        // iOS changes the segment when the finger goes up, and reports it later.
        ranges.selectedSegmentIndex = oneHour
        page.rootView = panel(at: 2)
        window.layoutIfNeeded()
        ranges.sendActions(for: .valueChanged)
        window.layoutIfNeeded()

        #expect(ranges.selectedSegmentIndex == oneHour)
    }

    @Test func savesOnceAMinuteWhileTheStatusStaysTheSame() {
        var schedule = SaveSchedule()
        let saves = stride(from: 0.0, through: 130, by: 2).filter { schedule.isDue(.init(snapshot(status: "Up \($0) seconds (healthy)")), at: $0) }
        #expect(saves == [0, 60, 120])
    }

    @Test func savesEachChangeOfStatusAtOnce() {
        var schedule = SaveSchedule()
        let changes: [SaveSchedule.Status] = [
            .init(snapshot()), .init(snapshot(alerts: ["Hot"])), .init(snapshot(status: "Up 1 hour (unhealthy)")),
            .init(error: "Lost"), .init(error: "Refused"), .init(snapshot()),
        ]
        #expect(changes.map { schedule.isDue($0, at: 0) } == Array(repeating: true, count: 6))
        let isDueAgain = schedule.isDue(changes[5], at: 2), isDueAfterClockCorrection = schedule.isDue(changes[5], at: -100)
        #expect(!isDueAgain && isDueAfterClockCorrection)
    }

    @Test func waitsLongerAfterEachFailedConnection() {
        #expect([1, 2, 3, 4, 5, 500].map(ReadingInterval.retry) == [5, 10, 20, 40, 60, 60].map(Duration.seconds))
    }
}
