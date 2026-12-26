import Foundation

/// The container with the label `ranger.sender=1`. It sends alerts of its server through Apple while Ranger is closed.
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

            var isAccepted: Bool { status == 200 }
        }

        let containers: Bool
        let temperature: Bool
        let disk: Bool
        /// The sender sends a test alert only to a phone that it does not know.
        fileprivate(set) var apple: Apple?
    }

    private static let missing = "ranger-sender-missing"

    /// A phone that starts as new gets a test alert, and the answer then says what Apple does with it.
    static func register(_ request: Request, asNew: Bool) throws -> String {
        let register = "tell register \(try JSONEncoder().encode(request).base64EncodedString())"
        return """
        \(script)
        \(asNew ? "\(try unregistration(of: request.server)) >/dev/null 2>&1" : "")
        { reason=$(\(register) 2>&1 >&3) || printf '\\nfailed=%s\\n' "$(printf '%s\\n' "$reason" | tail -n 1)"; } 3>&1
        """
    }

    static func unregister(_ server: UUID) throws -> String { "\(script)\n\(try unregistration(of: server))" }

    private static func unregistration(of server: UUID) throws -> String {
        "tell unregister \(try JSONEncoder().encode(["server": server]).base64EncodedString())"
    }

    private static let script = """
    # ranger-alert-sender-v1
    \(SSHProbe.shell)
    sender=$(docker_within 5 ps -q --no-trunc --filter label=ranger.sender=1 --filter status=running 2>/dev/null | head -n 1)
    [ -n "$sender" ] || { echo \(missing); exit 0; }
    tell() { docker_within 40 exec "$sender" python /app/ranger_monitor.py "$@"; }
    """

    static func answer(in output: String) throws -> Answer {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        for line in lines.reversed() {
            if let answer = try? JSONDecoder().decode(Answer.self, from: Data(line.utf8)) { return answer }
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

    init(_ answer: AlertSender.Answer, at address: Address, on date: Date, replacing old: AlertRegistration?) {
        var answer = answer
        answer.apple = answer.apple ?? old?.answer.apple
        self.address = address
        self.date = date
        self.answer = answer
    }

    var isAccepted: Bool { answer.apple?.isAccepted == true }

    func isCurrent(for address: Address, at now: Date) -> Bool {
        isAccepted && self.address == address && (0..<Self.lifetime).contains(now.timeIntervalSince(date))
    }

    func covers(_ alert: String) -> Bool {
        guard isAccepted else { return false }
        switch alert {
        case LocalHistory.heatAlert: return answer.temperature
        case LocalHistory.diskAlert: return answer.disk
        default: return answer.containers && alert.hasPrefix(ManagedContainer.alertPrefix)
        }
    }
}

extension Snapshot {
    /// The alerts that this phone makes itself. The sender on the server sends the others.
    func localAlerts(with registration: AlertRegistration?) -> [String] {
        guard let registration, inventory?.runningAlertSender != nil else { return alerts }
        return alerts.filter { !registration.covers($0) }
    }
}

/// What Settings says about the alerts of one server.
enum ServerAlerts: Equatable {
    case noSender, senderStopped, senderRemoved, notificationsOff, turningOn
    case failed(String)
    case refused(AlertSender.Answer.Apple)
    case on(AlertSender.Answer, isCurrent: Bool)

    /// `inventory` is nil if Ranger cannot read the containers of the server now.
    init(inventory: [ManagedContainer]?, registration: AlertRegistration?, isRegistering: Bool, failure: String?, isAllowed: Bool) {
        if let inventory, inventory.runningAlertSender == nil {
            let isStopped = inventory.contains { $0.isAlertSender == true }
            self = isStopped ? .senderStopped : registration == nil ? .noSender : .senderRemoved
        } else if inventory == nil, registration == nil {
            self = .noSender
        } else if !isAllowed {
            self = .notificationsOff
        } else if isRegistering, registration?.isAccepted != true {
            self = .turningOn
        } else if let failure {
            self = .failed(failure)
        } else if let registration {
            let apple = registration.answer.apple ?? .init(status: nil, reason: nil)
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
        case .refused(let apple): [apple.explanation, apple.reason.map { "Apple’s answer: \($0)" }].compactMap(\.self)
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
