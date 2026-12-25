import Foundation
import Testing
@testable import Ranger

struct SSHWidgetRecordTests {
    private func time(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    private func published(at seconds: Double?, cpu: Double = 1, isOffline: Bool = false, name: String = "NAS") -> WidgetHostSummary {
        WidgetHostSummary(name: name, observedAt: seconds.map(time), isOffline: isOffline, temperatureCelsius: nil, alertCount: 0, cpuPercent: cpu)
    }

    private func sample(cpu: Double, temperature: Double? = 41, memory: Double = 20, disk: Double = 30,
                        containers: [ManagedContainer] = []) -> ServerSample {
        let reading = Reading(timestamp: 1, temperature: temperature, memoryPercent: memory, diskPercent: disk, load: 1, freshFor: nil, cpuPercent: cpu)
        return ServerSample(reading: reading, system: SystemInfo(osID: "debian"), containers: containers, containersError: nil)
    }

    private func shown(_ plan: SSHWidgetRecord.Plan) -> WidgetHostSummary? {
        if case .show(let host) = plan { host } else { nil }
    }

    @Test func readsTheServerUnlessAReadingIsYoungerThanOneMinute() {
        var record = SSHWidgetRecord()
        #expect(record.plan(for: published(at: nil), at: time(1000)) == .read)
        #expect(record.plan(for: published(at: 940), at: time(1000)) == .read)
        #expect(shown(record.plan(for: published(at: 941, cpu: 7), at: time(1000)))?.cpuPercent == 7)
        // The clock of the phone can move back.
        #expect(record.plan(for: published(at: 1001), at: time(1000)) == .read)

        _ = record.succeeded(with: sample(cpu: 8), from: published(at: 100), at: time(1000))
        #expect(shown(record.plan(for: published(at: 100), at: time(1059)))?.cpuPercent == 8)
        #expect(record.plan(for: published(at: 100), at: time(1060)) == .read)
    }

    @Test func aNewReadingShowsAsOnlineForHalfAnHour() {
        var record = SSHWidgetRecord()
        let host = record.succeeded(with: sample(cpu: 8), from: published(at: 100, isOffline: true), at: time(1000))
        #expect(host.cpuPercent == 8 && host.observedAt == time(1000) && host.osID == "debian" && host.name == "NAS")
        #expect(host.health(at: time(1000 + 1799)) == .healthy && host.health(at: time(1000 + 1800)) == .stale)
    }

    @Test func aFailedReadShowsTheNewestReadingAsOffline() {
        var record = SSHWidgetRecord()
        _ = record.succeeded(with: sample(cpu: 8), from: published(at: 100), at: time(1000))
        let own = record.failed(from: published(at: 900, name: "New name"), passwordRefused: false, at: time(1900))
        #expect(own.cpuPercent == 8 && own.name == "New name" && own.health(at: time(2000)) == .offline)
        let fromApp = record.failed(from: published(at: 1100, cpu: 9), passwordRefused: false, at: time(1900))
        #expect(fromApp.cpuPercent == 9 && fromApp.health(at: time(2000)) == .offline)
    }

    @Test func aFailedReadWaitsOneMinuteUnlessTheAppHasANewReading() {
        var record = SSHWidgetRecord()
        _ = record.failed(from: published(at: 100), passwordRefused: false, at: time(1000))
        #expect(shown(record.plan(for: published(at: 100), at: time(1059)))?.isOffline == true)
        #expect(shown(record.plan(for: published(at: 1030), at: time(1059)))?.isOffline == false)
        #expect(record.plan(for: published(at: 100), at: time(1060)) == .read)
    }

    @Test(arguments: [nil, 900.0]) func aRefusedLoginWaitsForANewerReadingFromTheApp(observedAt: Double?) throws {
        var record = SSHWidgetRecord()
        _ = record.failed(from: published(at: observedAt), passwordRefused: true, at: time(1900))
        record = try JSONDecoder().decode(SSHWidgetRecord.self, from: JSONEncoder().encode(record))
        #expect(shown(record.plan(for: published(at: observedAt), at: time(90_000)))?.isOffline == true)
        #expect(record.plan(for: published(at: 1200), at: time(90_000)) == .read)
    }

    @Test func aRefusedLoginStaysBlockedWhenTheAppAlsoFails() {
        var record = SSHWidgetRecord()
        _ = record.failed(from: published(at: 900), passwordRefused: true, at: time(1900))
        #expect(shown(record.plan(for: published(at: 900, isOffline: true), at: time(90_000)))?.isOffline == true)
    }

    @Test func alertsMatchTheAppWithoutTheOnesThatNeedFiveMinutes() {
        var record = SSHWidgetRecord()
        func alerts(_ sample: ServerSample) -> Int { record.succeeded(with: sample, from: published(at: nil), at: time(1000)).alertCount }
        #expect(alerts(sample(cpu: 1, temperature: 95, memory: 95)) == 0)
        let dead = ManagedContainer(id: "a", name: "db", image: "db", state: "dead")
        #expect(alerts(sample(cpu: 1, temperature: nil, disk: 91, containers: [dead])) == 3)
    }
}
