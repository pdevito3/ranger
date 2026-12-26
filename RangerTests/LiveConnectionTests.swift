import Foundation
import XCTest
@testable import Ranger

final class LiveConnectionTests: XCTestCase {
    private func samples(username: String, password: String = "simulator-only") throws -> AsyncThrowingStream<ServerSample, Error> {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let url = try Host.sshURL(address: "127.0.0.1", username: username, port: 18766)
        return SSHMonitor.samples(url: url, password: password, fingerprint: pin)
    }

    func testOneConnectionKeepsSendingNewReadings() async throws {
        var received: [ServerSample] = []
        for try await sample in try samples(username: "ranger") {
            received.append(sample)
            if received.count == 3 { break }
        }
        XCTAssertEqual(Set(received.compactMap(\.reading.network?.down)).count, 3)
        XCTAssertTrue(received.allSatisfy { $0.containers.count == 7 && $0.system.cores == 4 })
        let uptimes = received.compactMap(\.system.uptimeSeconds)
        XCTAssertEqual(uptimes[2] - uptimes[0], 4, accuracy: 1)
    }

    func testOneSampleHasEveryValueAndEndsAtItsLimit() async throws {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let endpoint = SSHEndpoint(url: try Host.sshURL(address: "127.0.0.1", username: "ranger", port: 18766), fingerprint: pin, credentialKey: UUID())
        let sample = try await SSHMonitor.sample(of: endpoint, password: "simulator-only", within: .seconds(20))
        XCTAssertNotNil(sample.reading.cpuPercent)
        XCTAssertNotNil(sample.reading.network)
        XCTAssertTrue(sample.containers.count == 7 && sample.system.osID == "debian")

        do {
            _ = try await SSHMonitor.sample(of: endpoint, password: "simulator-only", within: .seconds(1))
            XCTFail("Two frames take 2 seconds")
        } catch {
            XCTAssertEqual(error as? RangerError, SSHConnection.timedOut)
        }
    }

    func testOnlyARefusedPasswordNeedsNewSettings() async throws {
        for (username, password, needsNewSettings) in [("ranger", "wrong", true), ("flaky", "simulator-only", false)] {
            do {
                for try await _ in try samples(username: username, password: password) {}
                XCTFail("The stream must fail")
            } catch {
                XCTAssertEqual(SSHConnection.needsNewSettings(error), needsNewSettings, error.localizedDescription)
            }
        }
    }

    func testAConnectionThatEndsFailsTheStream() async throws {
        var count = 0
        do {
            for try await _ in try samples(username: "flaky") { count += 1 }
            XCTFail("The stream must report the lost connection")
        } catch {
            XCTAssertEqual(count, 3)
            XCTAssertTrue(error.localizedDescription.hasPrefix("The connection to the server was lost."), error.localizedDescription)
        }
    }

    @MainActor
    func testANewNameDuringAnActionKeepsTheRefreshAfterIt() async throws {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let fleet = FleetStore(), id = UUID()
        func save(as name: String) throws {
            try fleet.saveSSH(id: id, name: name, address: "127.0.0.1", username: "ranger", port: 18766,
                              password: "simulator-only", fingerprint: pin, controlsEnabled: true)
        }
        func jellyfin() -> ManagedContainer? { fleet.snapshots[id]?.containers.first { $0.name == "jellyfin" } }
        try save(as: "Before")
        let host = try XCTUnwrap(fleet.hosts.first { $0.id == id })
        defer { fleet.remove(host) }
        await fulfillment(of: [expectation(for: NSPredicate { _, _ in jellyfin() != nil }, evaluatedWith: nil)], timeout: 20)
        let before = try XCTUnwrap(jellyfin())
        let containers = [before]
        fleet.perform(ContainerRequest(action: .restart, name: "jellyfin", containers: containers, isWholeProject: false, host: host))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(fleet.running.action(on: containers, of: id), .restart)
        try save(as: "After")
        let ended = NSPredicate { _, _ in fleet.running.action(on: containers, of: id) == nil }
        await fulfillment(of: [expectation(for: ended, evaluatedWith: nil)], timeout: 60)

        XCTAssertTrue(fleet.commandFailures.isEmpty)
        XCTAssertNotEqual(jellyfin()?.status, before.status)
    }

    @MainActor
    func testADockerCommandCanOutliveItsConnection() async throws {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let fleet = FleetStore()
        func host(username: String) throws -> Host {
            let id = UUID()
            try fleet.saveSSH(id: id, name: username, address: "127.0.0.1", username: username, port: 18766,
                              password: "simulator-only", fingerprint: pin, controlsEnabled: true)
            return try XCTUnwrap(fleet.hosts.first { $0.id == id })
        }
        func reason(_ command: () async throws -> Void) async -> String? {
            do { try await command(); return nil } catch { return error.localizedDescription }
        }
        let slow = try host(username: "ubuntu"), flaky = try host(username: "flaky")
        defer { [slow, flaky].forEach(fleet.remove) }
        let agent = ManagedContainer(id: String(repeating: "1", count: 64), name: "portainer_agent", image: "", state: "running")

        let late = await reason { _ = try await SSHMonitor.cleanUp(CleanupRequest([.buildCache], host: slow), seconds: 10) }
        XCTAssertEqual(late, "Docker did not finish in time. It can still be working. Refresh to see the current state.")
        let refused = await reason { try await SSHMonitor.perform(.restart, on: [agent], host: slow) }
        XCTAssertEqual(refused, "Another Docker command from Ranger still runs on this server. Try again when it ends.")
        let lost = await reason { _ = try await SSHMonitor.cleanUp(CleanupRequest([.buildCache], host: flaky)) }
        XCTAssertEqual(lost, "The connection ended before Docker finished. Docker can still be working. Refresh to see the current state.")
    }

    @MainActor
    func testASenderForgetsARemovedServerBeforeItsLoginIsDeleted() async throws {
        let environment = ProcessInfo.processInfo.environment
        let pin = try XCTUnwrap(environment["RANGER_SSH_FINGERPRINT"])
        let phones = URL(filePath: try XCTUnwrap(environment["RANGER_FIXTURE"])).appending(path: "phones-alerts.json")
        let fleet = FleetStore(), id = UUID(), other = UUID(), double = UUID()
        func save(_ id: UUID, username: String, address: String = "127.0.0.1") throws {
            try fleet.saveSSH(id: id, name: username, address: address, username: username, port: 18766,
                              password: "simulator-only", fingerprint: pin)
        }
        func isKnown(_ id: UUID) -> Bool {
            let phones = (try? JSONSerialization.jsonObject(with: Data(contentsOf: phones)) as? [String: Any]) ?? [:]
            return phones[id.uuidString] != nil
        }
        func wait(for condition: @escaping () -> Bool) async {
            await fulfillment(of: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: 30)
        }
        func host(_ id: UUID) throws -> Host { try XCTUnwrap(fleet.hosts.first { $0.id == id }) }

        fleet.startLive()
        fleet.alertRegistrar.received(token: String(repeating: "0a", count: 32))
        try save(id, username: "alerts")
        try save(other, username: "ranger")
        await wait { isKnown(id) && fleet.alertRegistrar.registration(of: Host(id: id, name: "", url: phones)) != nil }

        let first = try host(id)
        try save(id, username: "alerts", address: "localhost")
        let second = try host(id)
        XCTAssertNotEqual(first.credentialKey, second.credentialKey)
        await wait { (try? Credentials.read(first.credentialKey)) == nil }
        await wait { isKnown(id) && fleet.alertRegistrar.registration(of: second) != nil }

        try save(double, username: "alerts")
        await wait { isKnown(double) && !isKnown(id) }
        fleet.remove(try host(double))
        await wait { isKnown(id) && !isKnown(double) }

        fleet.remove(second)
        XCTAssertFalse(fleet.hosts.contains { $0.id == id })
        XCTAssertNoThrow(try Credentials.read(second.credentialKey), "The app needs the login to unregister")
        await wait { (try? Credentials.read(second.credentialKey)) == nil }
        XCTAssertFalse(isKnown(id))

        let unknown = try host(other)
        fleet.remove(unknown)
        XCTAssertThrowsError(try Credentials.read(unknown.credentialKey))
        fleet.stopLive()
    }

    func testLogsContinueInANewConnection() async throws {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let host = try Host.ssh(id: UUID(), name: "Fixture", address: "127.0.0.1", username: "ranger", port: 18766, fingerprint: pin, controlsEnabled: false)
        try Credentials.save("simulator-only", for: host.credentialKey)
        defer { Credentials.remove(host.credentialKey) }
        let container = ManagedContainer(id: String(repeating: "1", count: 64), name: "web", image: "web", state: "running")
        var logs = ContainerLogs()
        for _ in 1...2 {
            let known = logs.lines.count
            for try await frame in try SSHMonitor.logs(of: [container], after: logs, on: host) {
                logs.append(frame)
                if logs.lines.count > max(known, 200) { break }
            }
        }
        let steps = logs.lines.compactMap { $0.text.firstMatch(of: #/request (\d+)/#).flatMap { Int($0.1) } }
        XCTAssertGreaterThan(steps.count, 190)
        XCTAssertEqual(steps, Array(Set(steps)).sorted())
        XCTAssertEqual(logs.lines.map(\.time), Array(Set(logs.lines.map(\.time))).sorted())
    }
}
