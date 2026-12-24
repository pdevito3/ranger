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
        XCTAssertEqual(jellyfin()?.status, "Up 3 days (healthy)")

        let containers = [try XCTUnwrap(jellyfin())]
        fleet.perform(ContainerRequest(action: .restart, name: "jellyfin", containers: containers, isWholeProject: false, host: host))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(fleet.runningAction(on: containers, of: id), .restart)
        try save(as: "After")
        let ended = NSPredicate { _, _ in fleet.runningAction(on: containers, of: id) == nil }
        await fulfillment(of: [expectation(for: ended, evaluatedWith: nil)], timeout: 60)

        XCTAssertTrue(fleet.containerFailures.isEmpty)
        XCTAssertNotEqual(jellyfin()?.status, "Up 3 days (healthy)")
    }
}
