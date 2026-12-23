import Foundation
import XCTest
@testable import Ranger

final class SFTPTests: XCTestCase {
    func testDiscoveryMatchesServersPublicKeyWithoutLogin() async throws {
        let known = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let endpoint = try XCTUnwrap(URL(string: "ssh://unconfigured-user@127.0.0.1:18766"))
        let presented = try await SSHConnection.discoverFingerprint(url: endpoint)
        XCTAssertEqual(presented, known)
    }

    func testDifferentPinnedHostKeyRejectsSession() async throws {
        let known = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let other = "SHA256:" + Data(repeating: 0, count: 32).base64EncodedString().dropLast()
        XCTAssertNotEqual(known, other)
        let host = try Host.ssh(id: UUID(), name: "Local fixture", address: "127.0.0.1", username: "ranger",
                                port: 18766, fingerprint: other, controlsEnabled: false)
        do {
            for try await _ in SSHMonitor.samples(url: host.url, password: "simulator-only", fingerprint: other) {}
            XCTFail("A changed server identity must prevent sampling")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("host key mismatch"), error.localizedDescription)
        }
    }

    func testTransferAgainstSSHServer() async throws {
        let pin = try XCTUnwrap(ProcessInfo.processInfo.environment["RANGER_SSH_FINGERPRINT"])
        let host = try Host.ssh(id: UUID(), name: "Local fixture", address: "127.0.0.1", username: "ranger",
                                port: 18766, fingerprint: pin, controlsEnabled: false)
        try Credentials.save("simulator-only", for: host.credentialKey)
        defer { Credentials.remove(host.credentialKey) }
        let entries = try await SFTPFiles.list(host: host, path: ".")
        XCTAssertTrue(entries.contains { $0.name == "reports" && $0.isDirectory })
        XCTAssertTrue(entries.contains { $0.name == "device-notes.txt" && $0.isRegularFile })

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let target = folder.appendingPathComponent("result")
        let content = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
        try content.write(to: source)
        let remote = "./reports/" + UUID().uuidString + " test.bin"
        try await SFTPFiles.upload(host: host, from: source, to: remote)
        try Data("replacement".utf8).write(to: source)
        do {
            try await SFTPFiles.upload(host: host, from: source, to: remote)
            XCTFail("An upload must preserve an existing remote file")
        } catch { }
        try await SFTPFiles.download(host: host, path: remote, to: target)
        XCTAssertEqual(try Data(contentsOf: target), content)
    }
}
