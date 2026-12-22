import Foundation

struct Throughput: Codable, Equatable, Sendable {
    let down: Double
    let up: Double
}

enum Severity: Int, Comparable, Sendable {
    case normal, elevated, critical

    init(percent: Double) {
        self = percent >= 85 ? .critical : percent >= 60 ? .elevated : .normal
    }

    init(celsius: Double) {
        self = celsius >= 80 ? .critical : celsius >= 50 ? .elevated : .normal
    }

    static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension WidgetHostSummary.Health {
    var severity: Severity? {
        switch self {
        case .unknown: nil
        case .healthy: .normal
        case .alert, .stale: .elevated
        case .offline: .critical
        }
    }

    var isCurrent: Bool { self == .healthy || self == .alert }

    var readingOpacity: Double { isCurrent || self == .unknown ? 1 : 0.5 }

    func label(alertCount: Int) -> String {
        switch self {
        case .unknown: "Waiting"
        case .healthy: "Online"
        case .alert: alertCount == 1 ? "1 alert" : "\(alertCount) alerts"
        case .stale: "Stale"
        case .offline: "Offline"
        }
    }
}
