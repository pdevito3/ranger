import Foundation
import UserNotifications

@MainActor
final class FleetStore: ObservableObject {
    @Published private(set) var hosts: [Host]
    @Published private(set) var snapshots: [UUID: Snapshot]
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var refreshing: Set<UUID> = []
    private let defaults = UserDefaults.standard
    private struct WidgetAccess: Decodable { let widgetToken: String? }
    private var widgetEndpoints: [URL: WidgetEndpoint] = [:]
    private var generations: [UUID: UUID] = [:]
    private var events: [String]
    private var lastAlerts: [String: [String]]

    init() {
        let saved = UserDefaults.standard
        hosts = (try? JSONDecoder().decode([Host].self, from: saved.data(forKey: "hosts") ?? Data())) ?? []
        snapshots = (try? JSONDecoder().decode([UUID: Snapshot].self, from: saved.data(forKey: "samples") ?? Data())) ?? [:]
        for row in (try? WidgetCache.read()) ?? [] {
            if let endpoint = row.endpoint { widgetEndpoints[endpoint.url] = endpoint }
        }
        events = saved.stringArray(forKey: "diagnostics") ?? []
        lastAlerts = saved.dictionary(forKey: "alertState") as? [String: [String]] ?? [:]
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
        let key = id ?? UUID()
        let old = hosts.first { $0.id == key }
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.isEmpty {
            guard old?.url == url else { throw RangerError("Enter the token for this monitor address.") }
            _ = try Credentials.read(key)
        } else {
            try Credentials.save(secret, for: key)
        }
        let host = Host(id: key, name: label, url: url)
        if let index = hosts.firstIndex(where: { $0.id == key }) { hosts[index] = host } else { hosts.append(host) }
        generations[key] = nil
        refreshing.remove(key)
        if old?.url != url { forgetStatus(key) }
        persist()
        record("Saved server configuration")
        Task { await refresh(host) }
    }

    func remove(_ host: Host) {
        hosts.removeAll { $0.id == host.id }
        Credentials.remove(host.id)
        forgetStatus(host.id)
        refreshing.remove(host.id)
        generations[host.id] = nil
        persist()
        record("Removed server configuration")
    }

    private func forgetStatus(_ id: UUID) {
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
            let data = try await MonitorClient.request(host, token: Credentials.read(host.id), path: "v1/status")
            let status = try JSONDecoder().decode(Snapshot.self, from: data)
            guard generations[host.id] == generation, !Task.isCancelled else { return }
            if let token = try JSONDecoder().decode(WidgetAccess.self, from: data).widgetToken {
                widgetEndpoints[host.url] = WidgetEndpoint(url: host.url, token: token)
            } else {
                widgetEndpoints[host.url] = nil
            }
            snapshots[host.id] = status
            errors[host.id] = nil
            persist()
            record("Received monitor status")
            var alerts = status.alerts
            if status.sample.isStale { alerts.append("Monitor samples are stale.") }
            await notify(host, alerts: alerts)
        } catch {
            guard generations[host.id] == generation, !Task.isCancelled else { return }
            let message = (error as? URLError)?.code == .cancelled ? nil : error.localizedDescription
            guard let message else { return }
            errors[host.id] = message
            publishWidget()
            record("Monitor read failed (\((error as NSError).domain) \((error as NSError).code))")
            await notify(host, alerts: ["Ranger could not read this monitor. Check its connection or settings."])
        }
    }

    func command(_ action: String, container: ManagedContainer, host: Host) async throws {
        guard hosts.contains(host), snapshots[host.id]?.controlsEnabled == true,
              ["start", "stop", "restart"].contains(action),
              container.id.range(of: "^[0-9a-f]{12,64}$", options: .regularExpression) != nil else {
            throw RangerError("This container action is unavailable.")
        }
        _ = try await MonitorClient.request(host, token: Credentials.read(host.id), path: "v1/containers/\(container.id)/\(action)", method: "POST")
        record("Container \(action) accepted")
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

    private func notify(_ host: Host, alerts: [String]) async {
        let key = host.id.uuidString
        let previous = lastAlerts[key] ?? []
        lastAlerts[key] = previous.filter(alerts.contains)
        defaults.set(lastAlerts, forKey: "alertState")
        let new = alerts.filter { !previous.contains($0) }
        guard !new.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = host.name + " needs attention"
        content.body = new.joined(separator: "\n")
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        let permission = await center.notificationSettings().authorizationStatus
        guard [.authorized, .provisional, .ephemeral].contains(permission) else { return }
        do {
            try await center.add(.init(identifier: key, content: content, trigger: nil))
            if hosts.contains(host) {
                lastAlerts[key] = alerts
                defaults.set(lastAlerts, forKey: "alertState")
            }
        } catch { record("Notification scheduling failed") }
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(hosts), forKey: "hosts")
        defaults.set(try? JSONEncoder().encode(snapshots), forKey: "samples")
        publishWidget()
    }

    private func publishWidget() {
        let rows = hosts.map { host in
            let snapshot = snapshots[host.id]
            return WidgetHostSummary(name: host.name, observedAt: snapshot.map { Date(timeIntervalSince1970: $0.sample.timestamp) },
                                     isOffline: errors[host.id] != nil, temperatureCelsius: snapshot?.sample.temperature,
                                     alertCount: snapshot?.alerts.count ?? 0, endpoint: widgetEndpoints[host.url], freshnessWindow: snapshot?.sample.freshFor)
        }
        do { try WidgetCache.write(rows) } catch { record("Widget cache unavailable") }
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
