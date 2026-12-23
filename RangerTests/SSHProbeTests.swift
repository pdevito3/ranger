import Foundation
import Network
import Testing
@testable import Ranger

struct SSHProbeTests {
    private static let api = String(repeating: "a", count: 64)
    private static let job = String(repeating: "b", count: 64)

    private static let output = """
    timestamp=1797909309
    physical= eth0 eth1
    uptime.1=1000.00
    cpu.1=100 0 50 800 50 0 0 0 0 0
    net.1.lo=900 900
    net.1.eth0=1000 2000
    net.1.eth1=500 100
    net.1.br0=1500 2100
    disk.1.sda=100 200
    disk.1.nvme0n1=10 20
    uptime.2=1002.00
    cpu.2=130 0 70 940 60 0 0 0 0 0
    net.2.lo=9900 9900
    net.2.eth0=5000 3000
    net.2.eth1=1500 300
    net.2.br0=6500 3300
    disk.2.sda=108 216
    disk.2.nvme0n1=10 40
    os.PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
    os.ID=debian
    cores=4
    memorykb=8000000
    memory=66.25
    diskkb=1000
    rootdisk=11
    disk=17
    load=0.42
    temperature=48.5
    {"ID":"\(api)","Names":"api","Image":"api:1","State":"running","Status":"Up 3 days (healthy)",\
    "Ports":"0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 53:53/udp, 0.0.0.0:53->53/udp, 9000/tcp",\
    "Labels":"maintainer=Ada, Grace,com.docker.compose.project=media,com.docker.compose.service=web,com.docker.compose.oneoff=True,\
    com.docker.compose.project.config_files=/srv/compose.yml,/srv/override.yml,com.docker.compose.version=2"}
    {"ID":"\(job)","Names":"job","Image":"job:1","State":"exited","Status":"Exited (0) 2 days ago","Ports":"","Labels":""}
    docker=ok
    dockerversion=29.1.0
    images=12
    stats=\(api) 142.50% 312.5MiB / 7.6GiB
    """

    private func edited(_ changes: [String: String]) throws -> ServerSample {
        let lines = Self.output.split(separator: "\n").compactMap { line -> String? in
            let name = String(line.prefix { $0 != "=" })
            guard let value = changes[name] else { return String(line) }
            return value.isEmpty ? nil : name + "=" + value
        }
        return try SSHProbe.parse(lines.joined(separator: "\n"))
    }

    @Test func derivesRatesFromTheTwoCounterReadings() throws {
        let reading = try SSHProbe.parse(Self.output).reading
        #expect(reading.cpuPercent == 25)
        #expect(reading.network == Throughput(down: 2500, up: 600))
        #expect(reading.diskIO == Throughput(down: 2048, up: 9216))
        #expect(reading.temperature == 48.5)
        #expect(reading.memoryPercent == 66.25)
        #expect(reading.diskPercent == 17 && reading.rootDiskPercent == 11)
    }

    @Test func countsUnbridgedInterfacesWhenNoneIsPhysical() throws {
        let output = Self.output.replacingOccurrences(of: "br0", with: "veth12").replacingOccurrences(of: "eth1=", with: "tailscale0=")
        let reading = try SSHProbe.parse(output.replacingOccurrences(of: "physical= eth0 eth1", with: "physical=")).reading
        #expect(reading.network == Throughput(down: 2000, up: 500))
        #expect(reading.diskIO == nil)
    }

    @Test(arguments: [("net.2.eth0", "10 3000"), ("net.2.eth1", "1500 0")])
    func networkCounterGoingBackwardsGivesNoRate(name: String, value: String) throws {
        let reading = try edited([name: value]).reading
        #expect(reading.network == nil)
        #expect(reading.diskIO != nil && reading.cpuPercent != nil)
    }

    @Test func otherCountersGoingBackwardsGiveNoValue() throws {
        #expect(try edited(["disk.2.sda": "108 0"]).reading.diskIO == nil)
        #expect(try edited(["cpu.2": "10 0 5 80 5 0 0 0 0 0"]).reading.cpuPercent == nil)
        let restarted = try edited(["uptime.2": "3.00"]).reading
        #expect(restarted.network == nil && restarted.diskIO == nil)
    }

    @Test func missingCountersAreUnknownInsteadOfZero() throws {
        let sample = try SSHProbe.parse("timestamp=1797909309\ndocker=unavailable")
        #expect(sample.reading.cpuPercent == nil && sample.reading.network == nil && sample.reading.diskIO == nil)
        #expect(sample.system == SystemInfo())
        #expect(sample.containersError != nil)
    }

    @Test func readsSystemFacts() throws {
        #expect(try SSHProbe.parse(Self.output).system == SystemInfo(
            osID: "debian", osName: "Debian GNU/Linux 12 (bookworm)", cores: 4, memoryBytes: 8_192_000_000,
            diskBytes: 1_024_000, uptimeSeconds: 1002, dockerVersion: "29.1.0", imageCount: 12))
    }

    @Test(arguments: [("Debian GNU/Linux 12 (bookworm)", "Debian 12"), ("Ubuntu 24.04.1 LTS", "Ubuntu 24.04.1")])
    func shortensTheSystemName(name: String, short: String) {
        #expect(SystemInfo(osName: name).shortName == short)
    }

    @Test func readsContainersWithPortsComposeLabelsAndUsage() throws {
        let containers = try SSHProbe.parse(Self.output).containers
        let api = try #require(containers.first)
        #expect(api.ports?.map(\.label) == ["53:53/udp", "8080:80"])
        #expect(api.project == "media" && api.service == "web")
        #expect(api.isOneOff == true)
        #expect(api.composeFile == "/srv/compose.yml,/srv/override.yml")
        #expect(api.cpuPercent == 142.5)
        #expect(api.memoryBytes == 327_680_000)
        #expect(api.health == .healthy)
        let job = try #require(containers.last)
        #expect(job.ports == [] && job.project == nil && job.cpuPercent == nil && job.memoryBytes == nil)
    }

    @Test(arguments: ["dockerversion", "images", "stats"])
    func aFailedDockerDetailLeavesOnlyItsOwnFieldUnknown(name: String) throws {
        let sample = try edited([name: ""])
        #expect(sample.containersError == nil && sample.containers.count == 2)
        #expect((sample.system.dockerVersion == nil) == (name == "dockerversion"))
        #expect((sample.system.imageCount == nil) == (name == "images"))
        #expect((sample.containers.first?.cpuPercent == nil) == (name == "stats"))
    }

    @Test func unknownUsageFromDockerStaysUnknown() throws {
        let container = try #require(try edited(["stats": "\(Self.api) -- -- / --"]).containers.first)
        #expect(container.cpuPercent == nil && container.memoryBytes == nil)
        let unaccounted = try #require(try edited(["stats": "\(Self.api) 1.50% 0B / 0B"]).containers.first)
        #expect(unaccounted.cpuPercent == 1.5 && unaccounted.memoryBytes == nil)
    }

    @Test func anImpossibleUptimeIsUnknown() throws {
        #expect(try edited(["uptime.2": "1e300"]).system.uptimeSeconds == nil)
    }

    @Test func unavailableDockerKeepsTheReading() throws {
        let sample = try edited(["docker": "unavailable"])
        #expect(sample.containers.isEmpty && sample.containersError != nil)
        #expect(sample.reading.cpuPercent == 25)
    }

    @Test func outputWithoutATimestampIsRejected() {
        #expect(throws: RangerError.self) { try SSHProbe.parse("Welcome to the NAS") }
    }

    @Test func aConnectionThatDropsIsReportedInPlainWords() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.stateUpdateHandler = { if $0 == .ready { connection.cancel() } }
            connection.start(queue: .global())
        }
        let states = AsyncStream { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }
        _ = await states.first { $0 == .ready }
        let port = try #require(listener.port)
        let url = try #require(URL(string: "ssh://ranger@127.0.0.1:\(port.rawValue)"))
        let error = await #expect(throws: RangerError.self) {
            try await SSHConnection.run("true", url: url, password: "x", fingerprint: "SHA256:" + String(repeating: "A", count: 43))
        }
        #expect(error?.errorDescription?.hasPrefix("The connection to the server was lost.") == true)
    }

    @Test func aServerThatRefusesTheConnectionIsReportedInPlainWords() async throws {
        let closedPort = try #require(URL(string: "ssh://ranger@127.0.0.1:1"))
        let error = await #expect(throws: RangerError.self) {
            try await SSHConnection.run("true", url: closedPort, password: "x", fingerprint: "SHA256:" + String(repeating: "A", count: 43))
        }
        #expect(error?.errorDescription?.hasPrefix("Could not reach the server.") == true)
    }
}
