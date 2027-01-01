import Foundation

enum AlertSender {
    struct Request: Encodable {
        let server: UUID
        let token: String
        let key: Data
        let topic: String
        let team: String
        let environment: String
    }

    struct Answer: Codable, Equatable {
        struct Apple: Codable, Equatable {
            let status: Int?
            let reason: String?

            static let acceptedBefore = Apple(status: 200, reason: nil)

            var isAccepted: Bool { status == 200 }
        }

        let containers: Bool
        let temperature: Bool
        let disk: Bool
        let newTestAlert: Apple?

        private enum CodingKeys: String, CodingKey {
            case containers, temperature, disk, newTestAlert = "apple"
        }
    }

    private static let missing = "ranger-sender-missing"

    static func register(_ request: Request) throws -> String { try ask("register", request) }

    static func history(after time: TimeInterval) throws -> String { try ask("history", ["after": time]) }

    struct TimelineRequest: Encodable, Equatable {
        let seconds: Int
        let step: Int
    }

    static let outdated = RangerError("Update the alert sender on this server to see what used it in the past.")
    static let largestTimeline = 4 * 1024 * 1024

    static func timeline(_ request: TimelineRequest) throws -> String { try ask("timeline", request) }

    static func timeline(in output: String) throws -> ServerTimeline {
        do {
            return try answer(in: output)
        } catch let error as RangerError where error.errorDescription?.hasPrefix("Usage: ranger_monitor.py") == true {
            throw outdated
        }
    }

    private static func ask(_ command: String, _ request: some Encodable) throws -> String {
        """
        \(script)
        { reason=$(tell \(command) \(try JSONEncoder().encode(request).base64EncodedString()) 2>&1 >&3) ||
            printf '\\nfailed=%s\\n' "$(printf '%s\\n' "$reason" | tail -n 1)"; } 3>&1
        """
    }

    static func unregister(_ server: UUID) throws -> String {
        "\(script)\ntell unregister \(try JSONEncoder().encode(["server": server]).base64EncodedString())"
    }

    private static let script = """
    # ranger-alert-sender-v1
    \(SSHProbe.shell)
    sender=$(docker_within 5 ps -q --no-trunc --filter label=ranger.sender=1 --filter status=running 2>/dev/null | head -n 1)
    [ -n "$sender" ] || { echo \(missing); exit 0; }
    tell() { docker_within 40 exec "$sender" python /app/ranger_monitor.py "$@"; }
    """

    static func answer<Value: Decodable>(in output: String) throws -> Value {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        for line in lines.reversed() {
            if let answer = try? JSONDecoder().decode(Value.self, from: Data(line.utf8)) { return answer }
        }
        if lines.contains(missing) { throw RangerError(LocalHistory.senderAlert + ".") }
        let failure = "failed=", reason = lines.last { $0.hasPrefix(failure) }?.dropFirst(failure.count) ?? ""
        throw RangerError(reason.isEmpty ? "The alert sender did not answer." : String(String(reason).withoutDaemonPrefix.prefix(300)))
    }
}

struct AlertRegistration: Codable, Equatable {
    struct Address: Codable, Equatable {
        let container: String
        let token: String
    }

    private static let lifetime: TimeInterval = 24 * 60 * 60

    let address: Address
    let date: Date
    let answer: AlertSender.Answer

    var testAlert: AlertSender.Answer.Apple { answer.newTestAlert ?? .acceptedBefore }

    func isAccepted(by sender: ManagedContainer) -> Bool { testAlert.isAccepted && address.container == sender.id }

    func isCurrent(for address: Address, at now: Date) -> Bool {
        testAlert.isAccepted && self.address == address && (0..<Self.lifetime).contains(now.timeIntervalSince(date))
    }

    /// Apple or the server can end a registration without an answer to the phone.
    func isTrusted(by sender: ManagedContainer, at now: Date) -> Bool {
        isAccepted(by: sender) && now.timeIntervalSince(date) < 2 * Self.lifetime
    }

    func covers(_ alert: String) -> Bool {
        switch alert {
        case LocalHistory.heatAlert: return answer.temperature
        case LocalHistory.diskAlert: return answer.disk
        default: return answer.containers && alert.hasPrefix(ManagedContainer.alertPrefix)
        }
    }
}

extension Snapshot {
    func localAlerts(with registration: AlertRegistration?, at now: Date = .now) -> [String] {
        guard let registration, let inventory, let sender = inventory.runningAlertSender,
              registration.isTrusted(by: sender, at: now) else { return alerts }
        // The sender reports a restart loop only if the container fails, and no container of `docker compose run`.
        let unreported = inventory.filter { $0.runState == .restarting || $0.isOneOff == true }.compactMap(\.alert)
        return alerts.filter { unreported.contains($0) || !registration.covers($0) }
    }
}

enum ServerAlerts: Equatable {
    case noSender, senderStopped, senderRemoved, notificationsOff, turningOn
    case failed(String)
    case refused(AlertSender.Answer.Apple)
    case on(AlertSender.Answer, isCurrent: Bool)

    init(readableInventory inventory: [ManagedContainer]?, registration saved: AlertRegistration?, isRegistering: Bool, failure: String?, isAllowed: Bool) {
        let sender = inventory?.runningAlertSender
        let registration = sender == nil || sender?.id == saved?.address.container ? saved : nil
        if let inventory, sender == nil {
            let isStopped = inventory.contains { $0.isAlertSender == true }
            self = isStopped ? .senderStopped : registration == nil ? .noSender : .senderRemoved
        } else if inventory == nil, registration == nil, failure == nil {
            self = .noSender
        } else if !isAllowed {
            self = .notificationsOff
        } else if isRegistering, registration?.testAlert.isAccepted != true {
            self = .turningOn
        } else if let failure {
            self = .failed(failure)
        } else if let registration {
            let apple = registration.testAlert
            self = apple.isAccepted ? .on(registration.answer, isCurrent: inventory != nil) : .refused(apple)
        } else {
            self = .turningOn
        }
    }

    var title: String {
        switch self {
        case .noSender: "No alert sender"
        case .senderStopped: "The alert sender does not run"
        case .senderRemoved: "The alert sender is not on this server anymore"
        case .notificationsOff: "Alert notifications are off on this iPhone"
        case .turningOn: "Turning on alerts…"
        case .failed: "Ranger could not turn on alerts"
        case .refused(let apple): apple.status == nil ? "The server could not reach Apple" : "Apple refused the test alert"
        case .on(_, let isCurrent): isCurrent ? "Alerts are on" : "Alerts were on at the last reading"
        }
    }

    var details: [String] {
        switch self {
        case .noSender, .senderStopped, .senderRemoved, .notificationsOff, .turningOn: []
        case .failed(let reason): [reason]
        case .refused(let apple): [apple.explanation, apple.reason.map { apple.status == nil ? $0 : "Apple’s answer: \($0)" }].compactMap(\.self)
        case .on(let answer, _):
            [answer.temperature ? nil : "The sender finds no temperature sensor.",
             answer.disk ? nil : "The sender cannot read the disk.",
             answer.containers ? nil : "The sender cannot read the containers."].compactMap(\.self)
        }
    }

    var severity: Severity? {
        switch self {
        case .noSender, .notificationsOff, .turningOn, .on(_, isCurrent: false): nil
        case .on: .normal
        case .senderStopped, .senderRemoved, .failed, .refused: .elevated
        }
    }
}

private extension AlertSender.Answer.Apple {
    var explanation: String? {
        switch reason {
        case "InvalidProviderToken", "MissingProviderToken": "Check the Apple key and its key ID on the server."
        case "ExpiredProviderToken": "Check the clock of the server."
        case "BadEnvironmentKeyInToken", "BadEnvironmentKeyIdInToken", "BadDeviceToken": "The Apple key or the iPhone uses a different Apple environment."
        case "TopicDisallowed", "DeviceTokenNotForTopic": "The Apple key does not permit alerts for Ranger."
        default: nil
        }
    }
}
