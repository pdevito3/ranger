import Foundation
import os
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

    private func fixtureFile(_ name: String) throws -> URL {
        URL(filePath: try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_FIXTURE"])).appending(path: name)
    }

    private func fileThatHoldsTheAnswer(of server: UUID) throws -> URL { try fixtureFile("hold-" + server.uuidString) }

    private func isKnown(_ server: UUID) -> Bool {
        let phones = try? JSONSerialization.jsonObject(with: Data(contentsOf: fixtureFile("phones-alerts.json"))) as? [String: Any]
        return phones?[server.uuidString] != nil
    }

    private func wait(for condition: @escaping () -> Bool) async {
        await fulfillment(of: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: 30)
    }

    @MainActor
    private func save(_ id: UUID, username: String, address: String = "127.0.0.1", in fleet: FleetStore) throws -> Host {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        try fleet.saveSSH(id: id, name: username, address: address, username: username, port: 18766,
                          password: "simulator-only", fingerprint: pin)
        return try XCTUnwrap(fleet.hosts.first { $0.id == id })
    }

    @MainActor
    private func start(_ fleet: FleetStore) {
        fleet.startLive()
        fleet.alertRegistrar.received(token: String(repeating: "0a", count: 32))
    }

    @MainActor
    func testASenderForgetsARemovedServerBeforeItsLoginIsDeleted() async throws {
        let fleet = FleetStore(), id = UUID(), double = UUID()
        start(fleet)
        let first = try save(id, username: "alerts", in: fleet)
        let unknown = try save(UUID(), username: "ranger", in: fleet)
        await wait { self.isKnown(id) && fleet.alertRegistrar.registration(of: first) != nil }

        let second = try save(id, username: "alerts", address: "localhost", in: fleet)
        XCTAssertNotEqual(first.credentialKey, second.credentialKey)
        await wait { (try? Credentials.read(first.credentialKey)) == nil }
        await wait { self.isKnown(id) && fleet.alertRegistrar.registration(of: second) != nil }

        let copy = try save(double, username: "alerts", in: fleet)
        await wait { self.isKnown(double) && !self.isKnown(id) }
        fleet.remove(copy)
        await wait { self.isKnown(id) && !self.isKnown(double) }

        fleet.remove(second)
        XCTAssertFalse(fleet.hosts.contains { $0.id == id })
        XCTAssertNoThrow(try Credentials.read(second.credentialKey), "The app needs the login to unregister")
        await wait { (try? Credentials.read(second.credentialKey)) == nil }
        XCTAssertFalse(isKnown(id))

        fleet.remove(unknown)
        XCTAssertThrowsError(try Credentials.read(unknown.credentialKey))
        fleet.stopLive()
    }

    @MainActor
    func testADoubleEntryRegistersAgainIfItsAnswerComesAfterTheRemovalOfTheOther() async throws {
        let fleet = FleetStore(), id = UUID(), double = UUID()
        let answer = try fileThatHoldsTheAnswer(of: id)
        try Data().write(to: answer)
        start(fleet)
        let kept = try save(id, username: "alerts", in: fleet)
        await wait { self.isKnown(id) }
        let removed = try save(double, username: "alerts", in: fleet)
        await wait { self.isKnown(double) && fleet.alertRegistrar.registration(of: removed) != nil }

        fleet.remove(removed)
        try await Task.sleep(for: .seconds(3))
        try FileManager.default.removeItem(at: answer)
        await wait { self.isKnown(id) && !self.isKnown(double) }
        await wait { (try? Credentials.read(removed.credentialKey)) == nil }
        fleet.remove(kept)
        await wait { !self.isKnown(id) }
        fleet.stopLive()
    }

    @MainActor
    func testADoubleEntryRegistersAgainIfTheAppClosedDuringTheRegistrationOfTheOther() async throws {
        let closed = FleetStore(), id = UUID(), double = UUID()
        start(closed)
        let kept = try save(id, username: "alerts", in: closed)
        await wait { closed.alertRegistrar.registration(of: kept) != nil }
        let answer = try fileThatHoldsTheAnswer(of: double)
        try Data().write(to: answer)
        let removed = try save(double, username: "alerts", in: closed)
        await wait { self.isKnown(double) && !self.isKnown(id) }
        closed.stopLive()

        let opened = FleetStore()
        XCTAssertNotNil(opened.alertRegistrar.registration(of: kept))
        opened.remove(removed)
        start(opened)
        await wait { self.isKnown(id) && !self.isKnown(double) }
        opened.remove(kept)
        await wait { !self.isKnown(id) }
        opened.stopLive()
        try FileManager.default.removeItem(at: answer)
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

    private func terminalHost() throws -> Host {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let host = try Host.ssh(id: UUID(), name: "Fixture", address: "127.0.0.1", username: "ranger", port: 18766, fingerprint: pin, controlsEnabled: false)
        try Credentials.save("simulator-only", for: host.credentialKey)
        return host
    }

    func testTheServerWaitsUntilTheTerminalReadItsOutput() async throws {
        let host = try terminalHost(), link = TerminalLink(), gate = DispatchSemaphore(value: 0), output = OSAllocatedUnfairLock(initialState: [UInt8]())
        defer { Credentials.remove(host.credentialKey) }
        func written() throws -> Int { try String(contentsOf: fixtureFile("terminal.jsonl"), encoding: .utf8).components(separatedBy: "[\"flood\"").count }
        let before = (try? written()) ?? 0
        let session = Task {
            try await link.run(host: host) { link.send(Array("flood\r".utf8)[...]) } receive: { bytes in
                if output.withLock(\.count) > 1_000 { gate.wait(); gate.signal() }
                output.withLock { $0 += bytes }
            }
        }
        await wait { ((try? written()) ?? 0) > before }
        var last = -1
        for _ in 0..<20 where try written() != last {
            last = try written()
            try await Task.sleep(for: .seconds(2))
        }
        XCTAssertEqual(try written(), last, "The server must stop while the terminal is busy")

        gate.signal()
        link.send([3])
        try await Task.sleep(for: .seconds(1))
        link.send(Array("exit\r".utf8)[...])
        try await session.value
        let numbers = String(decoding: output.withLock { $0 }, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int($0) }
        XCTAssertGreaterThan(numbers.count, 10_000)
        XCTAssertEqual(numbers, Array(0..<numbers.count))
    }

    func testALostConnectionIsNotTheEndOfTheShell() async throws {
        let host = try terminalHost()
        defer { Credentials.remove(host.credentialKey) }
        for (command, expected) in [("exit", nil), ("drop", SSHConnection.connectionLost)] {
            let link = TerminalLink()
            do {
                try await link.run(host: host) { link.send(Array("\(command)\r".utf8)[...]) } receive: { _ in }
                XCTAssertNil(expected)
            } catch { XCTAssertEqual(error as? RangerError, expected) }
        }
    }
}
