import Foundation
import SwiftTerm
import Testing
@testable import Ranger

struct TerminalKeyTests {
    private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\u{1b}", with: "ESC") }

    @Test func specialKeysHaveTheCodesOfXterm() {
        #expect(SpecialKey.escape.bytes() == [27] && SpecialKey.tab.bytes() == [9] && SpecialKey.enter.bytes() == [13] && SpecialKey.backspace.bytes() == [127])
        let codes: [(SpecialKey, String)] = [(.up, "ESC[A"), (.down, "ESC[B"), (.right, "ESC[C"), (.left, "ESC[D"), (.home, "ESC[H"), (.end, "ESC[F"),
                                             (.backTab, "ESC[Z"), (.delete, "ESC[3~"), (.pageUp, "ESC[5~"), (.pageDown, "ESC[6~"),
                                             (.f1, "ESCOP"), (.f4, "ESCOS"), (.f5, "ESC[15~"), (.f6, "ESC[17~"), (.f10, "ESC[21~"), (.f11, "ESC[23~"), (.f12, "ESC[24~")]
        for (key, code) in codes { #expect(text(key.bytes()) == code, "\(key)") }
    }

    @Test func aProgramCanAskForOtherCodesOfTheCursorKeys() {
        #expect(text(SpecialKey.up.bytes(applicationCursor: true)) == "ESCOA" && text(SpecialKey.home.bytes(applicationCursor: true)) == "ESCOH")
        #expect(text(SpecialKey.up.bytes(control: true, applicationCursor: true)) == "ESC[1;5A")
        #expect(text(SpecialKey.pageUp.bytes(applicationCursor: true)) == "ESC[5~" && text(SpecialKey.backTab.bytes(applicationCursor: true)) == "ESC[Z")
    }

    @Test func ctrlAndAltChangeSpecialKeys() {
        #expect(text(SpecialKey.left.bytes(alt: true)) == "ESC[1;3D" && text(SpecialKey.left.bytes(control: true, alt: true)) == "ESC[1;7D")
        #expect(text(SpecialKey.f1.bytes(control: true)) == "ESC[1;5P" && text(SpecialKey.pageDown.bytes(control: true)) == "ESC[6;5~")
        #expect(SpecialKey.enter.bytes(alt: true) == [27, 13] && SpecialKey.enter.bytes(control: true) == [13])
        #expect(SpecialKey.backspace.bytes(alt: true) == [27, 127] && SpecialKey.backspace.bytes(control: true) == [8])
    }

    @Test func aTapIsForOneKeyAndAHoldIsForAllKeys() {
        var modifier = StickyModifier.off
        modifier.keyWasPressed()
        #expect(modifier == .off)
        modifier.tap()
        #expect(modifier == .once)
        modifier.keyWasPressed()
        #expect(modifier == .off)
        modifier.hold()
        modifier.keyWasPressed()
        #expect(modifier == .locked)
        modifier.tap()
        #expect(modifier == .off)
        modifier.tap()
        modifier.tap()
        #expect(modifier == .off)
        modifier.tap()
        modifier.hold()
        #expect(modifier == .locked)
    }

    @Test func aCustomKeyNeedsAShortLabelAndText() throws {
        #expect(TerminalKey.Custom(label: " ", text: "ls", pressesEnter: true) == nil)
        #expect(TerminalKey.Custom(label: "ls", text: "", pressesEnter: true) == nil)
        #expect(TerminalKey.Custom(label: "1234567", text: "ls", pressesEnter: true) == nil)
        let key = try #require(TerminalKey.Custom(label: " disk ", text: " df -h", pressesEnter: false))
        #expect(key.label == "disk" && key.text == " df -h")
    }

    @Test func onlyWebLinksOpen() {
        #expect(URL(webLink: "https://example.com/a?b=c")?.absoluteString == "https://example.com/a?b=c")
        #expect(URL(webLink: "HTTP://nas.local:8080") != nil)
        for text in ["tel:123", "file:///etc/passwd", "shortcuts://run", "https://", "/var/log", "javascript:alert(1)", ""] { #expect(URL(webLink: text) == nil, "\(text)") }
    }
}

@MainActor
struct EmulatorViewTests {
    private final class Shell: NSObject, TerminalViewDelegate {
        var input: [UInt8] = []
        func send(source: TerminalView, data: ArraySlice<UInt8>) { input += data }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    @Test(arguments: [
        "\u{1B}]1337;File=inline=1;width=4;height=4:iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==\u{7}",
        "\u{1B}Pq#1;2;100;0;0#1!99~-!99~-!99~-!99~-!99~-!99~-!99~-!99~-!99~-!99~-\u{1B}\\",
        "\u{1B}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1B}\\",
    ])
    func theEmulatorIgnoresAnImage(_ image: String) async throws {
        let view = EmulatorView(fontSize: 10), shell = Shell()
        view.terminalDelegate = shell
        view.feed(text: image + "\u{1B}[6n")
        for _ in 0..<100 where shell.input.last != UInt8(ascii: "R") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(String(decoding: shell.input, as: UTF8.self) == "\u{1B}[1;1R")
    }
}

struct KeyBarTests {
    private func custom(_ label: String) throws -> TerminalKey.Custom {
        try #require(TerminalKey.Custom(label: label, text: "df -h", pressesEnter: true))
    }

    private func labels(_ bar: KeyBar) -> [String] { bar.slots.map(\.key.label) }

    @Test func theSavedOrderComesBack() throws {
        var bar = KeyBar()
        bar.move(from: [0], to: 3)
        bar.remove(at: [0])
        bar.append(.special(.f5))
        bar.insertFirst(try custom("disk"))
        #expect(labels(bar).prefix(4) == ["disk", "ctrl", "esc", "tab"] && labels(bar).last == "f5")
        #expect(KeyBar(saved: bar.saved) == bar)
    }

    @Test func anEmptyBarStaysEmpty() {
        var bar = KeyBar()
        bar.remove(at: IndexSet(bar.slots.indices))
        #expect(KeyBar(saved: bar.saved).slots.isEmpty && bar.pages(of: 5).isEmpty)
    }

    @Test func aLayoutThatDoesNotDecodeGivesTheStandardBar() {
        for saved in [nil, Data(), Data("[{\"id\":1}]".utf8), Data("{\"keys\":[]}".utf8)] {
            #expect(KeyBar(saved: saved).slots.map(\.key) == TerminalKey.standard)
        }
    }

    @Test func equalCustomKeysAreSeparate() throws {
        var bar = KeyBar()
        bar.insertFirst(try custom("disk"))
        bar.insertFirst(try custom("disk"))
        #expect(Set(bar.slots.map(\.id)).count == bar.slots.count)
        bar.remove(at: [1])
        #expect(labels(bar).filter { $0 == "disk" }.count == 1)
    }

    @Test func aRemovedKeyIsAvailableAgain() {
        var bar = KeyBar()
        let names = { bar.unusedKeys.flatMap(\.keys).map(\.label) }
        #expect(!names().contains("esc") && names().contains("del") && names().contains("^D"))
        bar.remove(at: [0])
        #expect(names().first == "esc")
        #expect(Set(TerminalKey.standard).isSubset(of: TerminalKey.catalog.flatMap(\.keys)))
    }

    @Test func theLastPageHasTheRemainder() {
        let bar = KeyBar(), pages = bar.pages(of: 7)
        #expect(pages.map(\.count) == [7, 7, 4] && pages.flatMap(\.self) == bar.slots)
    }
}
