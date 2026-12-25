import SwiftUI
import WidgetKit

struct HealthEntry: TimelineEntry {
    let date: Date
    let content: WidgetContent
}

private struct HealthProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> HealthEntry { HealthEntry(date: .now, content: .server(.example)) }

    func snapshot(for configuration: ChooseServer, in context: Context) async -> HealthEntry {
        context.isPreview ? placeholder(in: context) : HealthEntry(date: .now, content: content(for: configuration))
    }

    func timeline(for configuration: ChooseServer, in context: Context) async -> Timeline<HealthEntry> {
        var content = content(for: configuration)
        var changes: [Date] = []
        if case .server(let host) = content {
            let latest = await refresh(host)
            content = .server(latest)
            changes = latest.displayChanges(after: .now)
        }
        let now = Date()
        return Timeline(entries: ([now] + changes).map { HealthEntry(date: $0, content: content) },
                        policy: .after(now.addingTimeInterval(15 * 60)))
    }

    private func content(for configuration: ChooseServer) -> WidgetContent {
        WidgetContent(cache: Result { try WidgetCache.read() }, choice: configuration.server?.id)
    }

    private func refresh(_ host: WidgetHostSummary) async -> WidgetHostSummary {
        switch host.endpoint {
        case nil: host
        case .collector(let endpoint): await read(host, from: endpoint)
        case .ssh(let endpoint): await SSHReader.read(host, from: endpoint)
        }
    }

    private func read(_ host: WidgetHostSummary, from endpoint: CollectorEndpoint) async -> WidgetHostSummary {
        var request = URLRequest(url: endpoint.url.appendingPathComponent("v1/summary"))
        request.setValue("Bearer " + endpoint.token, forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await MonitorTransport.session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let sample = try JSONDecoder().decode(CollectorSummary.self, from: data)
            UserDefaults.standard.set(data, forKey: lastReadKey(endpoint))
            return host.replacingReading(with: sample)
        } catch {
            let saved = UserDefaults.standard.data(forKey: lastReadKey(endpoint))
            return host.offline(lastRead: saved.flatMap { try? JSONDecoder().decode(CollectorSummary.self, from: $0) })
        }
    }

    private func lastReadKey(_ endpoint: CollectorEndpoint) -> String { "lastRead." + endpoint.url.absoluteString }
}

private extension WidgetHostSummary {
    static var example: WidgetHostSummary {
        WidgetHostSummary(name: "Server 01", observedAt: .now, isOffline: false, temperatureCelsius: 41, alertCount: 0,
                          osID: "debian", cpuPercent: 13, memoryPercent: 59, diskPercent: 17, cores: 4,
                          memoryBytes: 8_100_000_000, diskBytes: 12_000_000_000_000, uptimeSeconds: 24_710_400, load: 0.23,
                          network: Throughput(down: 5_200, up: 1_100), diskIO: Throughput(down: 0, up: 16_400))
    }
}

@main
struct RangerHealthWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetCache.kind, intent: ChooseServer.self, provider: HealthProvider()) { entry in
            ServerWidgetView(entry: entry)
        }
        .configurationDisplayName("Server health")
        .description("See the latest health of one server. The widget shows your first server until you choose one.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
