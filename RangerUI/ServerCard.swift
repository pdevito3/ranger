import Charts
import SwiftUI

struct ServerCard: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dynamicTypeSize) private var typeSize
    let host: Host
    var isLink = false

    var body: some View {
        let snapshot = fleet.snapshots[host.id]
        let health = fleet.health(of: host)
        VStack(spacing: 8) {
            ServerCardHeader(host: host, snapshot: snapshot, health: health, isLink: isLink)
            metrics(snapshot).opacity(health.readingOpacity)
            if isLink, let snapshot { TopContainers(snapshot: snapshot).opacity(health.readingOpacity) }
        }
        .padding(10)
        .cardSurface(tint: (snapshot?.system).tint)
    }

    @ViewBuilder
    private func metrics(_ snapshot: Snapshot?) -> some View {
        let sample = snapshot?.sample, system = snapshot?.system
        let rings = Group {
            UsageRing(title: "CPU", percent: sample?.cpuPercent, total: system?.cores.map(ReadingText.cores))
            UsageRing(title: "Memory", percent: sample?.memoryPercent, total: system?.memoryBytes.map(ReadingText.size))
            UsageRing(title: "Disk", percent: sample?.diskPercent, total: system?.diskBytes.map(ReadingText.size))
        }
        let live = fleet.liveReadings[host.id]?.readings ?? []
        let recent = (live.count >= 2 ? live : snapshot?.history ?? []).suffix(20)
        let rates = Group {
            ThroughputTile(title: "Network", verbs: ("Received", "Sent"), value: sample?.network, recent: recent.map(\.network))
            ThroughputTile(title: "I/O", verbs: ("Read", "Written"), value: sample?.diskIO, recent: recent.map(\.diskIO))
        }
        if typeSize.isAccessibilitySize {
            VStack(spacing: 8) { rings; rates }
        } else if typeSize > .xLarge {
            VStack(spacing: 8) {
                HStack(spacing: 8) { rings }
                HStack(spacing: 8) { rates }.fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 8) {
                HStack(spacing: 6) { rings }
                VStack(spacing: 6) { rates }.frame(width: 128)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ServerCardHeader: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let host: Host
    let snapshot: Snapshot?
    let health: WidgetHostSummary.Health
    let isLink: Bool

    var body: some View {
        HStack(spacing: 10) {
            ServerIcon(tint: (snapshot?.system).tint)
            if typeSize > .xLarge {
                VStack(alignment: .leading, spacing: 4) { name; status; temperature; age }
                Spacer(minLength: 0)
            } else {
                VStack(alignment: .leading, spacing: 5) { name; status }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 5) { temperature; age }.layoutPriority(1)
            }
            if isLink {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Color.primary.opacity(0.08), in: Circle())
                    .accessibilityHidden(true)
            }
        }
    }

    private var name: some View {
        Text(host.name).scaledFont(15, .semibold, relativeTo: .headline)
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
    }

    private var status: some View {
        let color = health.severity?.color ?? .secondary
        let system = snapshot?.system?.shortName ?? host.url.host ?? host.url.absoluteString
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            HealthDot(color: color)
            Group {
                if health == .healthy {
                    Text(system).accessibilityLabel("Online, " + system)
                } else {
                    Text("\(Text(health.label(alertCount: snapshot?.alerts.count ?? 0)).foregroundStyle(color)) · \(system)")
                }
            }
            .scaledFont(11.5, .medium).foregroundStyle(.secondary)
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.85)
        }
        .accessibilityIdentifier("server-status")
    }

    private var temperature: some View {
        TemperatureLabel(celsius: snapshot?.sample.temperature, textSize: 13)
            .opacity(health.readingOpacity)
            .accessibilityIdentifier("server-temperature")
    }

    private var age: some View {
        Group {
            if let snapshot, !health.isCurrent {
                Text("Seen " + Date(timeIntervalSince1970: snapshot.sample.timestamp)
                    .formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
            } else {
                Text("Uptime " + (snapshot?.system?.uptimeSeconds.map(ReadingText.uptime) ?? ReadingText.missing))
            }
        }
        .scaledFont(10.5, .medium).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
    }
}

private struct UsageRing: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let percent: Double?
    let total: String?

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                HStack(spacing: 16) {
                    ring.frame(width: 96)
                    VStack(alignment: .leading, spacing: 4) { titleText; totalText }
                    Spacer(minLength: 0)
                }
                .padding(12)
            } else {
                VStack(spacing: 7) { titleText; ring.frame(maxWidth: 72); totalText }
                    .padding(.vertical, 8).padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .tile()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ReadingText.spokenUsage(percent, total: total))
        .accessibilityIdentifier("ring-" + title)
    }

    private var titleText: some View {
        Text(title).scaledFont(10, .medium).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }

    private var totalText: some View {
        Text(total ?? ReadingText.missing).scaledFont(10, .medium)
            .foregroundStyle(total == nil ? .secondary : .primary).lineLimit(1).minimumScaleFactor(0.8)
    }

    private var ring: some View {
        PercentRing(percent: percent, textSize: 13, textInset: typeSize.isAccessibilitySize ? 16 : 8)
    }
}

private struct ThroughputTile: View {
    let title: String
    let verbs: (down: String, up: String)
    let value: Throughput?
    let recent: [Throughput?]

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).scaledFont(11, .semibold).foregroundStyle(.secondary)
                RateLines(value: value, textSize: 8.5)
            }
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            Sparkline(readings: recent)
                .frame(minWidth: 24, maxWidth: 46, maxHeight: 30)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tile()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ReadingText.spokenRates(value, verbs: verbs))
        .accessibilityIdentifier("rate-" + title)
    }
}

private struct Sparkline: View {
    let readings: [Throughput?]

    var body: some View {
        Chart {
            line(readings.map { $0?.down }, name: "down", color: .incoming)
            line(readings.map { $0?.up }, name: "up", color: .outgoing)
        }
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
        .chartXScale(domain: -max(readings.count - 1, 1)...0)
        .chartYScale(domain: 0...max(readings.compactMap { $0.map { max($0.down, $0.up) } }.max() ?? 0, 1))
        .accessibilityHidden(true)
    }

    @ChartContentBuilder
    private func line(_ values: [Double?], name: String, color: Color) -> some ChartContent {
        ForEach(values.indices, id: \.self) { index in
            if let value = values[index] {
                let time = PlottableValue.value("Reading", index - values.count + 1)
                let gapsBefore = values[..<index].count(where: { $0 == nil })
                if values[max(index - 1, 0)...min(index + 1, values.count - 1)].count(where: { $0 != nil }) == 1 {
                    PointMark(x: time, y: .value("Rate", value)).symbolSize(4).foregroundStyle(color)
                } else {
                    LineMark(x: time, y: .value("Rate", value), series: .value("Direction", "\(name) \(gapsBefore)"))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .foregroundStyle(color)
                }
            }
        }
        if let last = values.last ?? nil {
            PointMark(x: .value("Reading", 0), y: .value("Rate", last))
                .symbolSize(12).foregroundStyle(color)
        }
    }
}
