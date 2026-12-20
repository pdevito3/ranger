import SwiftUI
import WidgetKit

private struct HealthEntry: TimelineEntry {
    let date: Date
    let hosts: [WidgetHostSummary]
}

private struct HealthProvider: TimelineProvider {
    func placeholder(in context: Context) -> HealthEntry {
        let now = Date()
        return HealthEntry(date: now, hosts: [
            WidgetHostSummary(name: "Server 01", observedAt: now, isOffline: false, temperatureCelsius: 41, alertCount: 0),
            WidgetHostSummary(name: "Server 02", observedAt: now, isOffline: false, temperatureCelsius: 38, alertCount: 0)
        ])
    }

    func getSnapshot(in context: Context, completion: @escaping (HealthEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)) }
        else { completion(HealthEntry(date: Date(), hosts: (try? WidgetCache.read()) ?? [])) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<HealthEntry>) -> Void) {
        Task {
            let cached = Array(((try? WidgetCache.read()) ?? []).prefix(2))
            let hosts = await withTaskGroup(of: (Int, WidgetHostSummary).self) { group in
                for (index, host) in cached.enumerated() {
                    group.addTask { (index, await refresh(host)) }
                }
                var rows = cached
                for await (index, host) in group { rows[index] = host }
                return rows
            }
            let now = Date()
            let transitions = hosts.filter { !$0.isOffline }.compactMap { $0.observedAt?.addingTimeInterval($0.freshnessWindow ?? WidgetHostSummary.freshFor) }
            let dates = [now] + Set(transitions.filter { $0 > now }).sorted()
            let entries = dates.map { HealthEntry(date: $0, hosts: hosts) }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(15 * 60))))
        }
    }

    private func refresh(_ host: WidgetHostSummary) async -> WidgetHostSummary {
        struct Response: Decodable {
            let timestamp: Double
            let temperature: Double?
            let alertCount: Int
            let freshFor: Double?
        }
        guard let endpoint = host.endpoint else { return host }
        var request = URLRequest(url: endpoint.url.appendingPathComponent("v1/summary"))
        request.setValue("Bearer " + endpoint.token, forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await MonitorTransport.session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let sample = try JSONDecoder().decode(Response.self, from: data)
            return WidgetHostSummary(name: host.name, observedAt: Date(timeIntervalSince1970: sample.timestamp),
                                     isOffline: false, temperatureCelsius: sample.temperature, alertCount: sample.alertCount, freshnessWindow: sample.freshFor)
        } catch {
            return WidgetHostSummary(name: host.name, observedAt: host.observedAt, isOffline: true,
                                     temperatureCelsius: nil, alertCount: 0)
        }
    }
}

private extension WidgetHostSummary.Health {
    var color: Color {
        switch self {
        case .unknown, .stale: .secondary
        case .offline: .red
        case .alert: .orange
        case .healthy: .mint
        }
    }

    func label(alertCount: Int) -> String {
        switch self {
        case .unknown: "No data"
        case .stale: "Last seen"
        case .offline: "Offline"
        case .alert: alertCount == 1 ? "1 alert" : "\(alertCount) alerts"
        case .healthy: "Healthy"
        }
    }
}

private struct HostReading: View {
    let host: WidgetHostSummary
    let date: Date
    let compact: Bool

    var body: some View {
        let health = host.health(at: date)
        VStack(alignment: .leading, spacing: compact ? 2 : 6) {
            Text(host.name)
                .font(compact ? .subheadline.weight(.semibold) : .headline)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 4) {
                Circle().fill(health.color).frame(width: 6, height: 6)
                Text(health.label(alertCount: host.alertCount))
                if health == .stale, let observed = host.observedAt {
                    Text(observed, style: .time)
                }
                if compact, health != .offline, let temperature = host.temperatureCelsius {
                    Spacer(minLength: 2)
                    Text("\(temperature, specifier: "%.0f")°C")
                }
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            if !compact {
                if health != .offline, let temperature = host.temperatureCelsius {
                    Label("\(temperature, specifier: "%.0f")°C", systemImage: "thermometer.medium")
                        .font(.subheadline.monospacedDigit())
                } else if health != .stale, let observed = host.observedAt {
                    Text(observed, style: .time).font(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct HealthWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: HealthEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Ranger", systemImage: "waveform.path.ecg")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            if entry.hosts.isEmpty {
                Spacer(minLength: 2)
                Text("Waiting for data").font(.headline)
                Text("Open Ranger to sync your servers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
            } else if family == .systemSmall {
                ForEach(Array(entry.hosts.prefix(2).indices), id: \.self) { index in
                    Spacer(minLength: 0)
                    HostReading(host: entry.hosts[index], date: entry.date, compact: true)
                }
            } else {
                Spacer(minLength: 2)
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(entry.hosts.prefix(2).indices), id: \.self) { index in
                        if index > 0 { Divider() }
                        HostReading(host: entry.hosts[index], date: entry.date, compact: false)
                    }
                }
                Spacer(minLength: 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .containerBackground(.background, for: .widget)
    }
}

@main
struct RangerHealthWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetCache.kind, provider: HealthProvider()) { entry in
            HealthWidgetView(entry: entry)
        }
        .configurationDisplayName("Server health")
        .description("See your servers’ latest health, temperatures and alerts.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
