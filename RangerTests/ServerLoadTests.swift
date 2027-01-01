import Foundation
import Testing
@testable import Ranger

struct ServerLoadTests {
    private func container(_ name: String, cpu: Double? = nil, memory: Double? = nil, limit: Double? = nil) -> ManagedContainer {
        ManagedContainer(id: name, name: name, image: name, state: "running", cpuPercent: cpu, memoryBytes: memory, memoryLimitBytes: limit)
    }

    private func snapshot(_ containers: [ManagedContainer], cpu: Double? = 50, memory: Double? = 50,
                          system: SystemInfo? = SystemInfo(cores: 8, memoryBytes: 32e9)) -> Snapshot {
        let sample = Reading(timestamp: 1, temperature: nil, memoryPercent: memory, diskPercent: nil, load: nil, freshFor: nil, cpuPercent: cpu)
        return Snapshot(sample: sample, history: [], alerts: [], containers: containers, controlsEnabled: nil, containersError: nil, system: system)
    }

    private func cpuLoad(_ containers: [ManagedContainer], cpu: Double? = 50) throws -> ServerLoad {
        try #require(ServerLoad(of: .cpu, in: snapshot(containers, cpu: cpu)))
    }

    @Test func containersAreSharesOfTheFullServerInOrderOfUse() throws {
        let loads = snapshot([container("db", cpu: 104, memory: 1.9e9), container("ml", cpu: 528, memory: 5.2e9)], cpu: 93, memory: 54).loads
        #expect(loads.map(\.resource) == [.cpu, .memory])
        let cpu = try #require(loads.first), memory = try #require(loads.last)
        #expect(cpu.items.map(\.id) == ["ml", "db"])
        #expect(cpu.items.map(\.use.shareText) == ["66%", "13%"] && cpu.items.map(\.use.amountText) == ["5.3 cores", "1.0 cores"])
        #expect(cpu.outside?.shareText == "14%" && cpu.outside?.amountText == "1.1 cores")
        #expect(memory.items.map(\.use.shareText) == ["16%", "6%"] && memory.items.map(\.use.amountText) == ["5.2 GB", "1.9 GB"])
        #expect(memory.outside?.amountText == "10.2 GB")
    }

    @Test(arguments: [50.0, 5, 0, 100, nil])
    func theBarEndsAtTheValueOfTheServer(cpu: Double?) throws {
        let names = (1...8).map(String.init)
        for use in [10.0, 90, 250] {
            let load = try cpuLoad(names.map { container($0, cpu: use) }, cpu: cpu)
            let containers = min(use, 100)
            for colors in [ContainerColors(), updated(ContainerColors(), load)] {
                let widths = load.bar(colors).map(\.fractionOfServer)
                #expect(widths.allSatisfy { $0 >= 0 })
                #expect(abs(widths.reduce(0, +) - (cpu ?? containers) / 100) < 0.0001)
            }
            #expect((load.outside?.amount ?? 0) >= 0)
        }
    }

    @Test func theRestIsZeroWhenTheContainersUseMoreThanTheServer() throws {
        let load = try cpuLoad([container("ml", cpu: 528)], cpu: 20)
        #expect(load.outside?.shareText == "0%")
        #expect(load.items.first?.use.shareText == "66%")
    }

    @Test func missingValuesStayUnknown() throws {
        let load = try cpuLoad([container("a", cpu: 80), container("new")], cpu: nil)
        #expect(load.items.map(\.id) == ["a"] && load.outside == nil && load.percent == nil)
        #expect(snapshot([container("a"), container("b")]).loads.isEmpty)
        #expect(snapshot([container("a", cpu: 1, memory: 1)], system: nil).loads.isEmpty)
        #expect(snapshot([container("a", cpu: 1, memory: 1)], system: SystemInfo(cores: 8)).loads.map(\.resource) == [.cpu])
    }

    @Test func containersWithTheSameShownUseStayInTheOrderOfTheirNames() throws {
        #expect(try cpuLoad([container("b", cpu: 1.4), container("a", cpu: 1.1), container("c", cpu: 40)]).items.map(\.id) == ["c", "a", "b"])
    }

    @Test func theGreatestUseIsExactAlsoWhenTheShownUseIsTheSame() throws {
        #expect(try cpuLoad([container("a", cpu: 1.1), container("b", cpu: 1.4)]).greatest?.id == "b")
    }

    @Test func aGreaterShownUseIsAlwaysFirst() throws {
        let smallServer = SystemInfo(cores: 4), largeServer = SystemInfo(cores: 64)
        func names(_ containers: [ManagedContainer], on system: SystemInfo) -> [String] {
            snapshot(containers, system: system).loads.flatMap(\.items).map(\.id)
        }
        #expect(names([container("adguard", cpu: 2.4), container("jellyfin", cpu: 5.6)], on: smallServer) == ["jellyfin", "adguard"])
        #expect(names([container("a", cpu: 0), container("b", cpu: 1)], on: smallServer) == ["b", "a"])
        #expect(names([container("a", cpu: 11), container("b", cpu: 58)], on: largeServer) == ["b", "a"])
    }

    @Test func smallUseDiffersFromNoUse() throws {
        let uses = try cpuLoad([container("a", cpu: 5), container("b", cpu: 1), container("c", cpu: 0)]).items.map(\.use)
        #expect(uses.map(\.shareText) == ["<1%", "<1%", "0%"] && uses.map(\.amountText) == ["<0.1 cores", "<0.1 cores", "0.0 cores"])
    }

    @Test func aLimitGivesAWarningFromNinetyPercent() {
        let containers = [container("full", memory: 9, limit: 10), container("half", memory: 5, limit: 10), container("free", memory: 9)]
        #expect(snapshot(containers).containersNearMemoryLimit.map(\.id) == ["full"])
        #expect(containers.map(\.memoryLimitPercent) == [90, 50, nil])
    }

    private func updated(_ colors: ContainerColors, _ loads: ServerLoad...) -> ContainerColors {
        var colors = colors
        colors.update(for: loads)
        return colors
    }

    @Test func aContainerKeepsItsColorWhenItsPlaceChanges() throws {
        func load(_ uses: [String: Double]) throws -> ServerLoad { try cpuLoad(uses.map { container($0.key, cpu: $0.value) }) }
        let before = try load(["a": 90, "b": 80, "c": 70, "d": 60, "e": 50, "f": 40, "g": 30])
        let colors = updated(ContainerColors(), before)
        let names = ["a", "b", "c", "d", "e", "f", "g"]
        #expect(Set(names.prefix(5).map(colors.choice)).count == 5)
        #expect(names.suffix(2).map(colors.choice) == [.others, .others])

        let swapped = updated(colors, try load(["b": 90, "a": 80, "d": 70, "c": 60, "f": 50, "e": 40, "g": 30]))
        #expect(swapped == colors)

        let busy = updated(colors, try load(["g": 400, "a": 90, "b": 80, "c": 70, "d": 60, "e": 50, "f": 40]))
        #expect(busy.choice(for: "g") == colors.choice(for: "e") && busy.choice(for: "e") == .others)
        #expect(names.prefix(4).map(busy.choice) == names.prefix(4).map(colors.choice))

        let removed = updated(busy, try load(["g": 400, "b": 80, "c": 70, "d": 60, "e": 50, "f": 40]))
        #expect(removed.choice(for: "e") == colors.choice(for: "a") && removed.choice(for: "b") == colors.choice(for: "b"))
    }

    @Test func theFirstTwoOfEachLoadHaveTheirOwnColor() throws {
        let containers = (1...9).map { container("\($0)", cpu: Double($0) * 20, memory: Double(10 - $0) * 1e9) }
        let loads = snapshot(containers).loads
        var colors = ContainerColors()
        colors.update(for: loads)
        #expect(Set(["9", "8", "1", "2"].map(colors.choice)).subtracting([.others]).count == 4)
    }

    @Test func pastPeaksDoNotTakeTheColorOfTheContainerThatIsBusyNow() {
        let past = snapshot([container("backup", cpu: 300, memory: 1e9), container("ml", cpu: 260, memory: 1e9),
                             container("db", cpu: 5, memory: 9e9), container("web", cpu: 5, memory: 8e9)]).loads
        func live(importer: Double) -> [ServerLoad] {
            snapshot([container("importer", cpu: importer, memory: 1e8), container("proxy", cpu: 20, memory: 1e8),
                      container("db", cpu: 5, memory: 9e9), container("web", cpu: 5, memory: 8e9)]).loads
        }
        var colors = ContainerColors()
        colors.update(for: live(importer: 1) + past)
        #expect(colors.choice(for: "importer") == .others)
        colors.update(for: live(importer: 200) + past)
        #expect(colors.choice(for: "importer") != .others && colors.choice(for: "db") != .others)
        let before = colors
        colors.update(for: live(importer: 200) + past)
        #expect(colors == before)
    }
}
