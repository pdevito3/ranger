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
            metrics(snapshot).opacity(health.isCurrent || health == .unknown ? 1 : 0.5)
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
        let gap = host.isSSH ? LocalHistory.maximumGap : sample?.freshnessWindow ?? 0
        let recent = snapshot.map { $0.history.suffix(30) } ?? []
        let rates = Group {
            ThroughputTile(title: "Network", verbs: ("Received", "Sent"), value: sample?.network,
                           recent: Array(recent), maximumGap: gap) { $0.network }
            ThroughputTile(title: "I/O", verbs: ("Read", "Written"), value: sample?.diskIO,
                           recent: Array(recent), maximumGap: gap) { $0.diskIO }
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
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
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
        let celsius = snapshot?.sample.temperature
        return HStack(spacing: 3) {
            Image(systemName: "thermometer.medium")
            Text(celsius.map(ReadingText.temperature) ?? ReadingText.missing)
        }
        .scaledFont(13, .semibold)
        .foregroundStyle(celsius.map { Severity(celsius: $0).color } ?? .secondary)
        .opacity(health.isCurrent || health == .unknown ? 1 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Temperature " + (celsius.map(ReadingText.temperature) ?? "unavailable"))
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
        .scaledFont(10.5, .medium).foregroundStyle(.secondary).lineLimit(1)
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
        .accessibilityValue([percent.map(ReadingText.percent) ?? "Unavailable", total].compactMap(\.self).joined(separator: ", "))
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
        let color = percent.map { Severity(percent: $0).color } ?? .secondary
        return RingShape(fraction: 1)
            .fill(color.opacity(0.22))
            .overlay {
                if let percent { RingShape(fraction: percent / 100).fill(color) }
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Text(percent.map(ReadingText.percent) ?? ReadingText.missing)
                    .scaledFont(13, .semibold).foregroundStyle(color)
                    .lineLimit(1).minimumScaleFactor(0.6).padding(8)
            }
    }
}

/// An arc that starts at the top and fills counterclockwise. Its width follows the diameter.
private struct RingShape: Shape {
    let fraction: Double

    func path(in rect: CGRect) -> Path {
        let width = rect.width * 0.095
        return Path { path in
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: (rect.width - width) / 2,
                        startAngle: .degrees(-90), endAngle: .degrees(-90 - 360 * min(max(fraction, 0), 1)), clockwise: true)
        }
        .strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

private struct ThroughputTile: View {
    let title: String
    let verbs: (down: String, up: String)
    let value: Throughput?
    let recent: [Reading]
    let maximumGap: TimeInterval
    let throughput: (Reading) -> Throughput?

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).scaledFont(11, .semibold).foregroundStyle(.secondary)
                rate("arrow.down", value?.down, .incoming)
                rate("arrow.up", value?.up, .outgoing)
            }
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            Sparkline(down: latest { throughput($0)?.down }, up: latest { throughput($0)?.up })
                .frame(minWidth: 24, maxWidth: 46, maxHeight: 30)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tile()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value.map {
            "\(verbs.down) \(ReadingText.rate($0.down)), \(verbs.up) \(ReadingText.rate($0.up))"
        } ?? "Unavailable")
        .accessibilityIdentifier("rate-" + title)
    }

    private func rate(_ icon: String, _ amount: Double?, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(color)
            Text(amount.map(ReadingText.rate) ?? ReadingText.missing)
        }
        .scaledFont(8.5, .semibold).lineLimit(1)
    }

    private func latest(_ value: (Reading) -> Double?) -> [HistoryPoint] {
        recent.segments(maximumGap: maximumGap, value: value).last ?? []
    }
}

private struct Sparkline: View {
    let down: [HistoryPoint]
    let up: [HistoryPoint]

    var body: some View {
        let times = (down + up).map(\.timestamp), end = times.max() ?? 0
        Chart {
            line(down, name: "down", color: .incoming)
            line(up, name: "up", color: .outgoing)
        }
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
        .chartXScale(domain: min(times.min() ?? 0, end - 60)...end)
        .chartYScale(domain: 0...max((down + up).map(\.value).max() ?? 0, 1))
        .accessibilityHidden(true)
    }

    @ChartContentBuilder
    private func line(_ points: [HistoryPoint], name: String, color: Color) -> some ChartContent {
        ForEach(points, id: \.timestamp) { point in
            LineMark(x: .value("Time", point.timestamp), y: .value("Rate", point.value), series: .value("Direction", name))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .foregroundStyle(color)
        }
        if let last = points.last {
            PointMark(x: .value("Time", last.timestamp), y: .value("Rate", last.value))
                .symbolSize(12).foregroundStyle(color)
        }
    }
}
