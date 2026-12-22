import Charts
import SwiftUI

struct HistoryPanel: View {
    let snapshot: Snapshot
    let maximumGap: TimeInterval
    @State private var selected: HistoryMetric?
    @State private var hours = 1
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct Segment: Identifiable {
        let id: String
        let line: String
        let points: [HistoryPoint]
    }

    var body: some View {
        let metrics = HistoryMetric.available(in: snapshot.history)
        let metric = selected ?? metrics.first ?? .cpu
        let end = snapshot.sample.timestamp, start = end - Double(hours * 3600)
        let readings = snapshot.history.filter { (start...end).contains($0.timestamp) }
        let segments = metric.lines.flatMap { line in
            readings.segments(maximumGap: maximumGap, value: line.value).enumerated().map { index, points in
                Segment(id: "\(line.name) \(index)", line: line.name, points: points)
            }
        }
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title; Spacer(minLength: 12); latest(metric) }
                VStack(alignment: .leading, spacing: 4) { title; latest(metric) }
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(metrics, id: \.self) { item in
                        SelectionPill(title: item.rawValue, isSelected: item == metric) { selected = item }
                            .accessibilityIdentifier("history-" + item.rawValue)
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            VStack(alignment: .leading, spacing: 14) {
                Picker("History range", selection: $hours) {
                    ForEach([1, 6, 24], id: \.self) { Text("\($0)h").tag($0) }
                }
                .pickerStyle(.segmented)
                if segments.isEmpty {
                    Text("No \(metric.rawValue) readings in this range.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 168)
                } else {
                    chart(segments, of: metric, from: start, to: end)
                }
                Text("Gaps mean Ranger has no reading.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 16)
        .panel()
    }

    private var title: some View { Text("History").font(.headline) }

    private func latest(_ metric: HistoryMetric) -> some View {
        let text = metric.latestText(snapshot.sample)
        return Text(text)
            .font(.subheadline.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityLabel("Latest \(metric.rawValue) \(text.replacing(ReadingText.missing, with: "unavailable"))")
            .accessibilityIdentifier("history-latest")
    }

    private func chart(_ segments: [Segment], of metric: HistoryMetric, from start: Double, to end: Double) -> some View {
        Chart(segments) { segment in
            ForEach(segment.points, id: \.timestamp) { point in
                let time = PlottableValue.value("Time", Date(timeIntervalSince1970: point.timestamp))
                let value = PlottableValue.value(metric.rawValue, point.value)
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
            AxisMarks(values: .automatic(desiredCount: typeSize.isAccessibilitySize ? 2 : 4)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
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
