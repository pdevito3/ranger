import Foundation

enum ReadingText {
    static let missing = "--"

    static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0))) + "%"
    }

    static func share(_ value: Double) -> String { value > 0 && value < 1 ? "<1%" : percent(value) }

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

    static func shortUptime(_ seconds: Double) -> String {
        String(uptime(seconds).prefix { $0 != " " })
    }

    static func load(_ average: Double) -> String { average.formatted(.number.precision(.fractionLength(2))) }

    static func timeOrDay(_ date: Date, at now: Date, calendar: Calendar = .current) -> String {
        calendar.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func moment(_ date: Date, at now: Date, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        let day = days == 0 ? "Today" : days == 1 ? "Yesterday" : date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return day + ", " + date.formatted(date: .omitted, time: .shortened)
    }

    static func cores(_ count: Int) -> String { count == 1 ? "1 Core" : "\(count) Cores" }

    static func usedCores(_ amount: Double) -> String {
        amount > 0 && amount <= 0.05 ? "<0.1 cores" : amount.formatted(.number.precision(.fractionLength(1))) + " cores"
    }

    static func spokenUsage(_ percentage: Double?, total: String?) -> String {
        [percentage.map(percent) ?? "Unavailable", total].compactMap(\.self).joined(separator: ", ")
    }

    static func spokenRates(_ value: Throughput?, verbs: (down: String, up: String)) -> String {
        value.map { "\(verbs.down) \(rate($0.down)), \(verbs.up) \(rate($0.up))" } ?? "Unavailable"
    }

    private static func scaled(_ amount: Double, units: [String]) -> String {
        var (value, unit) = (amount, 0)
        var smallestShownAs1000: Double { unit == 0 ? 999.5 : 999.95 }
        while value >= smallestShownAs1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return value.formatted(.number.precision(.fractionLength(unit == 0 ? 0...0 : 0...1))) + " " + units[unit]
    }
}
