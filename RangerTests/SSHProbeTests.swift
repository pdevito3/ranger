import Foundation
import Network
import Testing
@testable import Ranger

struct SSHProbeTests {
    private static let api = String(repeating: "a", count: 64)
    private static let job = String(repeating: "b", count: 64)

    private static let first = """
    timestamp=1797909309
    physical= eth0 eth1
    uptime=1000.00
    cpu=100 0 50 800 50 0 0 0 0 0
    net.lo=900 900
    net.eth0=1000 2000
    net.eth1=500 100
    net.br0=1500 2100
    disk.sda=100 200
    disk.nvme0n1=10 20
    memorykb=8000000
    memory=60
    rootdisk=11
    diskkb=1000
    disk=17
    load=0.40
    temperature=47
    os.PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
    os.ID=debian
    cores=4
    {"ID":"\(api)","Names":"api","Image":"api:1","State":"running","Status":"Up 3 days (healthy)",\
    "Ports":"0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 53:53/udp, 0.0.0.0:53->53/udp, 9000/tcp",\
    "Labels":"maintainer=Ada, Grace,com.docker.compose.project=media,com.docker.compose.service=web,com.docker.compose.oneoff=True,\
    com.docker.compose.project.config_files=/srv/compose.yml,/srv/override.yml,com.docker.compose.version=2"}
    {"ID":"\(job)","Names":"job","Image":"job:1","State":"exited","Status":"Exited (0) 2 days ago","Ports":"","Labels":"a=1,ranger.sender=1,b=2"}
    docker=ok
    dockerversion=29.1.0
    images=12
    stats=\(api) 142.50% 312.5MiB / 7.6GiB
    """

    private static let second = """
    timestamp=1797909311
    physical= eth0 eth1
    uptime=1002.00
    cpu=130 0 70 940 60 0 0 0 0 0
    net.lo=9900 9900
    net.eth0=5000 3000
    net.eth1=1500 300
    net.br0=6500 3300
    disk.sda=108 216
    disk.nvme0n1=10 40
    memorykb=8000000
    memory=66.25
    rootdisk=11
    diskkb=1000
    disk=17
    load=0.42
    temperature=48.5
    """

    private static func edited(_ frame: String, _ changes: [String: String]) -> String {
        frame.split(separator: "\n").compactMap { line -> String? in
            let name = String(line.prefix { $0 != "=" })
            guard let value = changes[name] else { return String(line) }
            return value.isEmpty ? nil : name + "=" + value
        }
        .joined(separator: "\n")
    }

    private func sample(first: [String: String] = [:], second: [String: String] = [:]) throws -> ServerSample {
        var live = LiveSamples()
        #expect(try live.consume(Self.edited(Self.first, first)) == nil)
        return try #require(try live.consume(Self.edited(Self.second, second)))
    }

    @Test func derivesRatesFromTwoFrames() throws {
        let reading = try sample().reading
        #expect(reading.cpuPercent == 25)
        #expect(reading.network == Throughput(down: 2500, up: 600))
        #expect(reading.diskIO == Throughput(down: 2048, up: 9216))
        #expect(reading.temperature == 48.5)
        #expect(reading.memoryPercent == 66.25)
        #expect(reading.diskPercent == 17 && reading.rootDiskPercent == 11)
    }

    @Test func eachFrameIsComparedWithTheFrameBeforeIt() throws {
        var live = LiveSamples()
        _ = try live.consume(Self.first)
        _ = try live.consume(Self.second)
        let third = try #require(try live.consume(Self.edited(Self.second, [
            "uptime": "1006.00", "net.eth0": "5400 3000", "cpu": "130 0 70 1340 60 0 0 0 0 0"])))
        #expect(third.reading.network == Throughput(down: 100, up: 0))
        #expect(third.reading.cpuPercent == 0)
        #expect(third.system.uptimeSeconds == 1006)
    }

    @Test func aFrameWithoutDockerKeepsTheLastContainersAndSystemFacts() throws {
        var live = LiveSamples()
        _ = try live.consume(Self.first)
        for _ in 1...3 {
            let sample = try #require(try live.consume(Self.second))
            #expect(sample.containers.map(\.name) == ["api", "job"] && sample.containersError == nil)
            #expect(sample.system.osID == "debian" && sample.system.imageCount == 12)
        }
        let failed = try #require(try live.consume(Self.second + "\ndocker=unavailable"))
        #expect(failed.containers.isEmpty && failed.containersError != nil)
        #expect(try live.consume(Self.second)?.containersError != nil)
        #expect(try live.consume(Self.first)?.containers.count == 2)
    }

    @Test func countsUnbridgedInterfacesWhenNoneIsPhysical() throws {
        var live = LiveSamples()
        let frames = [Self.first, Self.second].map {
            Self.edited($0, ["physical": " "]).replacingOccurrences(of: "br0", with: "veth12").replacingOccurrences(of: "eth1=", with: "tailscale0=")
        }
        _ = try live.consume(frames[0])
        let reading = try #require(try live.consume(frames[1])).reading
        #expect(reading.network == Throughput(down: 2000, up: 500))
        #expect(reading.diskIO == nil)
    }

    @Test(arguments: [("net.eth0", "10 3000"), ("net.eth1", "1500 0")])
    func networkCounterGoingBackwardsGivesNoRate(name: String, value: String) throws {
        let reading = try sample(second: [name: value]).reading
        #expect(reading.network == nil)
        #expect(reading.diskIO != nil && reading.cpuPercent != nil)
    }

    @Test func otherCountersGoingBackwardsGiveNoValue() throws {
        #expect(try sample(second: ["disk.sda": "108 0"]).reading.diskIO == nil)
        #expect(try sample(second: ["cpu": "10 0 5 80 5 0 0 0 0 0"]).reading.cpuPercent == nil)
        let restarted = try sample(second: ["uptime": "3.00"]).reading
        #expect(restarted.network == nil && restarted.diskIO == nil)
    }

    @Test func missingCountersAreUnknownInsteadOfZero() throws {
        var live = LiveSamples()
        _ = try live.consume("timestamp=1797909309\ndocker=unavailable")
        let sample = try #require(try live.consume("timestamp=1797909311"))
        #expect(sample.reading.cpuPercent == nil && sample.reading.network == nil && sample.reading.diskIO == nil)
        #expect(sample.system == SystemInfo())
        #expect(sample.containersError != nil)
    }

    @Test func readsSystemFacts() throws {
        #expect(try sample().system == SystemInfo(
            osID: "debian", osName: "Debian GNU/Linux 12 (bookworm)", cores: 4, memoryBytes: 8_192_000_000,
            diskBytes: 1_024_000, uptimeSeconds: 1002, dockerVersion: "29.1.0", imageCount: 12))
    }

    @Test(arguments: [("Debian GNU/Linux 12 (bookworm)", "Debian 12"), ("Ubuntu 24.04.1 LTS", "Ubuntu 24.04.1")])
    func shortensTheSystemName(name: String, short: String) {
        #expect(SystemInfo(osName: name).shortName == short)
    }

    @Test func readsContainersWithPortsComposeLabelsAndUsage() throws {
        let containers = try sample().containers
        let api = try #require(containers.first)
        #expect(api.ports?.map(\.label) == ["53:53/udp", "8080:80"])
        #expect(api.project == "media" && api.service == "web")
        #expect(api.isOneOff == true)
        #expect(containers.map { $0.isAlertSender == true } == [false, true])
        #expect(api.composeFile == "/srv/compose.yml,/srv/override.yml")
        #expect(api.cpuPercent == 142.5)
        #expect(api.memoryBytes == 327_680_000)
        #expect(api.health == .healthy)
        let job = try #require(containers.last)
        #expect(job.ports == [] && job.project == nil && job.cpuPercent == nil && job.memoryBytes == nil)
    }

    @Test(arguments: ["dockerversion", "images", "stats"])
    func aFailedDockerDetailLeavesOnlyItsOwnFieldUnknown(name: String) throws {
        let sample = try sample(first: [name: ""])
        #expect(sample.containersError == nil && sample.containers.count == 2)
        #expect((sample.system.dockerVersion == nil) == (name == "dockerversion"))
        #expect((sample.system.imageCount == nil) == (name == "images"))
        #expect((sample.containers.first?.cpuPercent == nil) == (name == "stats"))
    }

    @Test func unknownUsageFromDockerStaysUnknown() throws {
        let container = try #require(try sample(first: ["stats": "\(Self.api) -- -- / --"]).containers.first)
        #expect(container.cpuPercent == nil && container.memoryBytes == nil)
        let unaccounted = try #require(try sample(first: ["stats": "\(Self.api) 1.50% 0B / 0B"]).containers.first)
        #expect(unaccounted.cpuPercent == 1.5 && unaccounted.memoryBytes == nil)
    }

    @Test(arguments: [("7.629GiB", nil), ("7.63GiB", nil), ("0B", nil), ("--", nil), ("512MiB", 536_870_912), ("7.5GiB", 8_053_063_680)])
    func theMemoryOfTheServerIsNotTheLimitOfAContainer(limit: String, expected: Double?) throws {
        let container = try #require(try sample(first: ["stats": "\(Self.api) 1.50% 500MiB / \(limit)"]).containers.first)
        #expect(container.memoryLimitBytes == expected)
    }

    @Test func aLimitIsUnknownWithoutTheMemoryOfTheServer() throws {
        let stats = "\(Self.api) 1.50% 500MiB / 512MiB"
        let container = try #require(try sample(first: ["stats": stats, "memorykb": ""]).containers.first)
        #expect(container.memoryBytes == 524_288_000 && container.memoryLimitBytes == nil)
    }

    @Test func anImpossibleUptimeIsUnknown() throws {
        #expect(try sample(second: ["uptime": "1e300"]).system.uptimeSeconds == nil)
    }

    @Test func unavailableDockerKeepsTheReading() throws {
        let sample = try sample(first: ["docker": "unavailable"])
        #expect(sample.containers.isEmpty && sample.containersError != nil)
        #expect(sample.reading.cpuPercent == 25)
    }

    @Test func outputWithoutATimestampIsRejected() {
        var live = LiveSamples()
        #expect(throws: RangerError.self) { try live.consume("Welcome to the NAS") }
    }

    @Test func framesSurviveAnySplitOfTheirBytes() throws {
        let bytes = Array("name=caf\u{e9}\nframe=end\nname=two frame=end\nframe=end\nname=thr".utf8)
        for size in 1...bytes.count {
            var splitter = FrameSplitter()
            let frames = try stride(from: 0, to: bytes.count, by: size).flatMap {
                try splitter.append(bytes[$0..<min($0 + size, bytes.count)])
            }
            #expect(frames == ["name=caf\u{e9}", "name=two frame=end"])
        }
    }

    @Test func theSizeLimitAppliesToEachFrame() throws {
        var splitter = FrameSplitter()
        let frame = Array((String(repeating: "x", count: FrameSplitter.largestFrame - 100) + "\nframe=end\n").utf8)
        for _ in 1...3 { #expect(try splitter.append(frame).count == 1) }
        _ = try splitter.append(frame.prefix(FrameSplitter.largestFrame - 100))
        #expect(throws: RangerError.self) { try splitter.append(Array(repeating: 120, count: 101)) }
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
