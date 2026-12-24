import SwiftUI
import WidgetKit

struct ServerWidgetView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.widgetFamily) private var family
    let entry: HealthEntry

    var body: some View {
        content
            .dynamicTypeSize(isLargeText ? .accessibility1 : min(typeSize, .large))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .containerBackground(for: .widget) { CardGradient(tint: tint) }
    }

    /// A widget cannot grow, so large text gets fewer values at one fixed size.
    private var isLargeText: Bool { typeSize > .xLarge }

    private var tint: Color {
        guard case .server(let host) = entry.content else { return .distribution(nil) }
        return .distribution(host.osID)
    }

    @ViewBuilder
    private var content: some View {
        switch entry.content {
        case .waiting:
            WidgetMessage(title: "Waiting for data", detail: "Open Ranger to sync your servers.")
        case .removed:
            WidgetMessage(title: "Server removed", detail: "Edit this widget to choose a server.")
        case .server(let host):
            let reading = ServerReading(host: host, date: entry.date)
            switch (family, isLargeText) {
            case (.systemSmall, false): SmallServer(reading: reading)
            case (.systemSmall, true): SmallServerLargeText(reading: reading)
            case (_, false): MediumServer(reading: reading)
            case (_, true): MediumServerLargeText(reading: reading)
            }
        }
    }
}

private struct WidgetMessage: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let detail: String

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: isLarge ? 2 : 4) {
            ServerIcon(tint: .distribution(nil), size: isLarge ? 16 : 26)
            Spacer(minLength: 0)
            Text(title).scaledFont(isLarge ? 9.5 : 14, .semibold)
            Text(detail).scaledFont(isLarge ? 8.5 : 11.5, .medium).foregroundStyle(.secondary)
        }
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
    }
}

private struct ServerReading {
    let host: WidgetHostSummary
    let health: WidgetHostSummary.Health
    let observed: String?

    init(host: WidgetHostSummary, date: Date) {
        self.host = host
        health = host.health(at: date)
        observed = host.observedAt.map { ReadingText.timeOrDay($0, at: date) }
    }

    var usages: [Usage] {
        [Usage(title: "CPU", percent: host.cpuPercent, total: host.cores.map(ReadingText.cores)),
         Usage(title: "Memory", percent: host.memoryPercent, total: host.memoryBytes.map(ReadingText.size)),
         Usage(title: "Disk", percent: host.diskPercent, total: host.diskBytes.map(ReadingText.size))]
    }
}

private struct Usage: Identifiable {
    let title: String
    let percent: Double?
    let total: String?

    var id: String { title }
}

private struct MediumServer: View {
    let reading: ServerReading

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                header { uptime; load }
                header { uptime }
                header {}
            }
            Rectangle().fill(.primary.opacity(0.1)).frame(height: 1).padding(.vertical, 8)
            HStack(spacing: 10) {
                ForEach(reading.usages) { UsageColumn(usage: $0) }
                RateColumn(title: "Network", value: reading.host.network, verbs: ("Received", "Sent"))
                RateColumn(title: "I/O", value: reading.host.diskIO, verbs: ("Read", "Written"))
            }
            .opacity(reading.health.readingOpacity)
        }
    }

    private func header(@ViewBuilder values: () -> some View) -> some View {
        HStack(spacing: 8) {
            ServerIcon(tint: .distribution(reading.host.osID), size: 28)
            ServerIdentity(reading: reading)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                TemperatureLabel(celsius: reading.host.temperatureCelsius, textSize: 11.5)
                values()
            }
            .fixedSize()
            .opacity(reading.health.readingOpacity)
        }
    }

    private var uptime: some View {
        HeaderValue(title: "Uptime", icon: "power", text: reading.host.uptimeSeconds.map(ReadingText.shortUptime))
    }

    private var load: some View {
        HeaderValue(title: "Load", icon: "waveform.path.ecg.rectangle", text: reading.host.load.map(ReadingText.load))
    }
}

private struct SmallServer: View {
    let reading: ServerReading

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                ServerIcon(tint: .distribution(reading.host.osID), size: 28)
                Spacer(minLength: 4)
                TemperatureLabel(celsius: reading.host.temperatureCelsius, textSize: 12).opacity(reading.health.readingOpacity)
            }
            Spacer(minLength: 4)
            ServerIdentity(reading: reading)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                ForEach(reading.usages) { usage in
                    VStack(spacing: 4) {
                        PercentRing(percent: usage.percent, textSize: 10, textInset: 4)
                        ColumnTitle(usage.title, textSize: 9)
                    }
                    .spoken(usage)
                }
            }
            .opacity(reading.health.readingOpacity)
        }
    }
}

private struct MediumServerLargeText: View {
    let reading: ServerReading

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                ServerIdentity(reading: reading)
                Spacer(minLength: 4)
                TemperatureLabel(celsius: reading.host.temperatureCelsius, textSize: 10).fixedSize()
                    .opacity(reading.health.readingOpacity)
            }
            HStack(spacing: 14) {
                ForEach(reading.usages) { usage in
                    VStack(spacing: 2) {
                        PercentRing(percent: usage.percent, textSize: 9, textInset: 7)
                        ColumnTitle(usage.title, textSize: 8)
                    }
                    .frame(maxWidth: .infinity)
                    .spoken(usage)
                }
            }
            .opacity(reading.health.readingOpacity)
        }
    }
}

private struct SmallServerLargeText: View {
    let reading: ServerReading

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ServerIdentity(reading: reading)
            Spacer(minLength: 2)
            VStack(spacing: 0) {
                ForEach(reading.usages) { usage in
                    HStack {
                        Text(usage.title).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(usage.percent.map(ReadingText.percent) ?? ReadingText.missing)
                            .foregroundStyle(usage.percent.map { Severity(percent: $0).color } ?? .secondary)
                    }
                    .spoken(usage)
                }
                HStack {
                    Text("Temp").foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    TemperatureLabel(celsius: reading.host.temperatureCelsius, textSize: 8.5)
                }
            }
            .scaledFont(8.5, .semibold).lineLimit(1).minimumScaleFactor(0.7)
            .opacity(reading.health.readingOpacity)
        }
    }
}

private struct ServerIdentity: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let reading: ServerReading

    var body: some View {
        let status = reading.health.label(alertCount: reading.host.alertCount)
        let color = reading.health.severity?.color ?? .secondary
        let isLarge = typeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: isLarge ? 0 : 2) {
            Text(reading.host.name).scaledFont(isLarge ? 9.5 : 13.5, .semibold).minimumScaleFactor(0.75)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                HealthDot(color: color, size: isLarge ? 4.5 : 6)
                Text("\(Text(status).foregroundStyle(reading.health == .healthy ? .secondary : color))\(reading.observed.map { " · " + $0 } ?? "")")
                    .minimumScaleFactor(0.75)
            }
            .scaledFont(isLarge ? 7.5 : 10, .medium).foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status + (reading.observed.map { ", read " + $0 } ?? ""))
        }
        .lineLimit(1)
    }
}

private struct HeaderValue: View {
    let title: String
    let icon: String
    let text: String?

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            Text(text ?? ReadingText.missing)
        }
        .scaledFont(11.5, .medium).foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title + " " + (text ?? "unavailable"))
    }
}

private struct UsageColumn: View {
    let usage: Usage

    var body: some View {
        VStack(spacing: 5) {
            ColumnTitle(usage.title)
            PercentRing(percent: usage.percent, textSize: 11, textInset: 6)
            Text(usage.total ?? ReadingText.missing).scaledFont(10, .medium)
                .foregroundStyle(usage.total == nil ? .secondary : .primary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .spoken(usage)
    }
}

private struct RateColumn: View {
    let title: String
    let value: Throughput?
    let verbs: (down: String, up: String)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ColumnTitle(title)
            Spacer(minLength: 0)
            RateLines(value: value, textSize: 10, spacing: 8)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ReadingText.spokenRates(value, verbs: verbs))
    }
}

private struct ColumnTitle: View {
    let title: String
    let textSize: CGFloat

    init(_ title: String, textSize: CGFloat = 10) {
        self.title = title
        self.textSize = textSize
    }

    var body: some View {
        Text(title).scaledFont(textSize, .medium).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }
}

private extension View {
    func spoken(_ usage: Usage) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(usage.title)
            .accessibilityValue(ReadingText.spokenUsage(usage.percent, total: usage.total))
    }
}
