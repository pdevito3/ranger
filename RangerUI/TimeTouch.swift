import SwiftUI

/// A SwiftUI `DragGesture` in a scrolling page also takes the vertical swipes.
struct TimeTouch: UIViewRepresentable {
    let choose: (_ fractionOfWidth: Double) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let drag = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.touch))
        drag.maximumNumberOfTouches = 1
        drag.delegate = context.coordinator
        view.addGestureRecognizer(drag)
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.touch)))
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.choose = choose }

    func makeCoordinator() -> Coordinator { Coordinator(choose: choose) }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var choose: (_ fractionOfWidth: Double) -> Void

        init(choose: @escaping (Double) -> Void) { self.choose = choose }

        @objc func touch(_ gesture: UIGestureRecognizer) {
            guard let view = gesture.view, view.bounds.width > 0, [.began, .changed, .ended].contains(gesture.state) else { return }
            choose(min(max(gesture.location(in: view).x / view.bounds.width, 0), 1))
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let drag = gesture as? UIPanGestureRecognizer else { return true }
            let move = drag.translation(in: drag.view)
            return abs(move.x) > abs(move.y)
        }

        /// Newer iOS versions also go back with a swipe in the middle of a page.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }
    }
}
