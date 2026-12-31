import SwiftUI

/// iOS reports a tap on a segmented control a moment after the segment changes. A SwiftUI `Picker` writes its old selection again when a reading arrives in that moment, and the tap is lost.
struct RangePicker<Range: Hashable>: UIViewRepresentable {
    let ranges: [Range]
    let initial: Range
    let identifier: String
    let title: (Range) -> String
    let choose: (Range) -> Void

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: ranges.map(title))
        control.selectedSegmentIndex = ranges.firstIndex(of: initial) ?? 0
        control.accessibilityIdentifier = identifier
        control.addAction(UIAction { [unowned control] _ in choose(ranges[control.selectedSegmentIndex]) }, for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {}
}
