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
    private var attempts: [UUID: AlertRegistration.Address] = [:]
    private var awaitingUnregistration: [Host] { didSet { save(awaitingUnregistration, as: "serversAwaitingUnregistration") } }

    init() {
        func saved<Value: Decodable>(_ key: String) -> Value? {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
        }
        registrations = saved("alertRegistrations") ?? [:]
        awaitingUnregistration = saved("serversAwaitingUnregistration") ?? []
        awaitingUnregistration.forEach(finishUnregistration)
    }

    private func save(_ value: some Encodable, as key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    func start() {
        attempts = [:]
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
        let registration = registrations[host.id], isAccepted = registration?.isAccepted == true
        return ServerAlerts(readableInventory: inventory, registration: registration, isRegistering: registering[host.id] != nil,
                            failure: failures[host.id] ?? (isAccepted ? nil : tokenFailure), isAllowed: isAllowed)
    }

    func update(_ host: Host, with inventory: [ManagedContainer]?) {
        guard let token, let sender = inventory?.runningAlertSender, registering[host.id] == nil, !awaitsUnregistration(host.id) else { return }
        let address = AlertRegistration.Address(container: sender.id, token: token), old = registrations[host.id]
        guard attempts[host.id] != address, old?.isCurrent(for: address, at: .now) != true else { return }
        attempts[host.id] = address
        registering[host.id] = Task {
            do {
                let request = AlertSender.Request(server: host.id, token: token, key: try AlertEncryptionKey.publicKey(), topic: AppIdentity.topic,
                                                  team: AppIdentity.team, environment: AppIdentity.pushEnvironment)
                let answer = try await SSHMonitor.register(request, on: host)
                if !awaitsUnregistration(host.id) {
                    registrations[host.id] = AlertRegistration(answer, at: address, on: .now, replacing: old)
                    failures[host.id] = nil
                }
            } catch {
                if !awaitsUnregistration(host.id) { failures[host.id] = error.localizedDescription }
            }
            registering[host.id] = nil
        }
    }

    func tryAgain(_ host: Host, with inventory: [ManagedContainer]?) {
        attempts[host.id] = nil
        if token == nil { UIApplication.shared.registerForRemoteNotifications() }
        update(host, with: inventory)
    }

    func forget(_ host: Host) {
        registrations[host.id] = nil
        failures[host.id] = nil
        attempts[host.id] = nil
    }

    func removeLogin(of host: Host) {
        let isKnownToSender = registrations[host.id] != nil || registering[host.id] != nil || failures[host.id] != nil
        forget(host)
        guard isKnownToSender else { return Credentials.remove(host.credentialKey) }
        awaitingUnregistration.append(host)
        finishUnregistration(of: host)
    }

    private func awaitsUnregistration(_ id: UUID) -> Bool { awaitingUnregistration.contains { $0.id == id } }

    private func finishUnregistration(of host: Host) {
        let registration = registering[host.id]
        Task {
            await registration?.value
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
