import SwiftTerm
import UIKit

@MainActor @Observable
final class TerminalSession: NSObject {
    enum State: Equatable { case connecting, connected, ended(String) }

    private static let savedFontSize = "terminal.font-size"
    static let fontSizes = 7.0...20.0

    private(set) var state = State.connecting
    private(set) var title = ""
    private(set) var ctrl = StickyModifier.off { didSet { view.controlModifier = ctrl.isOn } }
    private(set) var alt = StickyModifier.off { didSet { view.metaModifier = alt.isOn } }
    private(set) var fontSize: Double
    /// SwiftUI makes a session for each update of the parent view and discards it. Only a session on the screen gets an emulator.
    @ObservationIgnored private(set) lazy var view = makeView()
    @ObservationIgnored private let host: Host
    @ObservationIgnored private let link = TerminalLink()

    init(host: Host) {
        self.host = host
        let saved = UserDefaults.standard.double(forKey: Self.savedFontSize)
        fontSize = Self.fontSizes.contains(saved) ? saved : 10
    }

    private func makeView() -> EmulatorView {
        let view = EmulatorView(fontSize: fontSize)
        view.terminalDelegate = self
        // The emulator reports only a change of its first size.
        if let size = view.terminalInputStateSnapshot()?.dimensions { link.resize(to: .init(columns: size.cols, rows: size.rows)) }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(ctrlWasUsed), name: .terminalViewControlModifierReset, object: view)
        center.addObserver(self, selector: #selector(altWasUsed), name: .terminalViewMetaModifierReset, object: view)
        return view
    }

    func run() async {
        do {
            try await link.run(host: host) { [weak self] in
                Task { @MainActor in self?.shellStarted() }
            } receive: { [emulator = view.feedSender] in emulator.feed(byteArray: $0) }
            state = .ended("The session ended.")
        } catch {
            state = .ended((error as? RangerError ?? SSHConnection.connectionLost).localizedDescription)
        }
        _ = view.resignFirstResponder()
    }

    private func shellStarted() {
        guard state == .connecting else { return }
        state = .connected
    }

    func press(_ key: TerminalKey) {
        switch key {
        case .special(let key): press(key)
        case .control(let code): send((alt.isOn ? [27] : []) + [code & 0x1F])
        case .symbol(let text): view.insertText(text)
        case .custom(let key):
            if key.takesModifiers { view.insertText(key.text) } else { send(Array(key.text.replacing("\n", with: "\r").utf8)) }
            if key.pressesEnter { press(.enter) }
        case .modifier(.ctrl): ctrl.tap()
        case .modifier(.alt): alt.tap()
        case .paste: view.paste(nil)
        case .arrows: break
        }
    }

    func press(_ key: SpecialKey) {
        send(key.bytes(control: ctrl.isOn, alt: alt.isOn, applicationCursor: view.terminalInputStateSnapshot()?.applicationCursor ?? false))
    }

    func hold(_ modifier: TerminalKey.Modifier) {
        switch modifier {
        case .ctrl: ctrl.hold()
        case .alt: alt.hold()
        }
    }

    func submit(_ message: String) {
        view.pasteText(message)
        Task {
            // A program such as Claude Code reads text and Enter that arrive together as one paste.
            try? await Task.sleep(for: .milliseconds(50))
            view.send(SpecialKey.enter.bytes())
        }
    }

    func setFontSize(_ size: Double) {
        fontSize = size
        view.font = EmulatorView.font(of: size)
        UserDefaults.standard.set(size, forKey: Self.savedFontSize)
    }

    private func send(_ bytes: [UInt8]) {
        view.send(bytes)
        ctrl.keyWasPressed()
        alt.keyWasPressed()
    }

    @objc private func ctrlWasUsed() { ctrl.keyWasPressed() }
    @objc private func altWasUsed() { alt.keyWasPressed() }
}

extension TerminalSession: TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) { link.send(data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { link.resize(to: .init(columns: newCols, rows: newRows)) }
    func setTerminalTitle(source: TerminalView, title: String) { self.title = title }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        guard let url = URL(webLink: request.link) else { return }
        UIApplication.shared.open(url)
    }
}

extension URL {
    /// The text comes from the server, and another scheme could start an action in a different app.
    init?(webLink text: String) {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false else { return nil }
        self = url
    }
}

final class EmulatorView: TerminalView {
    static let background = UIColor(hex: 0x1A1B26)
    private static let colors: [UInt32] = [0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
                                           0x737AA2, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5]

    static func font(of size: Double) -> UIFont { .monospacedSystemFont(ofSize: size, weight: .regular) }

    convenience init(fontSize: Double) {
        // The server chooses the length of an OSC sequence, and the emulator keeps it in memory.
        // The display limit also stops Sixel images. Some small image files become gigabytes in memory.
        self.init(frame: CGRect(x: 0, y: 0, width: 390, height: 500), font: Self.font(of: fontSize),
                  options: TerminalOptions(cursorStyle: .steadyBlock, scrollback: 5_000, enableSixelReported: false,
                                            kittyGraphics: .init(storageLimitBytesPerScreen: 0),
                                            inlineImages: .init(maximumPixelDimension: 0, maximumDisplayDimension: 0),
                                            maximumOscBytes: 1_048_576))
        inputAccessoryView = nil
        keyboardAppearance = .dark
        nativeBackgroundColor = Self.background
        nativeForegroundColor = UIColor(hex: 0xC0CAF5)
        caretColor = UIColor(hex: 0xC0CAF5)
        installColors(Self.colors.map { Color(red: UInt16($0 >> 16 & 255) * 257, green: UInt16($0 >> 8 & 255) * 257, blue: UInt16($0 & 255) * 257) })
        accessibilityLabel = "Terminal"
        accessibilityIdentifier = "terminal"
    }

    /// A blink is an animation without an end, and it uses the battery.
    nonisolated override func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
        let steady: CursorStyle = switch newStyle {
        case .blinkBlock, .steadyBlock: .steadyBlock
        case .blinkUnderline, .steadyUnderline: .steadyUnderline
        case .blinkBar, .steadyBar: .steadyBar
        }
        super.cursorStyleChanged(source: source, newStyle: steady)
    }

    /// SwiftTerm ignores alt when ctrl is on. With alt, it sends a line feed for Enter, and programs expect a carriage return.
    override func insertText(_ text: String) {
        guard controlModifier || metaModifier, terminalInputStateSnapshot()?.keyboardEnhancementFlags.isEmpty == true else {
            return super.insertText(text)
        }
        if text == "\n" {
            send(SpecialKey.enter.bytes(control: controlModifier, alt: metaModifier))
            controlModifier = false
            metaModifier = false
        } else {
            if controlModifier, metaModifier {
                send([27])
                metaModifier = false
            }
            super.insertText(text)
        }
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}
