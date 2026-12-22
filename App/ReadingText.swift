import Foundation

enum ReadingText {
    static let missing = "--"

    static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0))) + "%"
    }

    static func usage(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + "%"
    }

    static func temperature(_ celsius: Double) -> String {
        celsius.formatted(.number.precision(.fractionLength(0...1))) + "°C"
    }

    static func size(_ bytes: Double) -> String { scaled(bytes, units: ["B", "KB", "MB", "GB", "TB", "PB"]) }

    static func rate(_ bytesPerSecond: Double) -> String {
        scaled(bytesPerSecond, units: ["B/s", "K/s", "M/s", "G/s", "T/s"])
    }

    static func uptime(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        let (days, hours, rest) = (minutes / 1440, minutes / 60 % 24, minutes % 60)
        if days > 0 { return "\(days)d \(hours)h \(rest)m" }
        if hours > 0 { return "\(hours)h \(rest)m" }
        return rest > 0 ? "\(rest)m" : "<1m"
    }

    static func cores(_ count: Int) -> String { count == 1 ? "1 Core" : "\(count) Cores" }

    private static func scaled(_ amount: Double, units: [String]) -> String {
        var (value, unit) = (amount, 0)
        // 999.95 would print as "1,000", so step up to the next unit first.
        while value >= (unit == 0 ? 999.5 : 999.95), unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return value.formatted(.number.precision(.fractionLength(unit == 0 ? 0...0 : 0...1))) + " " + units[unit]
    }
}
