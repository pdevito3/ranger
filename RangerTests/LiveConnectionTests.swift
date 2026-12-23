import Foundation
import XCTest
@testable import Ranger

final class LiveConnectionTests: XCTestCase {
    private func samples(username: String) throws -> AsyncThrowingStream<ServerSample, Error> {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let url = try Host.sshURL(address: "127.0.0.1", username: username, port: 18766)
        return SSHMonitor.samples(url: url, password: "simulator-only", fingerprint: pin)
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
}
