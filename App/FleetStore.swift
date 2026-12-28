import Foundation
import UserNotifications

@MainActor
final class FleetStore: ObservableObject {
    @Published private(set) var hosts: [Host]
    @Published private(set) var snapshots: [UUID: Snapshot]
    @Published private(set) var liveReadings: [UUID: LiveReadings] = [:]
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var historyWarnings: [UUID: String] = [:]
    @Published private(set) var refreshing: Set<UUID> = []
    @Published private(set) var running = RunningCommands()
    @Published private(set) var cleanupResults: [UUID: CleanupResult] = [:]
    @Published private(set) var commandFailures: [CommandFailure] = []
    @Published private(set) var visit: ServerVisit?
    let alertRegistrar = AlertRegistrar()
    private let defaults = UserDefaults.standard
    private struct WidgetAccess: Decodable { let widgetToken: String? }
    private var collectorEndpoints: [URL: CollectorEndpoint] = [:]
    private var histories: [UUID: LocalHistory] = [:]
    private static func historyFile(_ host: Host) -> URL {
        URL.applicationSupportDirectory.appending(path: "SSHHistory/\(host.credentialKey.uuidString).json")
    }

    private var feeds: [UUID: Task<Void, Never>] = [:]
    private var historyReads: [UUID: Task<Void, Never>] = [:]
    private var isLive = false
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
            if case .collector(let endpoint) = row.endpoint { collectorEndpoints[endpoint.url] = endpoint }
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
        stopFeed(key)
        if let old, !sameEndpoint { forgetStatus(old) }
        persist()
        if let old, !sameEndpoint { alertRegistrar.removeLogin(of: old) }
        record("Saved server configuration")
        Task { await refresh(host) }
    }

    func remove(_ item: Host) {
        guard let index = hosts.firstIndex(where: { $0.id == item.id }) else { return }
        let host = hosts.remove(at: index)
        alertRegistrar.removeLogin(of: host)
        stopFeed(host.id)
        forgetStatus(host)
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
        liveReadings[id] = nil
        errors[id] = nil
        cleanupResults[id] = nil
        lastAlerts[id.uuidString] = nil
        defaults.set(lastAlerts, forKey: "alertState")
    }

    func startLive() {
        guard !isLive else { return }
        isLive = true
        alertRegistrar.start()
        for host in hosts {
            stopFeed(host.id)
            Task { await refresh(host) }
        }
    }

    func stopLive() {
        guard isLive else { return }
        isLive = false
        for host in hosts {
            stopFeed(host.id)
            if host.isSSH { saveHistory(of: host) }
        }
        persist()
    }

    func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for host in hosts { group.addTask { await self.refresh(host) } }
        }
    }

    func refresh(_ host: Host) async {
        guard hosts.contains(host), refreshing.insert(host.id).inserted else { return }
        feeds[host.id]?.cancel()
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        feeds[host.id] = Task {
            await follow(host) {
                if refreshing.contains(host.id) { refreshing.remove(host.id) }
                answer.finish()
            }
            answer.finish()
        }
        for await _ in answers {}
        if Task.isCancelled, !isLive { stopFeed(host.id) }
    }

    private func stopFeed(_ id: UUID) {
        feeds.removeValue(forKey: id)?.cancel()
        historyReads.removeValue(forKey: id)?.cancel()
        refreshing.remove(id)
    }

    private func follow(_ host: Host, answered: () -> Void) async {
        var schedule = SaveSchedule()
        var failures = 0
        repeat {
            do {
                let credential = try Credentials.read(host.credentialKey)
                if host.isSSH {
                    guard let pin = host.fingerprint else { throw RangerError("Edit this server and enter its SSH host key fingerprint.") }
                    var needsStoredReadings = true
                    for try await sample in SSHMonitor.samples(url: host.url, password: credential, fingerprint: pin) {
                        guard !Task.isCancelled else { return }
                        show(observe(sample, of: host), of: host, schedule: &schedule)
                        if needsStoredReadings, snapshots[host.id]?.inventory?.runningAlertSender != nil {
                            needsStoredReadings = false
                            readStoredHistory(of: host)
                        }
                        answered()
                        guard isLive else { return }
                        failures = 0
                    }
                } else {
                    let data = try await MonitorClient.request(host, token: credential, path: "v1/status")
                    guard !Task.isCancelled else { return }
                    let status = try JSONDecoder().decode(Snapshot.self, from: data)
                    let token = try JSONDecoder().decode(WidgetAccess.self, from: data).widgetToken
                    collectorEndpoints[host.url] = token.map { CollectorEndpoint(url: host.url, token: $0) }
                    show(status, of: host, schedule: &schedule)
                    answered()
                    failures = 0
                }
            } catch {
                guard !Task.isCancelled else { return }
                show(error, of: host, schedule: &schedule)
                answered()
                if SSHConnection.needsNewSettings(error) { return }
                failures += 1
            }
            guard isLive else { return }
            try? await Task.sleep(for: failures == 0 ? ReadingInterval.collector : ReadingInterval.retry(afterFailures: failures))
        } while !Task.isCancelled
    }

    private func observe(_ sample: ServerSample, of host: Host) -> Snapshot? {
        histories[host.id, default: LocalHistory()].observe(
            sample.reading, system: sample.system, containers: sample.containers, containersError: sample.containersError,
            controlsEnabled: host.sshControlsEnabled == true, expectsAlertSender: alertRegistrar.registration(of: host) != nil,
            at: Date().timeIntervalSince1970)
        let status = histories[host.id]?.snapshot
        if let reading = status?.sample { liveReadings[host.id, default: LiveReadings()].append(reading) }
        return status
    }

    private func show(_ status: Snapshot?, of host: Host, schedule: inout SaveSchedule) {
        guard let status else { return }
        snapshots[host.id] = status
        if errors[host.id] != nil { errors[host.id] = nil }
        alertRegistrar.update(host, with: status.inventory)
        var alerts = status.localAlerts(with: alertRegistrar.registration(of: host))
        if status.sample.isStale { alerts.append("Monitor samples are stale.") }
        guard schedule.isDue(.init(status), at: Date().timeIntervalSince1970) else { return }
        if host.isSSH { saveHistory(of: host) }
        persist()
        record("Received monitor status")
        startDelivery(host, alerts: alerts, inventoryKnown: status.containersError == nil)
    }

    private func show(_ error: Error, of host: Host, schedule: inout SaveSchedule) {
        let message = error.localizedDescription, now = Date().timeIntervalSince1970
        if host.isSSH {
            histories[host.id, default: LocalHistory()].failed(message, at: now)
            snapshots[host.id] = histories[host.id]?.snapshot
        }
        errors[host.id] = message
        guard schedule.isDue(.init(error: message), at: now) else { return }
        if host.isSSH { saveHistory(of: host) }
        publishWidget()
        record("Monitor read failed (\((error as NSError).domain) \((error as NSError).code))")
        startDelivery(host, alerts: ["Ranger could not read this monitor. Check its connection or settings."], inventoryKnown: false)
    }

    /// `stopFeed` cancels this task when the app closes, or when the user removes or edits the server.
    private func readStoredHistory(of host: Host) {
        guard historyReads[host.id]?.isCancelled != false else { return }
        historyReads[host.id] = Task {
            do {
                let stored = try await SSHMonitor.storedReadings(after: histories[host.id]?.newestStored ?? 0, on: host)
                guard !Task.isCancelled else { return }
                histories[host.id]?.merge(stored, at: Date().timeIntervalSince1970)
                snapshots[host.id] = histories[host.id]?.snapshot
                saveHistory(of: host)
            } catch {
                guard !Task.isCancelled else { return }
                record("Unable to read the stored history of the alert sender")
            }
            historyReads[host.id] = nil
        }
    }

    func finishHistoryReads() async { await finish(Array(historyReads.values)) }

    private func saveHistory(of host: Host) {
        guard let history = histories[host.id] else { return }
        do {
            try history.write(to: Self.historyFile(host))
            historyWarnings[host.id] = nil
        } catch {
            historyWarnings[host.id] = "Readings are available, but this device could not save them."
            record("Unable to save SSH history")
        }
    }

    func perform(_ request: ContainerRequest) {
        guard running.start(request) else { return }
        Task {
            do {
                try await command(request.action, containers: request.containers, host: request.host)
            } catch {
                commandFailures.append(CommandFailure(title: "Could not \(request.action.rawValue) \(request.name) on \(request.host.name)",
                                                      reason: error.localizedDescription))
            }
            running.finish(request)
        }
    }

    func dismissCommandFailure() {
        if !commandFailures.isEmpty { commandFailures.removeFirst() }
    }

    func cleanUp(_ request: CleanupRequest) {
        let host = request.host
        guard running.start(request) else { return }
        cleanupResults[host.id] = nil
        Task {
            var reasons: [String]
            do {
                guard hosts.contains(host), host.sshControlsEnabled == true, errors[host.id] == nil, !request.parts.isEmpty else {
                    throw RangerError("This cleanup is unavailable.")
                }
                let result = try await SSHMonitor.cleanUp(request)
                if hosts.contains(where: { $0.id == host.id && $0.hasSameEndpoint(as: host) }) { cleanupResults[host.id] = result }
                reasons = result.failures
            } catch {
                reasons = [error.localizedDescription]
            }
            if !reasons.isEmpty {
                commandFailures.append(CommandFailure(title: "Could not finish the cleanup of \(host.name)", reason: reasons.joined(separator: "\n")))
            }
            record("Docker cleanup " + (reasons.isEmpty ? "finished" : "failed"))
            running.finish(request)
            await refreshAfterCommand(on: host.id)
        }
    }

    func dismissCleanupResult(of hostID: UUID) {
        cleanupResults[hostID] = nil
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
            Task { await refreshAfterCommand(on: host.id) }
            throw error
        }
        record("Container \(action.rawValue) accepted")
        await refreshAfterCommand(on: host.id)
    }

    private func refreshAfterCommand(on hostID: UUID) async {
        guard let host = hosts.first(where: { $0.id == hostID }) else { return }
        stopFeed(host.id)
        await refresh(host)
    }

    func requestNotifications() async {
        do {
            if try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
                lastAlerts = [:]
                defaults.set(lastAlerts, forKey: "alertState")
                alertRegistrar.start()
                await refresh()
            }
        } catch { record("Notification authorization failed") }
    }

    func serverAlerts(of host: Host) -> ServerAlerts {
        alertRegistrar.state(of: host, inventory: errors[host.id] == nil ? snapshots[host.id]?.inventory : nil)
    }

    func turnOnAlerts(of host: Host) { alertRegistrar.tryAgain(host, with: snapshots[host.id]?.inventory) }

    func open(serverOfAlert identifier: String) {
        guard let host = hosts.first(where: { $0.id == UUID(uuidString: identifier) }) else { return }
        visit = ServerVisit(server: host.id)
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
        WidgetHostSummary(id: host.id, name: host.name, snapshot: snapshots[host.id], isOffline: errors[host.id] != nil,
                          endpoint: endpoint(of: host))
    }

    private func endpoint(of host: Host) -> WidgetEndpoint? {
        guard host.isSSH else { return collectorEndpoints[host.url].map(WidgetEndpoint.collector) }
        return host.fingerprint.map { .ssh(SSHEndpoint(url: host.url, fingerprint: $0, credentialKey: host.credentialKey)) }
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

/// iOS cancels a background refresh that runs too long.
func finish(_ tasks: [Task<Void, Never>]) async {
    await withTaskCancellationHandler {
        for task in tasks { await task.value }
    } onCancel: {
        tasks.forEach { $0.cancel() }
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
