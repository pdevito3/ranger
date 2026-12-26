import UIKit
import UserNotifications

@MainActor
final class AlertRegistrar: ObservableObject {
    @Published private(set) var isAllowed = false
    @Published private var registrations: [UUID: AlertRegistration] { didSet { save(registrations, as: "alertRegistrations") } }
    @Published private var failures: [UUID: String] = [:]
    @Published private var registering: [UUID: Task<Void, Never>] = [:]
    @Published private var tokenFailure: String?
    private var token: String?
    /// The sender that can know this phone, also if its answer did not arrive.
    private var senders: [UUID: AlertRegistration.Address] { didSet { save(senders, as: "alertSenders") } }
    private var attempted: Set<UUID> = []
    private var awaitingUnregistration: [Host] { didSet { save(awaitingUnregistration, as: "serversAwaitingUnregistration") } }

    init() {
        func saved<Value: Decodable>(_ key: String) -> Value? {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
        }
        let registrations: [UUID: AlertRegistration] = saved("alertRegistrations") ?? [:]
        self.registrations = registrations
        senders = saved("alertSenders") ?? registrations.mapValues(\.address)
        awaitingUnregistration = saved("serversAwaitingUnregistration") ?? []
        awaitingUnregistration.forEach { finishUnregistration(of: $0) }
    }

    private func save(_ value: some Encodable, as key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    func start() {
        allowNewAttempts()
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            isAllowed = [.authorized, .provisional, .ephemeral].contains(status)
            guard isAllowed else { return }
            #if targetEnvironment(simulator) && DEBUG
            if let token = SimulatorStandIn.token { return received(token: token) }
            #endif
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func received(token: String) {
        self.token = token
        tokenFailure = nil
    }

    func failedToGetToken(_ error: Error) {
        tokenFailure = "Apple gave no address to this iPhone. " + error.localizedDescription
    }

    func registration(of host: Host) -> AlertRegistration? { registrations[host.id] }

    func state(of host: Host, inventory: [ManagedContainer]?) -> ServerAlerts {
        let registration = registrations[host.id]
        let needsToken = if let sender = inventory?.runningAlertSender {
            registration?.isAccepted(by: sender) != true
        } else {
            registration?.testAlert.isAccepted == false
        }
        return ServerAlerts(readableInventory: inventory, registration: registration, isRegistering: registering[host.id] != nil,
                            failure: failures[host.id] ?? (needsToken ? tokenFailure : nil), isAllowed: isAllowed)
    }

    func update(_ host: Host, with inventory: [ManagedContainer]?) {
        if failures[host.id] != nil, inventory?.contains(where: { $0.isAlertSender == true }) == false { failures[host.id] = nil }
        guard let token = token ?? senders[host.id]?.token, let sender = inventory?.runningAlertSender, registering[host.id] == nil, !awaitsUnregistration(host.id) else { return }
        let address = AlertRegistration.Address(container: sender.id, token: token)
        guard !attempted.contains(host.id) || senders[host.id] != address,
              registrations[host.id]?.isCurrent(for: address, at: .now) != true else { return }
        attempted.insert(host.id)
        senders[host.id] = address
        registering[host.id] = Task {
            do {
                let request = AlertSender.Request(server: host.id, token: token, key: try AlertEncryptionKey.publicKey(), topic: AppIdentity.topic,
                                                  team: AppIdentity.team, environment: AppIdentity.pushEnvironment)
                let answer = try await SSHMonitor.register(request, on: host)
                if !awaitsUnregistration(host.id) {
                    senders[host.id] = address
                    registrations[host.id] = AlertRegistration(address: address, date: .now, answer: answer)
                    if registrations[host.id]?.testAlert.isAccepted == true { attempted.remove(host.id) }
                    failures[host.id] = nil
                }
            } catch where Task.isCancelled {
                attempted.remove(host.id)
            } catch {
                if !awaitsUnregistration(host.id) { failures[host.id] = error.localizedDescription }
            }
            registering[host.id] = nil
        }
    }

    func allowNewAttempts() { attempted = [] }

    /// iOS cancels a background refresh that runs too long.
    func finishRegistrations() async {
        let registrations = Array(registering.values)
        await withTaskCancellationHandler {
            for registration in registrations { await registration.value }
        } onCancel: {
            registrations.forEach { $0.cancel() }
        }
    }

    func tryAgain(_ host: Host, with inventory: [ManagedContainer]?) {
        attempted.remove(host.id)
        if token == nil { UIApplication.shared.registerForRemoteNotifications() }
        update(host, with: inventory)
    }

    func forget(_ host: Host) {
        registrations[host.id] = nil
        failures[host.id] = nil
        senders[host.id] = nil
        attempted.remove(host.id)
    }

    func removeLogin(of host: Host) {
        let sender = senders[host.id]
        forget(host)
        guard let sender else { return Credentials.remove(host.credentialKey) }
        awaitingUnregistration.append(host)
        finishUnregistration(of: host, at: sender)
    }

    /// The sender keeps one entry for each phone. If the user added a server two times, the other entry must register again.
    private func registerAgain(at address: AlertRegistration.Address?) {
        for (id, sender) in senders where sender == address {
            registrations[id] = nil
            attempted.remove(id)
        }
    }

    private func awaitsUnregistration(_ id: UUID) -> Bool { awaitingUnregistration.contains { $0.id == id } }

    private func finishUnregistration(of host: Host, at address: AlertRegistration.Address? = nil) {
        registerAgain(at: address)
        let registration = registering[host.id]
        var background = UIBackgroundTaskIdentifier.invalid
        func endBackgroundTask() {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "Unregister") { endBackgroundTask() }
        Task {
            defer { endBackgroundTask() }
            await registration?.value
            for (id, other) in registering where senders[id] == address { await other.value }
            registerAgain(at: address)
            try? await SSHMonitor.unregister(host)
            Credentials.remove(host.credentialKey)
            awaitingUnregistration.removeAll { $0.credentialKey == host.credentialKey }
        }
    }
}

enum AppIdentity {
    static let topic = Bundle.main.bundleIdentifier ?? ""
    static let team = Bundle.main.object(forInfoDictionaryKey: "RangerTeam") as? String ?? ""

    /// Only an app from the App Store has no provisioning profile.
    static let pushEnvironment: String = {
        #if targetEnvironment(simulator)
        return "sandbox"
        #else
        guard let file = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let profile = try? Data(contentsOf: file) else { return "production" }
        let isDevelopment = String(decoding: profile, as: UTF8.self).contains(#/<key>aps-environment</key>\s*<string>development</string>/#)
        return isDevelopment ? "sandbox" : "production"
        #endif
    }()
}

#if targetEnvironment(simulator) && DEBUG
/// A simulator does not run background refreshes, and a virtual Mac gets no device token.
enum SimulatorStandIn {
    static let token = ProcessInfo.processInfo.environment["RANGER_DEVICE_TOKEN"]
}
#endif
