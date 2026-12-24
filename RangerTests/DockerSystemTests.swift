import Foundation
import Testing
@testable import Ranger

struct DockerSystemTests {
    private static let engine = #"""
    engine={"ServerVersion":"29.1.0","OperatingSystem":"Debian GNU/Linux 12 (bookworm)","NCPU":8,"MemTotal":16000000000,"Images":10,\#
    "KernelVersion":"6.1.0-example","Architecture":"x86_64","Driver":"overlay2","CgroupDriver":"systemd","CgroupVersion":"2",\#
    "LoggingDriver":"json-file","DockerRootDir":"/srv/docker"}
    """#
    private static let disk = """
    disk={"Active":"4","Reclaimable":"1.5GB (75%)","Size":"2GB","TotalCount":"10","Type":"Images"}
    disk={"Active":"3","Reclaimable":"0B (0%)","Size":"250.5MB","TotalCount":"3","Type":"Containers"}
    disk={"Active":"0","Reclaimable":"0B","Size":"0B","TotalCount":"1","Type":"Local Volumes"}
    disk={"Active":"0","Reclaimable":"0B","Size":"0B","TotalCount":"0","Type":"Build Cache"}
    disk=ok
    """
    private static let image = String(repeating: "a", count: 64)
    private static let events = """
    event={"time":1797900000,"type":"container","action":"start","name":"web"}
    event={"time":1797900060,"type":"container","action":"health_status: healthy","name":"web"}
    event={"time":1797900120,"type":"image","action":"delete","name":"sha256:\(image)"}
    event={"time":1797900120,"type":"volume","action":"destroy","name":"old_downloads"}
    events=ok
    """

    private func system(_ parts: String...) throws -> DockerSystem { try DockerSystem(parts.joined(separator: "\n")) }

    @Test func readsTheEngine() throws {
        let engine = try system(Self.engine).engine
        #expect([engine.version, engine.os, engine.kernel] == ["29.1.0", "Debian GNU/Linux 12 (bookworm)", "6.1.0-example"])
        #expect([engine.architecture, engine.storageDriver, engine.loggingDriver] == ["x86_64", "overlay2", "json-file"])
        #expect([engine.cgroupDriver, engine.cgroupVersion, engine.rootDirectory] == ["systemd", "2", "/srv/docker"])
        #expect(engine.cpus == 8 && engine.images == 10 && engine.memoryBytes == 16_000_000_000)
    }

    @Test func readsTheDiskUseOfEachKind() throws {
        let use = try #require(try system(Self.engine, Self.disk).diskUse)
        #expect(use.map(\.kind) == [.images, .containers, .volumes, .buildCache])
        #expect(use.map(\.count) == [10, 3, 1, 0])
        #expect(use.map(\.activeCount) == [4, 3, 0, 0])
        #expect(use.map(\.bytes) == [2_000_000_000, 250_500_000, 0, 0])
        #expect(use.totalBytes == 2_250_500_000)
        #expect(use.reclaimableBytes == 1_500_000_000)
        #expect(abs(use.reclaimableShare - 0.6665) < 0.001)
    }

    @Test func anUnknownSizeLeavesTheTotalUnknown() throws {
        let row = #"disk={"Active":"1","Reclaimable":"N/A","Size":"N/A","TotalCount":"1","Type":"Images"}"#
        let use = try #require(try system(Self.engine, Self.disk, row).diskUse)
        #expect(use.totalBytes == nil && use.reclaimableBytes == nil && use.reclaimableShare == 0)
    }

    @Test func showsTheNewestEventFirst() throws {
        let events = try #require(try system(Self.engine, Self.events).events)
        #expect(events.map(\.action) == ["destroy", "delete", "health_status: healthy", "start"])
        #expect(events.map(\.name) == ["old_downloads", "aaaaaaaaaaaa", "web", "web"])
        #expect(events.last?.date == Date(timeIntervalSince1970: 1_797_900_000))
        #expect(events.matching("WEB").count == 2)
        #expect(events.matching("volume").map(\.name) == ["old_downloads"])
    }

    @Test func aPartThatFailedIsUnavailableAndNotEmpty() throws {
        let engineOnly = try system(Self.engine)
        #expect(engineOnly.diskUse == nil && engineOnly.events == nil)
        #expect(try system(Self.engine, "events=ok").events == [])
        #expect(try system(Self.engine, "event={\"time\":1}", "events=ok").events == nil)
        let interrupted = Self.disk.replacingOccurrences(of: "disk=ok", with: "")
        #expect(try system(Self.engine, interrupted, Self.events).diskUse == nil)
    }

    @Test func anUnavailableDockerIsAnError() {
        #expect(throws: RangerError.self) { try system("") }
        #expect(throws: RangerError.self) { try system(#"engine={"ServerVersion":"","NCPU":0}"#, Self.disk) }
    }
}
