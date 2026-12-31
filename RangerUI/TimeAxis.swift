import Charts
import SwiftUI

@AxisContentBuilder
func timeAxis(over seconds: TimeInterval, hasLargeText: Bool) -> some AxisContent {
    if seconds > 86_400 {
        AxisMarks(values: .stride(by: .day, count: hasLargeText ? 3 : 1)) { _ in
            AxisGridLine()
            AxisValueLabel(format: .dateTime.weekday(.abbreviated))
        }
    } else {
        AxisMarks(values: .automatic(desiredCount: hasLargeText ? 2 : 4)) { _ in
            AxisGridLine()
            AxisValueLabel(format: .dateTime.hour().minute())
        }
    }
}
