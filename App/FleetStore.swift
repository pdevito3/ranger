import Foundation
import UserNotifications

@MainActor
final class FleetStore: ObservableObject {
    @Published private(set) var hosts: [Host]
    @Published private(set) var snapshots: [UUID: Snapshot]
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var historyWarnings: [UUID: String] = [:]
    @Published private(set) var refreshing: Set<UUID> = []
    @Published private(set) var runningRequests: [ContainerRequest] = []
    @Published private(set) var containerFailures: [ContainerFailure] = []
    private let defaults = UserDefaults.standard
    private struct WidgetAccess: Decodable { let widgetToken: String? }
    private var widgetEndpoints: [URL: WidgetEndpoint] = [:]
    private var histories: [UUID: LocalHistory] = [:]
    private static func historyFile(_ host: Host) -> URL {
        URL.applicationSupportDirectory.appending(path: "SSHHistory/\(host.credentialKey.uuidString).json")
    }

    private var generations: [UUID: UUID] = [:]
    private var events: [String]
    private var lastAlerts: [String: [String]]
    private var deliveries: [UUID: Task<Void, Never>] = [:]

    init() {
        let saved = UserDefaults.standard
        hosts = (try? JSONDecoder().decode([Host].self, from: saved.data(forKey: "hosts") ?? Data())) ?? []
        snapshots = (try? JSONDecoder().decode([UUID: Snapshot].self, from: saved.data(forKey: "samples") ?? Data())) ?? [:]
        events = saved.stringArray(forKey: "diagnostics") ?? []
        lastAlerts = saved.dictionary(forKey: "alertState") as? [String: [String]] ?? [:]
        for host in hosts where host.isSSH {
            do {
                let history = try LocalHistory.read(from: Self.historyFile(host), at: Date().timeIntervalSince1970)
                histories[host.id] = history
                snapshots[host.id] = history.snapshot
                errors[host.id] = history.lastError
            } catch {
                histories[host.id] = LocalHistory()
                historyWarnings[host.id] = "Saved history could not be read. New observations will start a new history."
                record("Unable to read SSH history")
            }
        }
        for row in (try? WidgetCache.read()) ?? [] {
            if let endpoint = row.endpoint { widgetEndpoints[endpoint.url] = endpoint }
        }
    }

    func save(id: UUID?, name: String, address: String, token: String) throws {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { throw RangerError("Enter a server name.") }
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let url = URL(string: raw.contains("://") ? raw : "https://" + raw),
              let hostname = url.host, !hostname.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw RangerError("Enter the monitor’s HTTPS address.") }
        var allowed = url.scheme?.lowercased() == "https"
        #if targetEnvironment(simulator) && DEBUG
        allowed = allowed || (url.scheme == "http" && ["127.0.0.1", "localhost"].contains(hostname))
        #endif
        guard allowed else { throw RangerError("Use an HTTPS monitor address.") }
        try save(Host(id: id ?? UUID(), name: label, url: url),
                 secret: token.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func saveSSH(id: UUID?, name: String, address: String, username: String, port: Int, password: String,
                 fingerprint: String, controlsEnabled: Bool = false) throws {
        let host = try Host.ssh(id: id ?? UUID(), name: name, address: address, username: username,
                                port: port, fingerprint: fingerprint, controlsEnabled: controlsEnabled)
        try save(host, secret: password)
    }

    private func save(_ configuration: Host, secret: String) throws {
        var host = configuration
        let key = host.id
        let old = hosts.first { $0.id == key }
        let sameEndpoint = old?.hasSameEndpoint(as: host) == true
        if let old { host.credentialID = sameEndpoint ? old.credentialID : UUID() }
        if secret.isEmpty {
            guard sameEndpoint else {
                throw RangerError(host.isSSH ? "Enter the password for this SSH account and host key." : "Enter the token for this monitor address.")
            }
            _ = try Credentials.read(host.credentialKey)
        } else {
            try Credentials.save(secret, for: host.credentialKey)
        }
        if let index = hosts.firstIndex(where: { $0.id == key }) { hosts[index] = host } else { hosts.append(host) }
        generations[key] = nil
        refreshing.remove(key)
        if let old, !sameEndpoint { forgetStatus(old) }
        persist()
        if let old, !sameEndpoint { Credentials.remove(old.credentialKey) }
        record("Saved server configuration")
        Task { await refresh(host) }
    }

    func remove(_ item: Host) {
        guard let index = hosts.firstIndex(where: { $0.id == item.id }) else { return }
        let host = hosts.remove(at: index)
        Credentials.remove(host.credentialKey)
        forgetStatus(host)
        refreshing.remove(host.id)
        generations[host.id] = nil
        persist()
        record("Removed server configuration")
    }

    private func forgetStatus(_ host: Host) {
        let id = host.id
        histories[id] = nil
        historyWarnings[id] = nil
        if host.isSSH { try? FileManager.default.removeItem(at: Self.historyFile(host)) }
        defaults.removeObject(forKey: "terminal." + id.uuidString)
        snapshots[id] = nil
        errors[id] = nil
        lastAlerts[id.uuidString] = nil
        defaults.set(lastAlerts, forKey: "alertState")
    }

    func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for host in hosts { group.addTask { await self.refresh(host) } }
        }
    }

    func refresh(_ host: Host) async {
        guard hosts.contains(host), refreshing.insert(host.id).inserted else { return }
        let generation = UUID()
        generations[host.id] = generation
        defer {
            if generations[host.id] == generation {
                refreshing.remove(host.id)
                generations[host.id] = nil
            }
        }
        do {
            let credential = try Credentials.read(host.credentialKey)
            let status: Snapshot
            if host.isSSH {
                guard let pin = host.fingerprint else { throw RangerError("Edit this server and enter its SSH host key fingerprint.") }
                let sample = try await SSHMonitor.sample(url: host.url, password: credential, fingerprint: pin)
                guard generations[host.id] == generation, !Task.isCancelled else { return }
                var history = histories[host.id] ?? LocalHistory()
                history.observe(sample.reading, system: sample.system, containers: sample.containers,
                                containersError: sample.containersError, controlsEnabled: host.sshControlsEnabled == true, at: Date().timeIntervalSince1970)
                saveHistory(history, for: host)
                guard let latest = history.snapshot else { return }
                status = latest
            } else {
                let data = try await MonitorClient.request(host, token: credential, path: "v1/status")
                guard generations[host.id] == generation, !Task.isCancelled else { return }
                status = try JSONDecoder().decode(Snapshot.self, from: data)
                let token = try JSONDecoder().decode(WidgetAccess.self, from: data).widgetToken
                widgetEndpoints[host.url] = token.map { WidgetEndpoint(url: host.url, token: $0) }
            }
            snapshots[host.id] = status
            errors[host.id] = nil
            persist()
            record("Received monitor status")
            var alerts = status.alerts
            if status.sample.isStale { alerts.append("Monitor samples are stale.") }
            startDelivery(host, alerts: alerts, inventoryKnown: status.containersError == nil)
        } catch {
            guard generations[host.id] == generation, !Task.isCancelled else { return }
            let message = (error as? URLError)?.code == .cancelled ? nil : error.localizedDescription
            guard let message else { return }
            if host.isSSH {
                var history = histories[host.id] ?? LocalHistory()
                history.failed(message, at: Date().timeIntervalSince1970)
                saveHistory(history, for: host)
                snapshots[host.id] = history.snapshot
            }
            errors[host.id] = message
            publishWidget()
            record("Monitor read failed (\((error as NSError).domain) \((error as NSError).code))")
            startDelivery(host, alerts: ["Ranger could not read this monitor. Check its connection or settings."], inventoryKnown: false)
        }
    }

    private func saveHistory(_ history: LocalHistory, for host: Host) {
        histories[host.id] = history
        do {
            try history.write(to: Self.historyFile(host))
            historyWarnings[host.id] = nil
        } catch {
            historyWarnings[host.id] = "Readings are available, but this device could not save them."
            record("Unable to save SSH history")
        }
    }

    func runningAction(on containers: [ManagedContainer], of hostID: UUID) -> ContainerAction? {
        runningRequests.first { $0.changes(anyOf: containers, on: hostID) }?.action
    }

    func perform(_ request: ContainerRequest) {
        guard runningAction(on: request.containers, of: request.host.id) == nil else { return }
        runningRequests.append(request)
        Task {
            do {
                try await command(request.action, containers: request.containers, host: request.host)
            } catch {
                containerFailures.append(ContainerFailure(request: request, reason: error.localizedDescription))
            }
            runningRequests.removeAll { $0 == request }
        }
    }

    func dismissContainerFailure() {
        if !containerFailures.isEmpty { containerFailures.removeFirst() }
    }

    private func command(_ action: ContainerAction, containers: [ManagedContainer], host: Host) async throws {
        guard !containers.isEmpty, hosts.contains(host), errors[host.id] == nil, let status = snapshots[host.id],
              status.controlsEnabled == true, !status.sample.isStale, status.containersError == nil,
              containers.allSatisfy({ container in
                  status.containers.contains { $0.id == container.id } &&
                  container.id.range(of: "^[0-9a-f]{12,64}$", options: .regularExpression) != nil
              }) else {
            throw RangerError("This container action is unavailable.")
        }
        let ids = Set(containers.map(\.id))
        guard status.containers.filter({ ids.contains($0.id) }).accepting(action).count == ids.count else {
            throw RangerError("A container changed after you opened this action. Ranger did not send the command. Try again.")
        }
        do {
            if host.isSSH {
                guard host.sshControlsEnabled == true else { throw RangerError("Container controls are disabled.") }
                try await SSHMonitor.perform(action, on: containers, host: host)
            } else {
                let credential = try Credentials.read(host.credentialKey)
                for container in containers {
                    _ = try await MonitorClient.request(host, token: credential, path: "v1/containers/\(container.id)/\(action.rawValue)", method: "POST")
                }
            }
        } catch {
            record("Container \(action.rawValue) failed")
            Task { await refreshAfterCommand(host) }
            throw error
        }
        record("Container \(action.rawValue) accepted")
        await refreshAfterCommand(host)
    }

    private func refreshAfterCommand(_ host: Host) async {
        guard hosts.contains(host) else { return }
        generations[host.id] = nil
        refreshing.remove(host.id)
        await refresh(host)
    }

    func requestNotifications() async {
        do {
            if try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
                lastAlerts = [:]
                defaults.set(lastAlerts, forKey: "alertState")
                await refresh()
            }
        } catch { record("Notification authorization failed") }
    }

    private func startDelivery(_ host: Host, alerts: [String], inventoryKnown: Bool) {
        guard deliveries[host.id] == nil else { return }
        deliveries[host.id] = Task {
            let answered = await completes(within: .seconds(10)) { [self] in
                await notify(host, alerts: alerts, inventoryKnown: inventoryKnown)
            }
            if !answered { record("Notification service did not answer") }
            deliveries[host.id] = nil
        }
    }

    func finishDeliveries() async {
        for delivery in deliveries.values { await delivery.value }
    }

    private func notify(_ host: Host, alerts: [String], inventoryKnown: Bool) async {
        guard hosts.contains(host) else { return }
        let key = host.id.uuidString
        let delivery = AlertDelivery(previous: lastAlerts[key] ?? [], active: alerts, inventoryKnown: inventoryKnown)
        lastAlerts[key] = delivery.retained
        defaults.set(lastAlerts, forKey: "alertState")
        let new = delivery.pending
        guard !new.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = host.name + " needs attention"
        content.body = new.joined(separator: "\n")
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        let permission = await center.notificationSettings().authorizationStatus
        guard !Task.isCancelled, hosts.contains(host), [.authorized, .provisional, .ephemeral].contains(permission) else { return }
        do {
            try await center.add(.init(identifier: key, content: content, trigger: nil))
            if hosts.contains(host) {
                lastAlerts[key] = delivery.retained + delivery.pending
                defaults.set(lastAlerts, forKey: "alertState")
            }
        } catch { record("Notification scheduling failed") }
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(hosts), forKey: "hosts")
        let collectorIDs = Set(hosts.filter { !$0.isSSH }.map(\.id))
        defaults.set(try? JSONEncoder().encode(snapshots.filter { collectorIDs.contains($0.key) }), forKey: "samples")
        publishWidget()
    }

    func health(of host: Host) -> WidgetHostSummary.Health { summary(host).health(at: .now) }

    private func summary(_ host: Host) -> WidgetHostSummary {
        WidgetHostSummary(host: host, snapshot: snapshots[host.id], isOffline: errors[host.id] != nil,
                          endpoint: host.isSSH ? nil : widgetEndpoints[host.url])
    }

    private func publishWidget() {
        do { try WidgetCache.write(hosts.map(summary)) } catch { record("Widget cache unavailable") }
    }

    private func record(_ event: String) {
        events.append("\(Date().ISO8601Format())  \(event)")
        events = Array(events.suffix(250))
        defaults.set(events, forKey: "diagnostics")
    }

    func diagnostics() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Ranger-diagnostics.txt")
        let header = "Ranger \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")\nServers: \(hosts.count)\n"
        try (header + events.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }
}

extension WidgetHostSummary {
    init(host: Host, snapshot: Snapshot?, isOffline: Bool, endpoint: WidgetEndpoint?) {
        let sample = snapshot?.sample, system = snapshot?.system
        self.init(name: host.name, observedAt: sample.map { Date(timeIntervalSince1970: $0.timestamp) }, isOffline: isOffline,
                  temperatureCelsius: sample?.temperature, alertCount: snapshot?.alerts.count ?? 0, endpoint: endpoint,
                  freshnessWindow: sample?.freshFor, id: host.id, osID: system?.osID, cpuPercent: sample?.cpuPercent,
                  memoryPercent: sample?.memoryPercent, diskPercent: sample?.diskPercent, cores: system?.cores,
                  memoryBytes: system?.memoryBytes, diskBytes: system?.diskBytes, uptimeSeconds: system?.uptimeSeconds,
                  load: sample?.load, network: sample?.network, diskIO: sample?.diskIO)
    }
}

@MainActor
func completes(within limit: Duration, _ work: @escaping @MainActor () async -> Void) async -> Bool {
    let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
    let job = Task {
        await work()
        outcome.yield(true)
    }
    let timeout = Task {
        try await Task.sleep(for: limit)
        outcome.yield(false)
    }
    defer {
        timeout.cancel()
        job.cancel()
    }
    for await completed in outcomes { return completed }
    return false
}
