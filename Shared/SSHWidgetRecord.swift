import Foundation

struct SSHWidgetRecord: Codable, Equatable {
    /// The widget asks iOS for a new timeline after 15 minutes, but iOS can wait longer.
    private static let freshFor: TimeInterval = 30 * 60
    /// iOS asks for one timeline for each size of a widget.
    private static let reconnectDelay: TimeInterval = 60

    private struct Refusal: Codable, Equatable {
        let publishedReading: Date?
    }

    enum Plan: Equatable {
        case read
        case show(WidgetHostSummary)
    }

    private var reading: WidgetHostSummary?
    private var refusal: Refusal?
    private var failedAt: Date?

    func plan(for published: WidgetHostSummary, at now: Date) -> Plan {
        let latest = latest(published)
        // A server can block a phone that repeats a refused password.
        if refusal == Refusal(publishedReading: published.observedAt) { return .show(latest.offline()) }
        if isRecent(latest.observedAt, at: now) { return .show(latest) }
        if isRecent(failedAt, at: now) { return .show(latest.offline()) }
        return .read
    }

    private func isRecent(_ date: Date?, at now: Date) -> Bool {
        date.map { (0..<Self.reconnectDelay).contains(now.timeIntervalSince($0)) } ?? false
    }

    mutating func succeeded(with sample: ServerSample, from published: WidgetHostSummary, at now: Date) -> WidgetHostSummary {
        var history = LocalHistory()
        history.observe(sample.reading, system: sample.system, containers: sample.containers, containersError: sample.containersError,
                        controlsEnabled: false, at: now.timeIntervalSince1970)
        let reading = WidgetHostSummary(id: published.id, name: published.name, snapshot: history.snapshot, isOffline: false,
                                        endpoint: published.endpoint)
        self = Self(reading: reading)
        return latest(published)
    }

    mutating func failed(from published: WidgetHostSummary, passwordRefused: Bool, at now: Date) -> WidgetHostSummary {
        failedAt = now
        if passwordRefused { refusal = Refusal(publishedReading: published.observedAt) }
        return latest(published).offline()
    }

    private func latest(_ published: WidgetHostSummary) -> WidgetHostSummary {
        var latest = published
        if let reading, reading.observedAt ?? .distantPast > published.observedAt ?? .distantPast {
            latest = reading
            latest.name = published.name
        }
        latest.freshnessWindow = Self.freshFor
        return latest
    }
}
