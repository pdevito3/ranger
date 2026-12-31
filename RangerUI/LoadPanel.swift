import SwiftUI

extension ContainerColors.Choice {
    private static let own = [Color(light: 0x1F66D6, dark: 0x3F82F7), Color(light: 0x0E93B5, dark: 0x4FC6E0), Color(light: 0x7A45CF, dark: 0xA77BF3),
                              Color(light: 0xC74A9B, dark: 0xEE8CCB), Color(light: 0x1B2F6B, dark: 0xC9DBFF)]

    var color: Color {
        switch self {
        case .own(let number): Self.own[number]
        case .others: Color(light: 0x7F838F, dark: 0x9599A5)
        case .outside: Color(light: 0xADB2BE, dark: 0x5F6370)
        }
    }
}

struct LoadPanel: View {
    let hostID: UUID
    let snapshot: Snapshot
    let timeline: TimelineReader
    let currentOpacity: Double
    @State private var selected = LoadResource.cpu
    @State private var showsAll = false
    @State private var colors = ContainerColors()
    @State private var range = TimelineRange.day
    @State private var chosenTime: TimeInterval?
    @State private var charts: [LoadResource: LoadTimeline] = [:]
    @State private var greatestInCharts: [ServerLoad] = []
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let shortList = 5

    private struct ChartSource: Equatable {
        let range: TimelineRange
        let readAt: TimeInterval?
        let cores: Int?
        let memoryBytes: Double?
        let minute: Int
    }

    private var chartSource: ChartSource {
        ChartSource(range: range, readAt: timeline.saved[range]?.answer.now, cores: snapshot.system?.cores, memoryBytes: snapshot.system?.memoryBytes,
                    minute: Int(snapshot.sample.timestamp / 60))
    }

    var body: some View {
        if !snapshot.loads.isEmpty || timeline.saved.values.contains(where: \.answer.hasContainers) { panels }
    }

    private var panels: some View {
        let current = snapshot.loads, loads = chosenTime.map(loads) ?? current, opacity = chosenTime == nil ? currentOpacity : 1
        return VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Where the load is").font(.headline).padding(.horizontal, 10).accessibilityAddTraits(.isHeader)
                ForEach(loads, id: \.resource) { load in
                    LoadBar(load: load, colors: colors, isSelected: load.resource == shown(in: loads)?.resource) { selected = load.resource }
                }
                .opacity(opacity)
                past(at: chosenTime).padding(10)
            }
            .padding(.horizontal, 6).padding(.top, 16)
            .panel()
            if let load = shown(in: loads) { list(load).opacity(opacity) }
        }
        .onChange(of: current, initial: true) { if chosenTime == nil { colors.update(for: current + greatestInCharts) } }
        .onChange(of: greatestInCharts) { colors.update(for: current + greatestInCharts) }
        .task(id: chartSource) {
            let (charts, greatest) = await Self.charts(of: timeline.saved[range], on: snapshot.system, until: snapshot.sample.timestamp)
            guard !Task.isCancelled else { return }
            self.charts = charts
            greatestInCharts = greatest
            chosenTime = chosenTime.flatMap { time in charts.values.contains { $0.hasContainers && $0.start...$0.end ~= time } ? time : nil }
        }
    }

    private nonisolated static func charts(of saved: SavedTimeline?, on system: SystemInfo?, until end: TimeInterval) async -> ([LoadResource: LoadTimeline], greatest: [ServerLoad]) {
        guard let saved, let system else { return ([:], []) }
        let charts = LoadResource.allCases.compactMap { LoadTimeline(of: $0, in: saved, on: system, until: end) }
        return (Dictionary(uniqueKeysWithValues: charts.map { ($0.resource, $0) }), charts.map(\.greatestUseOfEachContainer))
    }

    private func shown(in loads: [ServerLoad]) -> ServerLoad? { loads.first { $0.resource == selected } ?? loads.first }

    private func loads(at time: TimeInterval) -> [ServerLoad] {
        LoadResource.allCases.compactMap { charts[$0] }.filter(\.hasContainers).map { $0.load(at: time, containers: snapshot.inventory ?? []) }
    }

    @ViewBuilder
    private func past(at time: TimeInterval?) -> some View {
        let title = time.map { ReadingText.moment(Date(timeIntervalSince1970: $0), at: .now) } ?? (snapshot.sample.isStale ? "Last reading" : "Now")
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        let chart = charts[selected] ?? charts.values.first, hasChart = chart?.hasContainers == true
        VStack(alignment: .leading, spacing: 10) {
            if hasChart || range != .day || timeline.saved[.week]?.answer.hasContainers == true {
                layout {
                    Text(title).font(.subheadline.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("load-time")
                    RangePicker(ranges: TimelineRange.allCases, initial: range, identifier: "load-range", title: \.rawValue) { range = $0 }.fixedSize()
                }
            }
            if let chart, hasChart {
                self.chart(chart, at: time, title: title)
                if time == nil {
                    Text("Drag on the chart to see the load at another time.").font(.footnote).foregroundStyle(.secondary)
                } else {
                    Button("Back to now") { chosenTime = nil }.font(.footnote.weight(.medium)).accessibilityIdentifier("load-now")
                }
            }
            if let message = timeline.saved[range].reasonForMissingContainers(state: timeline.state, inventory: snapshot.inventory) {
                ZStack(alignment: .topLeading) {
                    // The page must not move under a finger when a message of two lines comes after one of one line.
                    Text("\n").hidden()
                    Text(message).foregroundStyle(.secondary).accessibilityIdentifier("load-message")
                }
                .font(.footnote)
            } else if let chart, !hasChart {
                // Linux on some small computers does not count the memory of containers.
                Text("The alert sender has no \(chart.resource == .cpu ? "CPU" : "memory") values of the containers.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func chart(_ timeline: LoadTimeline, at time: TimeInterval?, title: String) -> some View {
        LoadChart(timeline: timeline, colors: colors).equatable()
            .chartOverlay { proxy in
                GeometryReader { space in
                    if let plot = proxy.plotFrame.map({ space[$0] }) {
                        TimeTouch { position in chosenTime = position < 1 ? timeline.start + position * (timeline.end - timeline.start) : nil }
                            .overlay(alignment: .leading) {
                                if let time {
                                    Rectangle().fill(.primary).frame(width: 1.5)
                                        .offset(x: (time - timeline.start) / (timeline.end - timeline.start) * plot.width - 0.75)
                                        .allowsHitTesting(false)
                                }
                            }
                            .frame(width: plot.width, height: plot.height).offset(x: plot.minX, y: plot.minY)
                    }
                }
            }
            .frame(height: 150)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(timeline.resource.rawValue + " by container over time")
            .accessibilityValue(title + ", " + spoken(time.map { timeline.load(at: $0, containers: []) } ?? shown(in: snapshot.loads)))
            .accessibilityHint("Swipe up or down to choose a time")
            .accessibilityAdjustableAction { direction in chosenTime = timeline.timeForVoiceOver(movedBy: direction == .increment ? 1 : -1, from: time) }
            .accessibilityIdentifier("load-chart")
    }

    private func spoken(_ load: ServerLoad?) -> String { load?.spoken ?? "No reading" }

    private func list(_ load: ServerLoad) -> some View {
        let isShort = !showsAll && load.items.count > Self.shortList + 1
        return VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title(load); Spacer(minLength: 12); subtitle }
                VStack(alignment: .leading, spacing: 4) { title(load); subtitle }
            }
            .padding(.bottom, 4)
            if load.items.isEmpty {
                Text("No container readings at this time.").font(.footnote).foregroundStyle(.secondary).padding(.vertical, 13)
            }
            ForEach(isShort ? Array(load.items.prefix(Self.shortList)) : load.items) { item in
                row(item)
                Divider()
            }
            if isShort {
                Button("Show all \(load.items.count) containers") { showsAll = true }
                    .font(.subheadline).multilineTextAlignment(.leading).padding(.vertical, 13)
                    .accessibilityIdentifier("load-show-all")
                Divider()
            }
            if let outside = load.outside {
                LoadRow(name: "Not in a container", color: .outside, use: outside)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("load-outside")
            }
        }
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 4)
        .panel()
    }

    @ViewBuilder
    private func row(_ item: ServerLoad.Item) -> some View {
        let container = item.currentContainer
        let limit = item.peak == nil && item.use.resource == .memory && container?.isNearMemoryLimit == true ? container?.memoryLimitPercent : nil
        let row = LoadRow(name: item.name, color: colors.choice(for: item.id), use: item.use, peak: item.notablePeak, limitPercent: limit)
        if let container {
            NavigationLink { ContainerPage(hostID: hostID, containerID: container.id) } label: { row }
                .buttonStyle(CardButtonStyle())
                .accessibilityIdentifier("load-" + item.name)
        } else {
            row.accessibilityElement(children: .combine).accessibilityIdentifier("load-" + item.name)
        }
    }

    private func title(_ load: ServerLoad) -> some View {
        Text(load.resource.rawValue + " by container").font(.headline).accessibilityAddTraits(.isHeader)
    }

    private var subtitle: some View { Text("Share of server").font(.footnote).foregroundStyle(.secondary) }
}

private struct LoadBar: View {
    let load: ServerLoad
    let colors: ContainerColors
    let isSelected: Bool
    let select: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
        Button(action: select) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    layout {
                        Text(load.resource.rawValue).font(.subheadline.weight(.medium))
                        Text(load.containers.capacityText + (load.notablePeakPercent.map { ", peak " + ReadingText.percent($0) } ?? ""))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text(load.percent.map(ReadingText.percent) ?? ReadingText.missing)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(load.percent.map { Severity(percent: $0).color } ?? .secondary)
                }
                bar
            }
            .padding(10)
            .background(Color.primary.opacity(isSelected ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityLabel(load.resource.rawValue + " load")
        .accessibilityValue(ReadingText.spokenUsage(load.percent, total: load.containers.capacityText))
        .accessibilityHint("Shows the containers in order of use")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("load-bar-" + load.resource.rawValue)
    }

    private var bar: some View {
        GeometryReader { space in
            HStack(spacing: 0) {
                ForEach(load.bar(colors), id: \.color) { part in
                    let width = part.fractionOfServer * space.size.width
                    part.color.color.frame(width: max(width - 1.5, 0)).frame(width: width, alignment: .leading)
                }
            }
        }
        .frame(height: 24)
        .background(Color.primary.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct LoadRow: View {
    let name: String
    let color: ContainerColors.Choice
    let use: ResourceUse
    var peak: ResourceUse?
    var limitPercent: Double?
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var dot = 9.0
    @ScaledMetric(relativeTo: .subheadline) private var shareWidth = 42.0

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            RoundedRectangle(cornerRadius: dot / 3, style: .continuous).fill(color.color).frame(width: dot, height: dot)
                .accessibilityHidden(true)
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).foregroundStyle(color == .outside ? .secondary : .primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : typeSize > .xLarge ? 2 : 1)
                    if let peak { Text("Peak \(peak.shareText), \(peak.amountText)").font(.caption).foregroundStyle(.secondary) }
                    if let limitPercent { MemoryLimitLabel(percent: limitPercent) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(use.amountText).font(.footnote).foregroundStyle(.secondary)
                    Text(use.shareText).fontWeight(.semibold).foregroundStyle(color == .outside ? .secondary : .primary)
                        .frame(minWidth: typeSize.isAccessibilitySize ? 0 : shareWidth, alignment: .trailing)
                }
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6).layoutPriority(1)
            }
        }
        .font(.subheadline)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

private struct MemoryLimitLabel: View {
    let percent: Double

    var body: some View {
        Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(ReadingText.percent(percent)) of its memory limit")
            .font(.caption.weight(.medium)).foregroundStyle(Severity.critical.color)
            .accessibilityLabel(ReadingText.percent(percent) + " of its memory limit")
    }
}

struct MemoryLimitNotice: View {
    let containers: [ManagedContainer]

    var body: some View {
        NoticePanel(title: "Near the memory limit", icon: "exclamationmark.triangle.fill", severity: .critical, details: containers.compactMap { container in
            guard let percent = container.memoryLimitPercent, let limit = container.memoryLimitBytes else { return nil }
            return "\(container.name) uses \(ReadingText.percent(percent)) of its \(ReadingText.size(limit))."
        } + ["At the limit, Linux can stop a container."])
    }
}

struct TopContainers: View {
    let snapshot: Snapshot
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let top = snapshot.loads.compactMap(\.greatest), nearLimit = snapshot.containersNearMemoryLimit
        if !top.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
                    ForEach(top, id: \.use.resource) { item in line(item) }
                }
                if let first = nearLimit.first {
                    Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(nearLimit.count == 1 ? first.name + " is" : "\(nearLimit.count) containers are") near the memory limit")
                        .foregroundStyle(Severity.critical.color).lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .scaledFont(11.5, .medium)
            .padding(.horizontal, 4).padding(.top, 2)
        }
    }

    @ViewBuilder
    private func line(_ item: ServerLoad.Item) -> some View {
        let title = Text(item.use.resource.rawValue).foregroundStyle(.secondary)
        let name = Text(item.name).lineLimit(typeSize > .xLarge ? 2 : 1).frame(maxWidth: .infinity, alignment: .leading)
        let amount = Text(item.use.amountText).foregroundStyle(.secondary)
        let share = Text(item.use.shareText).fontWeight(.semibold)
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                title
                name
                HStack(spacing: 10) { amount; share }
            }
        } else {
            GridRow {
                title.fixedSize()
                name
                amount.fixedSize().gridColumnAlignment(.trailing)
                share.fixedSize().gridColumnAlignment(.trailing)
            }
        }
    }
}
