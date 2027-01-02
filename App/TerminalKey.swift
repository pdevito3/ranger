import Foundation

enum TerminalKey: Codable, Hashable, Sendable {
    case special(SpecialKey)
    case control(UInt8)
    case symbol(String)
    case modifier(Modifier)
    case arrows
    case paste
    case custom(Custom)

    enum Modifier: String, Codable, Sendable { case ctrl, alt }

    struct Custom: Codable, Hashable, Sendable {
        static let longestLabel = 6
        let label: String
        let text: String
        let pressesEnter: Bool
        var takesModifiers: Bool { text.count == 1 }

        init?(label: String, text: String, pressesEnter: Bool) {
            let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, label.count <= Self.longestLabel, !text.isEmpty else { return nil }
            self.label = label
            self.text = text
            self.pressesEnter = pressesEnter
        }
    }

    struct Group: Identifiable {
        let title: String
        let keys: [TerminalKey]
        var id: String { title }
    }

    static let standard: [Self] = [
        .special(.escape), .paste, .modifier(.ctrl), .special(.tab), .arrows, .special(.enter),
        letter("C"), .modifier(.alt), .special(.backTab), .symbol("/"), .symbol("|"), .symbol("~"),
        .symbol("-"), .special(.home), .special(.end), .special(.pageUp), .special(.pageDown), .special(.backspace),
    ]

    static let catalog = [
        Group(title: "Keys", keys: [.special(.escape), .paste, .modifier(.ctrl), .modifier(.alt), .arrows]
              + [.tab, .backTab, .enter, .backspace, .delete, .home, .end, .pageUp, .pageDown].map(Self.special)),
        Group(title: "Control", keys: ["C", "D", "Z", "L", "R", "A", "E", "K", "U", "W"].map(letter)),
        Group(title: "Symbols", keys: ["/", "|", "~", "-", "_", "$", "&", "*", "\\", "`"].map(Self.symbol)),
        Group(title: "Function", keys: SpecialKey.functionKeys.map(Self.special)),
    ]

    private static func letter(_ letter: Unicode.Scalar) -> Self { .control(UInt8(ascii: letter)) }

    var label: String {
        switch self {
        case .special(let key): key.label
        case .control(let code): "^\(Character(Unicode.Scalar(code)))"
        case .symbol(let text): text
        case .modifier(let modifier): modifier.rawValue
        case .arrows: "arrows"
        case .paste: "paste"
        case .custom(let key): key.label
        }
    }

    var icon: String? {
        switch self {
        case .special(.enter): "return"
        case .special(.backspace): "delete.left"
        case .arrows: "arrow.up.and.down.and.arrow.left.and.right"
        case .paste: "doc.on.clipboard"
        case .special, .control, .symbol, .modifier, .custom: nil
        }
    }

    var spokenName: String {
        switch self {
        case .special(let key): key.spokenName
        case .control(let code): "Control \(Character(Unicode.Scalar(code)))"
        case .modifier(.ctrl): "Control"
        case .modifier(.alt): "Alt"
        case .arrows: "Arrow keys"
        case .paste: "Paste"
        case .symbol, .custom: label
        }
    }
}

/// The codes are those of xterm.
enum SpecialKey: String, Codable, CaseIterable, Sendable {
    case escape, tab, backTab, enter, backspace, delete, up, down, left, right, home, end, pageUp, pageDown
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12

    static let functionKeys: [Self] = [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12]

    private enum Code { case byte(UInt8), cursor(Character), function(Character), number(Int) }

    private var code: Code {
        switch self {
        case .escape: .byte(27)
        case .tab: .byte(9)
        case .enter: .byte(13)
        case .backspace: .byte(127)
        case .up: .cursor("A")
        case .down: .cursor("B")
        case .right: .cursor("C")
        case .left: .cursor("D")
        case .end: .cursor("F")
        case .home: .cursor("H")
        case .backTab: .cursor("Z")
        case .f1: .function("P")
        case .f2: .function("Q")
        case .f3: .function("R")
        case .f4: .function("S")
        case .delete: .number(3)
        case .pageUp: .number(5)
        case .pageDown: .number(6)
        case .f5: .number(15)
        case .f6: .number(17)
        case .f7: .number(18)
        case .f8: .number(19)
        case .f9: .number(20)
        case .f10: .number(21)
        case .f11: .number(23)
        case .f12: .number(24)
        }
    }

    func bytes(control: Bool = false, alt: Bool = false, applicationCursor: Bool = false) -> [UInt8] {
        let modifier = (self == .backTab ? 2 : 1) + (alt ? 2 : 0) + (control ? 4 : 0)
        let isModified = control || alt
        switch code {
        case .byte(let byte): return (alt ? [27] : []) + [control && self == .backspace ? 8 : byte]
        case .cursor(let letter) where isModified: return Self.sequence("[1;\(modifier)\(letter)")
        case .function(let letter) where isModified: return Self.sequence("[1;\(modifier)\(letter)")
        case .cursor(let letter): return Self.sequence((applicationCursor && self != .backTab ? "O" : "[") + String(letter))
        case .function(let letter): return Self.sequence("O\(letter)")
        case .number(let number): return Self.sequence(isModified ? "[\(number);\(modifier)~" : "[\(number)~")
        }
    }

    private static func sequence(_ rest: String) -> [UInt8] { [27] + Array(rest.utf8) }

    var label: String {
        switch self {
        case .escape: "esc"
        case .backTab: "⇧tab"
        case .delete: "del"
        case .pageUp: "pgup"
        case .pageDown: "pgdn"
        default: rawValue
        }
    }

    var spokenName: String {
        switch self {
        case .backTab: "Shift Tab"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        default: rawValue.capitalized
        }
    }
}

enum StickyModifier: Equatable, Sendable {
    case off, once, locked

    var isOn: Bool { self != .off }

    mutating func tap() { self = isOn ? .off : .once }
    mutating func hold() { self = .locked }
    mutating func keyWasPressed() { if self == .once { self = .off } }
}
