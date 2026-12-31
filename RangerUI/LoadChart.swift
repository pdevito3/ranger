import Charts
import SwiftUI

struct LoadChart: View, Equatable {
    let timeline: LoadTimeline
    let colors: ContainerColors
    @Environment(\.dynamicTypeSize) private var typeSize

    nonisolated static func == (first: Self, second: Self) -> Bool { first.timeline == second.timeline && first.colors == second.colors }

    var body: some View {
        let highest = timeline.highestTick
        // A `Chart` without a mark needs iOS 27.
        Chart { RuleMark(y: .value("Share", 0)).foregroundStyle(.clear) }
            .chartXScale(domain: Date(timeIntervalSince1970: timeline.start)...Date(timeIntervalSince1970: timeline.end))
            .chartYScale(domain: 0...highest)
            .chartXAxis { timeAxis(over: timeline.end - timeline.start, hasLargeText: typeSize.isAccessibilitySize) }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, highest / 2, highest]) { tick in
                    AxisGridLine()
                    AxisValueLabel { Text(ReadingText.percent((tick.as(Double.self) ?? 0) * 100)) }
                }
            }
            .chartBackground { proxy in
                GeometryReader { space in
                    if let plot = proxy.plotFrame.map({ space[$0] }) {
                        areas(highest: highest).frame(width: plot.width, height: plot.height).offset(x: plot.minX, y: plot.minY)
                    }
                }
            }
    }

    private func areas(highest: Double) -> some View {
        Canvas { context, size in
            func point(_ time: TimeInterval, _ fraction: Double) -> CGPoint {
                CGPoint(x: (time - timeline.start) / (timeline.end - timeline.start) * size.width, y: (1 - fraction / highest) * size.height)
            }
            for layer in timeline.layers(colors) {
                var area = Path()
                for bands in layer.unbrokenParts {
                    area.addLines(bands.map { point($0.time, $0.top) } + bands.reversed().map { point($0.time, $0.bottom) })
                    area.closeSubpath()
                }
                context.fill(area, with: .color(layer.color.color))
            }
            var peaks = Path()
            for bands in timeline.peaks { peaks.addLines(bands.map { point($0.time, $0.top) }) }
            context.stroke(peaks, with: .color(.primary.opacity(0.55)), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
        }
    }
}
