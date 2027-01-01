import Charts
import SwiftUI

struct HistoryPanel: View {
    let snapshot: Snapshot
    let week: SavedTimeline?
    let maximumGap: TimeInterval
    let live: [Reading]?
    let isOffline: Bool
    @State private var selected: HistoryMetric?
    @State private var chosenRange: Range?
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Range: Hashable {
        case live, hours(Int), week

        var title: String {
            switch self {
            case .live: "Live"
            case .hours(let count): "\(count)h"
            case .week: TimelineRange.week.rawValue
            }
        }

        var seconds: TimeInterval {
            switch self {
            case .live: LiveReadings.window
            case .hours(let count): Double(count) * 3600
            case .week: TimelineRange.week.seconds
            }
        }
    }

    private static let periods = 240.0

    private struct Segment: Identifiable {
        let id: String
        let line: String
        let points: [HistoryPoint]
    }

    var body: some View {
        let metrics = HistoryMetric.available(in: snapshot.history)
        let metric = selected ?? metrics.first ?? .cpu
        let ranges = (live == nil ? [] : [Range.live]) + [1, 6, 24].map(Range.hours) + (week == nil ? [] : [.week])
        let range = chosenRange ?? ranges[0], isLive = range == .live
        let end = snapshot.sample.timestamp, start = end - range.seconds
        let readings = (isLive ? live ?? [] : snapshot.history).filter { (start...end).contains($0.timestamp) }
        let segments = metric.lines.flatMap { line in
            let segments = range == .week ? week?.segments(of: line, from: start, to: end) ?? []
                : readings.segments(maximumGap: isLive ? LiveReadings.maximumGap : maximumGap, value: line.value).map { $0.extremes(every: range.seconds / Self.periods) }
            return segments.enumerated().map { Segment(id: "\(line.name) \($0)", line: line.name, points: $1) }
        }
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title; Spacer(minLength: 12); latest(metric) }
                VStack(alignment: .leading, spacing: 4) { title; latest(metric) }
            }
            .padding(.horizontal, 16)
            PillRow(selection: metric) {
                ForEach(metrics, id: \.self) { item in
                    SelectionPill(title: item.rawValue, isSelected: item == metric) { selected = item }
                        .accessibilityIdentifier("history-" + item.rawValue)
                }
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            VStack(alignment: .leading, spacing: 14) {
                RangePicker(ranges: ranges, initial: range, identifier: "history-range", title: \.title) { chosenRange = $0 }.id(ranges)
                if isLive, readings.count < 2 {
                    message(isOffline ? "The server is offline." : "Waiting for live readings.")
                } else if segments.isEmpty {
                    message("No \(metric.rawValue) readings in this range.")
                } else {
                    chart(segments, of: metric, from: start, to: end, isLive: isLive)
                }
                Text("Gaps mean Ranger has no reading.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 16)
        .panel()
    }

    private var title: some View { Text("History").font(.headline) }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 168)
    }

    private func latest(_ metric: HistoryMetric) -> some View {
        let text = metric.latestText(snapshot.sample)
        return Text(text)
            .font(.subheadline.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityLabel("Latest \(metric.rawValue) \(text.replacing(ReadingText.missing, with: "unavailable"))")
            .accessibilityIdentifier("history-latest")
    }

    private func chart(_ segments: [Segment], of metric: HistoryMetric, from start: Double, to end: Double, isLive: Bool) -> some View {
        Chart(segments) { segment in
            ForEach(segment.points, id: \.timestamp) { point in
                let time = PlottableValue.value("Time", Date(timeIntervalSince1970: point.timestamp))
                let value = PlottableValue.value(metric.rawValue, point.value)
                if let peak = point.peak {
                    let peak = PlottableValue.value("Peak", peak)
                    AreaMark(x: time, yStart: value, yEnd: peak, series: .value("Segment", segment.id)).opacity(0.25)
                    LineMark(x: time, y: peak, series: .value("Segment", "Peak " + segment.id)).lineStyle(StrokeStyle(lineWidth: 1)).opacity(0.5)
                }
                if segment.points.count == 1 {
                    PointMark(x: time, y: value).symbolSize(20)
                } else {
                    LineMark(x: time, y: value, series: .value("Segment", segment.id))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .foregroundStyle(by: .value("Line", segment.line))
        }
        .chartForegroundStyleScale(domain: metric.lines.map(\.name), range: metric.lines.count == 1 ? [Color.outgoing] : [.incoming, .outgoing])
        .chartLegend(metric.lines.count == 1 ? .hidden : .visible)
        .chartXScale(domain: Date(timeIntervalSince1970: start)...Date(timeIntervalSince1970: end))
        .chartYScale(domain: .automatic(includesZero: metric != .temperature, dataType: Double.self) { domain in
            domain += metric.smallestAxis(around: domain)
        })
        .chartXAxis {
            if isLive {
                AxisMarks(values: [start, (start + end) / 2, end].map(Date.init(timeIntervalSince1970:))) { mark in
                    AxisGridLine()
                    AxisValueLabel(anchor: mark.index == 2 ? .topTrailing : .topLeading) {
                        if isOffline {
                            Text(mark.as(Date.self) ?? .now, format: .dateTime.hour().minute())
                        } else {
                            Text(["2 min ago", "1 min ago", "Now"][mark.index])
                        }
                    }
                }
            } else {
                timeAxis(over: end - start, hasLargeText: typeSize.isAccessibilitySize)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { tick in
                AxisGridLine()
                if let value = tick.as(Double.self) { AxisValueLabel { Text(metric.text(value)) } }
            }
        }
        .frame(height: 168)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityLabel(metric.rawValue + " history")
        .accessibilityIdentifier("history-chart")
    }
}
