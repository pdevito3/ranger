import Foundation

@main
enum LocalHistoryChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = directory.appending(path: "host.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        var history = try LocalHistory.read(from: file, at: 0)
        func sample(_ time: Double, _ temperature: Double? = 80, disk: Double? = 50, root: Double? = nil) {
            let reading = Reading(timestamp: 1, temperature: temperature, memoryPercent: 42,
                                  diskPercent: disk, load: 0.5, freshFor: nil, rootDiskPercent: root)
            history.observe(reading, containers: [], containersError: nil, controlsEnabled: false, at: time)
        }
        var hot: Bool { history.snapshot!.alerts.contains { $0.contains("for 5 minutes") } }

        for minute in 0...4 { sample(Double(minute * 60)) }
        precondition(!hot)
        try history.write(to: file)
        history = try LocalHistory.read(from: file, at: 299)
        sample(300)
        precondition(hot && history.snapshot?.history.count == 6 && history.snapshot?.sample.timestamp == 300)

        history.failed("Disconnected", at: 301)
        try history.write(to: file)
        history = try LocalHistory.read(from: file, at: 302)
        precondition(history.lastError == "Disconnected")
        sample(310)
        precondition(!hot && history.lastError == nil && history.snapshot?.history.count == 6)
        for minute in 1...4 { sample(310 + Double(minute * 60)) }
        sample(610, nil, disk: 95)
        precondition(!hot && history.snapshot?.alerts.count == 2)
        sample(670)
        precondition(!hot)
        for minute in 1...4 { sample(670 + Double(minute * 60)) }
        sample(970, 79.9)
        sample(971)
        precondition(!hot)
        for minute in 1...4 { sample(971 + Double(minute * 60)) }
        sample(1_400)
        precondition(!hot)

        for minute in 0...1_445 { sample(1_500 + Double(minute * 60)) }
        precondition(hot && history.snapshot?.history.count == 1_440)
        try history.write(to: file)
        history = try LocalHistory.read(from: file, at: 200_000)
        precondition(history.snapshot?.history.isEmpty == true)

        history = LocalHistory()
        for second in stride(from: 0.0, to: 300, by: 2) { sample(second) }
        precondition(!hot && history.snapshot?.history.count == 5)
        sample(300)
        precondition(hot && history.snapshot?.history.count == 6)
        sample(302, 79)
        sample(304)
        precondition(!hot)

        for (disk, root, alert) in [(50.0, 90.0, "System disk usage at or above 90%"), (90, 95, "Disk usage at or above 90%")] {
            history = LocalHistory()
            sample(0, 40, disk: disk, root: root)
            precondition(history.snapshot?.alerts == [alert])
        }
        sample(60, 40, disk: 50, root: 89.9)
        precondition(history.snapshot?.alerts == [])

        history = LocalHistory()
        func observeMemory(_ time: Double, _ memory: Double?, containers: [ManagedContainer] = [], error: String? = nil) {
            let reading = Reading(timestamp: time, temperature: 40, memoryPercent: memory, diskPercent: 10, load: 0, freshFor: nil)
            history.observe(reading, containers: containers, containersError: error, controlsEnabled: false, at: time)
        }
        let memoryAlert = "Memory usage at or above 90% for 5 minutes"
        for minute in 0...4 { observeMemory(Double(minute * 60), 90) }
        precondition(history.snapshot?.alerts == [])
        try history.write(to: file)
        history = try LocalHistory.read(from: file, at: 300)
        observeMemory(300, 90)
        precondition(history.snapshot?.alerts == [memoryAlert])
        observeMemory(360, 99)
        precondition(history.snapshot?.alerts == [memoryAlert])
        observeMemory(481, 99)
        precondition(history.snapshot?.alerts == [])
        for minute in 1...4 { observeMemory(481 + Double(minute * 60), 99) }
        observeMemory(781, nil)
        observeMemory(841, 99)
        precondition(history.snapshot?.alerts == [])
        for minute in 1...4 { observeMemory(841 + Double(minute * 60), 99) }
        history.failed("Disconnected", at: 1140)
        observeMemory(1141, 99)
        precondition(history.snapshot?.alerts == [])

        let rows = [("dead", ""), ("restarting", ""), ("running", "Up 2 minutes (unhealthy)"),
                    ("running", "Up 4 seconds (health: starting)"), ("exited", "Exited (0)"), ("running", "Up 3 hours (healthy)")]
        let containers = rows.enumerated().map { index, row in
            ManagedContainer(id: String(index), name: "job-\(index)", image: "test", state: row.0, status: row.1)
        }
        let dockerAlerts = ["Docker: job-0 is dead", "Docker: job-1 is restarting", "Docker: job-2 is unhealthy"]
        observeMemory(1200, 89, containers: containers)
        precondition(history.snapshot?.alerts == dockerAlerts)
        observeMemory(1260, 89, containers: containers.reversed())
        precondition(history.snapshot?.alerts == dockerAlerts)
        observeMemory(1320, 89, containers: containers, error: "Inventory unavailable")
        precondition(history.snapshot?.alerts == [])
        observeMemory(1380, 89, containers: Array(containers.suffix(3)))
        precondition(history.snapshot?.alerts == [])

        var delivered: [String] = []
        func deliver(_ alerts: [String], inventoryKnown: Bool) -> [String] {
            let change = AlertDelivery(previous: delivered, active: alerts, inventoryKnown: inventoryKnown)
            delivered = change.retained + change.pending
            return change.pending
        }
        precondition(deliver(dockerAlerts, inventoryKnown: true) == dockerAlerts)
        precondition(deliver(["Host offline"], inventoryKnown: false) == ["Host offline"])
        precondition(deliver([], inventoryKnown: false).isEmpty)
        precondition(deliver(dockerAlerts, inventoryKnown: true).isEmpty)
        precondition(deliver([], inventoryKnown: true).isEmpty)
        precondition(deliver(dockerAlerts, inventoryKnown: true) == dockerAlerts)

        let id = UUID()
        let collector = Data(#"{"id":"ID","name":"NAS","url":"https://nas"}"#.replacingOccurrences(of: "ID", with: id.uuidString).utf8)
        let legacy = try JSONDecoder().decode(Host.self, from: collector)
        precondition(!legacy.isSSH && legacy.credentialKey == id)
        let pin = "SHA256:" + String(repeating: "A", count: 43)
        func ssh(address: String = "NAS", username: String = "paul", port: Int = 22, fingerprint: String? = nil) throws -> Host {
            try Host.ssh(id: id, name: "NAS", address: address, username: username, port: port,
                         fingerprint: fingerprint ?? pin, controlsEnabled: false)
        }
        let host = try ssh()
        precondition(host.url.absoluteString == "ssh://paul@nas:22" && host.sshControlsEnabled == false)
        let sameHost = try ssh(address: "nas")
        let ipv6 = try ssh(address: "fd00::1")
        precondition(host.hasSameEndpoint(as: sameHost) && ipv6.url.host == "fd00::1")
        let changes = try [ssh(address: "other"), ssh(username: "root"), ssh(port: 2222),
                           ssh(fingerprint: "SHA256:B" + String(repeating: "A", count: 42))]
        precondition(changes.allSatisfy { !host.hasSameEndpoint(as: $0) })
        precondition((try? ssh(fingerprint: "SHA256:no")) == nil)
        precondition((try? ssh(port: 65536)) == nil)
        precondition((try? ssh(address: "https://nas")) == nil)
        print("Local history, alert continuity, legacy configuration and SSH endpoint checks passed.")
    }
}
