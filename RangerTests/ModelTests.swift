import Foundation
import Testing
@testable import Ranger

struct ModelTests {
    private func container(_ name: String, state: String = "running", status: String? = nil,
                           project: String? = nil, service: String? = nil, cpu: Double? = nil) -> ManagedContainer {
        ManagedContainer(id: name, name: name, image: name + ":1", state: state, status: status,
                         project: project, service: service, cpuPercent: cpu)
    }

    @Test func snapshotSavedBeforeTheNewFieldsStillDecodes() throws {
        let json = """
        {"sample":{"timestamp":100,"temperature":41,"memoryPercent":24,"diskPercent":31,"load":0.5},
         "history":[{"timestamp":40,"memoryPercent":20},{"timestamp":100,"temperature":41,"freshFor":300}],
         "alerts":["Temperature sensor unavailable"],"controlsEnabled":false,
         "containers":[{"id":"abc","name":"api","image":"api:1","state":"running","status":"Up 1 hour"}]}
        """
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
        #expect(snapshot.sample.memoryPercent == 24 && snapshot.sample.cpuPercent == nil && snapshot.sample.network == nil)
        #expect(snapshot.history.count == 2 && snapshot.system == nil)
        #expect(snapshot.containers.first?.isRunning == true && snapshot.containers.first?.ports == nil)
    }

    @Test func localHistoryKeepsEveryNewFieldAcrossSaveAndLoad() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/host.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let system = SystemInfo(osID: "debian", cores: 4, uptimeSeconds: 60)
        var history = LocalHistory()
        for minute in 1...2 {
            let reading = Reading(timestamp: 1, temperature: 40, memoryPercent: 20, diskPercent: 30, load: 1, freshFor: nil,
                                  cpuPercent: Double(minute), network: Throughput(down: 5, up: 6), diskIO: Throughput(down: 7, up: 8))
            history.observe(reading, system: system, containers: [], containersError: nil, controlsEnabled: false,
                            at: Double(minute * 60))
        }
        try history.write(to: file)
        let snapshot = try #require(try LocalHistory.read(from: file, at: 130).snapshot)
        #expect(snapshot.history.map(\.cpuPercent) == [1, 2])
        #expect(snapshot.history.first?.network == Throughput(down: 5, up: 6))
        #expect(snapshot.sample.diskIO == Throughput(down: 7, up: 8))
        #expect(snapshot.system == system)
    }

    @Test func severityStartsAtTheAgreedThresholds() {
        #expect([59.9, 60, 84.9, 85].map(Severity.init(percent:)) == [.normal, .elevated, .elevated, .critical])
        #expect([49.9, 50, 79.9, 80].map(Severity.init(celsius:)) == [.normal, .elevated, .elevated, .critical])
    }

    @Test func historySplitsAtGapsAndMissingValues() {
        let readings = [(0.0, 1.0), (60, 2), (200, 3), (260, nil), (320, 4)].map { time, load in
            Reading(timestamp: time, temperature: nil, memoryPercent: nil, diskPercent: nil, load: load, freshFor: nil)
        }
        let segments = readings.reversed().segments(maximumGap: 120) { $0.load }
        #expect(segments.map { $0.map(\.value) } == [[1, 2], [3], [4]])
        #expect(HistoryMetric.available(in: readings) == [.load])
    }

    @Test func inventoryGroupsComposeProjectsAndCountsFilters() throws {
        let containers = [container("solo"), container("web", project: "media", service: "web"),
                          container("db", state: "exited", project: "media", service: "db")]
        #expect(ContainerFilter.allCases.map(containers.count) == [3, 2, 1])
        let inventory = ContainerInventory(containers)
        #expect(inventory.standalone.map(\.name) == ["solo"])
        let project = try #require(inventory.projects.first)
        #expect(project.services.map(\.name) == ["db", "web"] && project.runningCount == 1 && project.severity == .elevated)

        let oneOff = ManagedContainer(id: "run", name: "web-run-1", image: "web:1", state: "exited", project: "media", service: "web", isOneOff: true)
        let withOneOff = try #require(ContainerInventory([containers[1], oneOff]).projects.first)
        #expect(withOneOff.containers.count == 2 && withOneOff.serviceContainers.map(\.name) == ["web"])
        #expect(ComposeProject(name: "media", containers: [oneOff]).severity == nil)
        #expect(withOneOff.severity == .normal)

        let stopped = inventory.matching(.stopped, query: "")
        #expect(stopped.standalone.isEmpty && stopped.projects.first?.containers.count == 2)
        #expect(inventory.matching(.all, query: "SOLO").projects.isEmpty)
        #expect(inventory.matching(.running, query: "db").isEmpty)
    }

    @Test func composeFilesAreShownByName() {
        let web = ManagedContainer(id: "1", name: "web", image: "web", state: "running", project: "media",
                                   composeFile: "/srv/media/compose.yml,/srv/media/override.yml")
        #expect(ComposeProject(name: "media", containers: [web]).fileNames == "compose.yml, override.yml")
    }

    @Test func totalUsageIsUnknownOnlyWhenNoContainerReportsIt() {
        #expect([container("a")].totalCPUPercent == nil)
        #expect([container("a", cpu: 1.5), container("b"), container("c", cpu: 2)].totalCPUPercent == 3.5)
    }

    @Test func containerStateDecidesSeverityAndActions() {
        #expect(container("a", status: "Up 2 hours (unhealthy)").severity == .critical)
        #expect(container("a", status: "Up 2 seconds (health: starting)").severity == .normal)
        #expect(container("a", state: "exited").actions == [.start])
        #expect(container("a").actions == [.restart, .stop])
        #expect(container("a", state: "paused").actions == [.stop])
        #expect(container("a", state: "dead").actions.isEmpty)
    }

    @Test func requestBlocksOnlyItsOwnContainersOnItsOwnServer() throws {
        let host = Host(id: UUID(), name: "Lab", url: try #require(URL(string: "https://lab.example.test")))
        let web = ManagedContainer(id: "a", name: "web", image: "web", state: "running")
        let cache = ManagedContainer(id: "b", name: "cache", image: "cache", state: "running")
        let database = ManagedContainer(id: "c", name: "database", image: "database", state: "running")
        let request = ContainerRequest(action: .restart, name: "shop", containers: [web, cache], isWholeProject: true, host: host)
        #expect(request.changes(anyOf: [cache], on: host.id))
        #expect(request.changes(anyOf: [cache, database], on: host.id))
        #expect(!request.changes(anyOf: [database], on: host.id))
        #expect(!request.changes(anyOf: [web], on: UUID()))
    }

    @Test func smallPercentagesStayDistinctOnTheChartAxis() {
        #expect([0, 0.5, 1, 1.5].map(HistoryMetric.cpu.text) == ["0%", "0.5%", "1%", "1.5%"])
    }

    @Test func latestTextNamesEachLineAndMarksUnknownValues() {
        let reading = Reading(timestamp: 1, temperature: nil, memoryPercent: 64, diskPercent: 16.55, load: 0.42, freshFor: nil,
                              network: Throughput(down: 3_640, up: 587))
        #expect(HistoryMetric.load.latestText(reading) == "0.42")
        #expect(HistoryMetric.cpu.latestText(reading) == "--")
        #expect(HistoryMetric.memory.latestText(reading) == "64.0%")
        #expect(HistoryMetric.network.latestText(reading) == "Received 3.6 K/s · Sent 587 B/s")
    }

    @Test @MainActor func workThatNeverAnswersStopsAtItsTimeLimit() async {
        #expect(await completes(within: .seconds(30)) {})
        #expect(await !completes(within: .milliseconds(50)) { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } })
    }

    @Test @MainActor func workThatPassesItsTimeLimitIsCancelled() async {
        let (results, result) = AsyncStream.makeStream(of: Bool.self)
        #expect(await !completes(within: .milliseconds(50)) {
            try? await Task.sleep(for: .seconds(60))
            result.yield(Task.isCancelled)
        })
        #expect(await results.first { _ in true } == true)
    }

    @Test func equalReadingsStillGiveTheChartAnAxis() {
        #expect(HistoryMetric.temperature.smallestAxis(around: [45, 45]) == [44, 46])
        #expect(HistoryMetric.network.smallestAxis(around: [0]) == [0, 100])
    }

    @Test func readingsAreFormattedForTheCard() {
        #expect([0, 587, 3_640, 999_960, 254_400_000].map(ReadingText.rate) == ["0 B/s", "587 B/s", "3.6 K/s", "1 M/s", "254.4 M/s"])
        #expect([8_110_000_000, 12_000_000_000_000].map(ReadingText.size) == ["8.1 GB", "12 TB"])
        #expect([30, 1_140, 35_160, 24_597_660].map(ReadingText.uptime) == ["<1m", "19m", "9h 46m", "284d 16h 41m"])
    }

    private func summary(_ name: String, id: UUID? = nil, observedAt: Date? = nil, isOffline: Bool = false) -> WidgetHostSummary {
        WidgetHostSummary(name: name, observedAt: observedAt, isOffline: isOffline, temperatureCelsius: 41, alertCount: 1, id: id,
                          cpuPercent: 12, memoryPercent: 34, uptimeSeconds: 60)
    }

    @Test func widgetCacheSavedBeforeTheNewFieldsStillDecodes() throws {
        let json = """
        [{"name":"NAS","observedAt":100,"isOffline":false,"temperatureCelsius":41,"alertCount":2,"freshnessWindow":300,
          "endpoint":{"url":"https://nas.example","token":"widget-token"}},
         {"name":"App","isOffline":true,"alertCount":0}]
        """
        let hosts = try JSONDecoder().decode([WidgetHostSummary].self, from: Data(json.utf8))
        let nas = try #require(hosts.first)
        #expect(nas.temperatureCelsius == 41 && nas.alertCount == 2)
        #expect(nas.endpoint == .collector(CollectorEndpoint(url: try #require(URL(string: "https://nas.example")), token: "widget-token")))
        #expect(nas.id == nil && nas.cpuPercent == nil && nas.network == nil)
        #expect(WidgetContent(cache: .success(hosts), choice: nil) == .server(nas))
        #expect(hosts.last?.health(at: .now) == .offline)
    }

    @Test func widgetShowsTheChosenServerAndNeverAnotherOne() {
        let nas = summary("Server", id: UUID()), app = summary("Server", id: UUID())
        #expect(WidgetContent(cache: .success([nas, app]), choice: nil) == .server(nas))
        #expect(WidgetContent(cache: .success([nas, app]), choice: app.id) == .server(app))
        #expect(WidgetContent(cache: .success([nas]), choice: app.id) == .removed)
        #expect(WidgetContent(cache: .success([]), choice: app.id) == .removed)
        #expect(WidgetContent(cache: .success([]), choice: nil) == .waiting)
        #expect(WidgetContent(cache: .failure(CocoaError(.fileReadUnknown)), choice: app.id) == .waiting)
    }

    @Test func widgetReceivesEveryReadingOfTheServer() throws {
        let host = try Host.ssh(id: UUID(), name: "NAS", address: "nas.example", username: "monitor", port: 22,
                                fingerprint: "SHA256:" + String(repeating: "A", count: 43), controlsEnabled: false)
        let sample = Reading(timestamp: 100, temperature: 41, memoryPercent: 34, diskPercent: 17, load: 0.5, freshFor: 90,
                             cpuPercent: 12, network: Throughput(down: 1, up: 2), diskIO: Throughput(down: 3, up: 4))
        let snapshot = Snapshot(sample: sample, history: [], alerts: ["Hot"], containers: [], controlsEnabled: false,
                                containersError: nil, system: SystemInfo(osID: "debian", cores: 4, memoryBytes: 8, diskBytes: 9, uptimeSeconds: 60))
        let endpoint = WidgetEndpoint.ssh(SSHEndpoint(url: host.url, fingerprint: "SHA256:A", credentialKey: host.credentialKey))
        let published = WidgetHostSummary(id: host.id, name: host.name, snapshot: snapshot, isOffline: false, endpoint: endpoint)
        let received = try JSONDecoder().decode(WidgetHostSummary.self, from: JSONEncoder().encode(published))
        #expect(received == WidgetHostSummary(
            name: "NAS", observedAt: Date(timeIntervalSince1970: 100), isOffline: false, temperatureCelsius: 41, alertCount: 1,
            endpoint: endpoint, freshnessWindow: 90, id: host.id, osID: "debian", cpuPercent: 12, memoryPercent: 34, diskPercent: 17, cores: 4,
            memoryBytes: 8, diskBytes: 9, uptimeSeconds: 60, load: 0.5,
            network: Throughput(down: 1, up: 2), diskIO: Throughput(down: 3, up: 4)))

        let unread = WidgetHostSummary(id: host.id, name: host.name, snapshot: nil, isOffline: false, endpoint: nil)
        #expect(unread.health(at: .now) == .unknown && unread.cpuPercent == nil && unread.temperatureCelsius == nil)
    }

    @Test func collectorReadingDropsValuesThatTheCollectorDidNotSend() throws {
        let old = summary("NAS", id: UUID(), observedAt: Date(timeIntervalSince1970: 100), isOffline: true)
        let earlier = try JSONDecoder().decode(CollectorSummary.self, from: Data(#"{"timestamp":200,"temperature":44,"alertCount":0,"freshFor":300}"#.utf8))
        let reading = old.replacingReading(with: earlier)
        #expect(reading.id == old.id && reading.observedAt == Date(timeIntervalSince1970: 200) && !reading.isOffline)
        #expect(reading.temperatureCelsius == 44 && reading.memoryPercent == nil && reading.uptimeSeconds == nil)

        let current = try JSONDecoder().decode(CollectorSummary.self, from: Data(
            #"{"timestamp":200,"temperature":null,"alertCount":0,"freshFor":300,"memoryPercent":50,"diskPercent":60,"load":0.7}"#.utf8))
        let full = old.replacingReading(with: current)
        #expect(full.memoryPercent == 50 && full.diskPercent == 60 && full.load == 0.7 && full.temperatureCelsius == nil)
    }

    @Test func offlineServerKeepsItsLastReadingAndTime() {
        let host = summary("NAS", observedAt: Date(timeIntervalSince1970: 100))
        #expect(host.offline().health(at: Date(timeIntervalSince1970: 101)) == .offline)
        #expect(host.offline().memoryPercent == 34 && host.offline().observedAt == host.observedAt)
    }

    @Test func offlineCollectorShowsTheNewestReadingThatTheWidgetHas() throws {
        let published = summary("NAS", observedAt: Date(timeIntervalSince1970: 100))
        func read(at time: Int) throws -> CollectorSummary {
            try JSONDecoder().decode(CollectorSummary.self, from: Data(#"{"timestamp":\#(time),"alertCount":0,"memoryPercent":80}"#.utf8))
        }
        let newer = published.offline(lastRead: try read(at: 200)), older = published.offline(lastRead: try read(at: 50))
        #expect(newer.isOffline && newer.memoryPercent == 80 && newer.observedAt == Date(timeIntervalSince1970: 200))
        #expect(older.isOffline && older.memoryPercent == 34 && older.observedAt == published.observedAt)
    }

    @Test func widgetChangesWhenAReadingBecomesStaleAndWhenItsDayEnds() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let hour = 3_600.0, now = Date(timeIntervalSince1970: 22 * hour)
        let host = summary("NAS", observedAt: now)
        let stale = now.addingTimeInterval(300), midnight = Date(timeIntervalSince1970: 24 * hour)
        #expect(host.displayChanges(after: now, calendar: calendar) == [stale, midnight])
        #expect(host.displayChanges(after: stale, calendar: calendar) == [midnight])
        #expect(host.offline().displayChanges(after: now, calendar: calendar) == [midnight])
        #expect(host.health(at: now) == .alert && host.health(at: stale) == .stale)
        #expect(ReadingText.timeOrDay(now, at: stale, calendar: calendar).contains(":"))
        #expect(!ReadingText.timeOrDay(now, at: midnight, calendar: calendar).contains(":"))
    }

    @Test func shortUptimeKeepsTheLargestUnit() {
        #expect([30, 1_140, 35_160, 24_597_660].map(ReadingText.shortUptime) == ["<1m", "19m", "9h", "284d"])
    }
}
