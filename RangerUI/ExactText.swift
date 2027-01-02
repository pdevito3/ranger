import SwiftUI

/// Text for a shell. iOS must not change it, and a SwiftUI text field cannot turn off smart quotes.
@MainActor @Observable
final class ExactText: NSObject, UITextViewDelegate {
    private(set) var text = ""
    @ObservationIgnored private(set) lazy var view = makeView()
    private let label: String
    private let identifier: String
    private let takesFocus: Bool

    init(label: String, identifier: String, takesFocus: Bool = false) {
        self.label = label
        self.identifier = identifier
        self.takesFocus = takesFocus
    }

    private func makeView() -> UITextView {
        let view = ExactTextView()
        view.takesFocus = takesFocus
        view.accessibilityLabel = label
        view.accessibilityIdentifier = identifier
        view.delegate = self
        return view
    }

    func clear() {
        view.text = ""
        text = ""
    }

    func textViewDidChange(_ textView: UITextView) { text = textView.text }

    /// After this call, the keyboard of iOS changes two spaces to a period and a space.
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard text == " " else { return true }
        textView.insertText(text)
        return false
    }
}

private final class ExactTextView: UITextView {
    var takesFocus = false

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        if #available(iOS 18.0, *) {
            writingToolsBehavior = .none
            mathExpressionCompletionType = .no
        }
        keyboardAppearance = .dark
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        backgroundColor = .clear
        textContainerInset = .zero
        self.textContainer.lineFragmentPadding = 0
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if takesFocus, window != nil { becomeFirstResponder() }
    }
}

struct ExactTextField: View {
    let input: ExactText
    let prompt: String
    var topInset: CGFloat = 0
    var longestHeightInLines = 6.0

    var body: some View {
        Area(view: input.view, textForNewHeight: input.text, topInset: topInset, longestHeightInLines: longestHeightInLines)
            .overlay(alignment: .topLeading) {
                if input.text.isEmpty { Text(prompt).foregroundStyle(.secondary).padding(.top, topInset).lineLimit(1).allowsHitTesting(false).accessibilityHidden(true) }
            }
    }

    private struct Area: UIViewRepresentable {
        let view: UITextView
        let textForNewHeight: String
        let topInset: CGFloat
        let longestHeightInLines: Double

        func makeUIView(context: Context) -> UITextView { view }
        func updateUIView(_ view: UITextView, context: Context) { view.textContainerInset.top = topInset }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
            guard let width = proposal.width, width.isFinite, let line = uiView.font?.lineHeight else { return nil }
            let height = uiView.sizeThatFits(CGSize(width: width, height: .infinity)).height
            return CGSize(width: width, height: min(height, topInset + line * longestHeightInLines).rounded(.up))
        }
    }
}
