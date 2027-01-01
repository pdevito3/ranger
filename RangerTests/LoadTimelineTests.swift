import Foundation
import Testing
@testable import Ranger

struct LoadTimelineTests {
    private typealias Values = [Double?]
    private static let end = 1_798_000_200.0
    private let system = SystemInfo(cores: 4, memoryBytes: 8e9)

    private func use(_ average: Values, peak: Values? = nil) -> ServerTimeline.Use { ServerTimeline.Use(average: average, peak: peak ?? average) }

    private func container(_ name: String, cpu: Values, peak: Values? = nil, memory: Values? = nil) -> ServerTimeline.Container {
        ServerTimeline.Container(name: name, percentOfOneCore: use(cpu, peak: peak), megabytes: use(memory ?? cpu.map { $0.map { _ in 100 } }))
    }

    private func saved(_ stepsBeforeEnd: [Int], _ containers: [ServerTimeline.Container], cpu: Values? = nil, peak: Values? = nil, clockDifference: Double = 0) -> SavedTimeline {
        let answer = ServerTimeline(now: Self.end, step: 300, times: stepsBeforeEnd.map { Self.end - Double($0) * 300 },
                                    server: cpu.map { ["cpuPercent": use($0, peak: peak)] } ?? [:], containers: containers, problem: nil)
        return SavedTimeline(answer, of: .day, after: nil, at: Self.end + clockDifference)
    }

    private func timeline(_ saved: SavedTimeline, of resource: LoadResource = .cpu, until end: Double = end) throws -> LoadTimeline {
        try #require(LoadTimeline(of: resource, in: saved, on: system, until: end))
    }

    private func age(_ steps: Double) -> Double { Self.end - steps * 300 }

    @Test func theLoadAtATimeHasTheSharesOfThatStepInOrderOfUse() throws {
        let saved = saved([2, 1], [container("db", cpu: [100, 40], peak: [104, 380], memory: [400, 800]), container("ml", cpu: [200, 10], memory: [800, 1_600])],
                          cpu: [80, 14], peak: [85, 99])
        let past = try timeline(saved).load(at: age(1.5), containers: []), recent = try timeline(saved).load(at: age(0.5), containers: [])
        #expect(past.items.map(\.name) == ["ml", "db"] && past.items.map(\.use.shareText) == ["50%", "25%"])
        #expect(past.percent == 80 && past.outside?.shareText == "5%" && past.notablePeakPercent == 85)
        #expect(recent.items.map(\.name) == ["db", "ml"] && recent.items.map(\.notablePeak?.shareText) == ["95%", nil])
        #expect(recent.notablePeakPercent == 99)
        let memory = try timeline(saved, of: .memory).load(at: age(0.5), containers: [])
        #expect(memory.items.map(\.use.amountText) == ["1.6 GB", "800 MB"] && memory.items.map(\.use.shareText) == ["20%", "10%"])
    }

    @Test func aContainerWithTheSameNameGivesTheLink() throws {
        let web = ManagedContainer(id: "new", name: "web", image: "web", state: "running")
        let load = try timeline(saved([1], [container("web", cpu: [80]), container("gone", cpu: [40])])).load(at: age(0.5), containers: [web])
        #expect(load.items.map(\.currentContainer?.id) == ["new", nil])
    }

    @Test func aStoppedContainerIsNotInTheList() throws {
        let saved = saved([2, 1], [container("job", cpu: [50, 0], memory: [100, 0]), container("idle", cpu: [0, 0], memory: [10, 10])])
        #expect(try timeline(saved).load(at: age(0.5), containers: []).items.map(\.name) == ["idle"])
        #expect(try timeline(saved).load(at: age(1.5), containers: []).items.map(\.name) == ["job", "idle"])
    }

    @Test func aStoppedContainerIsNoMemoryValueOfASenderThatDoesNotCountMemory() throws {
        let saved = saved([2, 1], [container("job", cpu: [30, 50], memory: [0, nil]), container("web", cpu: [20, 20], memory: [nil, nil])])
        #expect(try !timeline(saved, of: .memory).hasContainers && timeline(saved).hasContainers)
    }

    @Test func aGapAndUnknownContainersAreNotZero() throws {
        let timeline = try timeline(saved([6, 5, 3, 2, 1], [container("web", cpu: [40, 40, 40, nil, 40])], cpu: [20, 20, 20, 20, 20]))
        let layers = timeline.layers(ContainerColors())
        #expect(layers.allSatisfy { $0.unbrokenParts.map { [$0[0].time, $0[$0.count - 1].time] } == [[age(6), age(4)], [age(3), age(2)], [age(1), age(0)]] })
        #expect(timeline.peaks.map(\.count) == [4, 5])
        for time in [age(3.5), age(1.5)] {
            let load = timeline.load(at: time, containers: [])
            #expect(load.items.isEmpty && load.outside == nil)
        }
        #expect(timeline.load(at: age(1.5), containers: []).bar(ContainerColors()).last == .init(color: .outside, fractionOfServer: 0.2))
        #expect(timeline.load(at: age(3.5), containers: []).spoken == "No reading")
    }

    @Test(arguments: [20.0, 100, nil])
    func theStackEndsAtTheValueOfTheServer(cpu: Double?) throws {
        let containers = (1...40).map { container("\($0)", cpu: [30]) }
        let timeline = try timeline(saved([1], containers, cpu: cpu.map { [$0] }))
        var colors = ContainerColors()
        for _ in 0..<2 {
            let bands = timeline.layers(colors).map { $0.unbrokenParts[0][1] }
            #expect(abs((bands.last?.top ?? 0) - (cpu ?? 100) / 100) < 0.0001)
            #expect(zip(bands, bands.dropFirst()).allSatisfy { $0.top == $1.bottom } && bands[0].bottom == 0)
            colors.update(for: [timeline.greatestUseOfEachContainer])
        }
    }

    @Test func aShortPeakStaysVisible() throws {
        let timeline = try timeline(saved([3, 2, 1], [container("web", cpu: [4, 4, 4])], cpu: [2, 5, 2], peak: [3, 97, 3]))
        #expect(timeline.highestTick == 1 && timeline.peaks[0].map(\.top).max() == 0.97)
        #expect(try self.timeline(saved([1], [container("web", cpu: [4])], cpu: [2], peak: [7])).highestTick == 0.1)
        #expect(try self.timeline(saved([1], [container("web", cpu: [60])])).highestTick == 0.2)
    }

    @Test func aShortJobGetsItsOwnColor() throws {
        let ages = Array((1...288).reversed())
        let usual = (1...8).map { container("\($0)", cpu: ages.map { _ in 20 + 4 }, memory: ages.map { _ in 10 }) }
        let job = container("job", cpu: ages.map { $0 == 100 ? 300 : 0 })
        var colors = ContainerColors()
        colors.update(for: [try timeline(saved(ages, usual)).greatestUseOfEachContainer])
        #expect(colors.choice(for: "job") == .others)
        colors.update(for: [try timeline(saved(ages, usual)).greatestUseOfEachContainer, try timeline(saved(ages, usual + [job])).greatestUseOfEachContainer])
        #expect(colors.choice(for: "job") != .others)
    }

    @Test(arguments: [-7_200.0, 7_200])
    func anotherClockOnTheServerDoesNotMoveTheSteps(difference: Double) throws {
        let saved = saved([288, 2, 1], [container("web", cpu: [1, 2, 3])], clockDifference: difference)
        let timeline = try timeline(saved, until: Self.end + difference)
        #expect(timeline.load(at: age(1.5) + difference, containers: []).items.first?.use.amount == 0.02)
    }

    @Test func onlyTheStepsOfTheRange() throws {
        let timeline = try timeline(saved([289, 288, 1], [container("web", cpu: [1, 2, 3])]))
        #expect(timeline.steps.map(\.start) == [age(288), age(1)])
        #expect(LoadTimeline(of: .cpu, in: saved([1], []), on: SystemInfo(), until: Self.end) == nil)
    }

    @Test func voiceOverMovesByOneHourUntilTheEnds() throws {
        let timeline = try timeline(saved([1], [container("web", cpu: [2])])), hour = 3_600.0
        #expect(timeline.timeForVoiceOver(movedBy: -1, from: nil) == Self.end - hour && timeline.timeForVoiceOver(movedBy: 1, from: Self.end - 3 * hour) == Self.end - 2 * hour)
        #expect(timeline.timeForVoiceOver(movedBy: 1, from: Self.end - hour) == nil && timeline.timeForVoiceOver(movedBy: 1, from: nil) == nil)
        #expect(timeline.timeForVoiceOver(movedBy: -1, from: timeline.start + 60) == timeline.start)
        #expect(timeline.load(at: Self.end - 60, containers: []).spoken == "Unavailable, web <1%")
    }

    @Test func aWeekOfFortyContainersHasFewPoints() throws {
        let ages = Array((1...336).reversed()), clock = ContinuousClock()
        let containers = (0..<40).map { number in container("container-\(number)", cpu: ages.map { Double(($0 * 7 + number * 13) % 40) }) }
        let answer = ServerTimeline(now: Self.end, step: 1_800, times: ages.map { Self.end - Double($0) * 1_800 },
                                    server: ["cpuPercent": use(ages.map { _ in 90 })], containers: containers, problem: nil)
        let saved = SavedTimeline(answer, of: .week, after: nil, at: Self.end), data = try JSONEncoder().encode(saved)
        #expect(data.count < 500_000)
        let time = try clock.measure {
            let saved = try JSONDecoder().decode(SavedTimeline.self, from: data)
            let layers = try timeline(saved).layers(ContainerColors())
            #expect(layers.count == 7 && layers.allSatisfy { $0.unbrokenParts.joined().count == 338 })
        }
        #expect(time < .seconds(2))
    }
}
