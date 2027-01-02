import SwiftUI

struct KeyPager: View {
    private static let narrowestKey: CGFloat = 44
    private static let height: CGFloat = 46
    let keyBar: KeyBar
    let session: TerminalSession
    @Binding var isShowingArrows: Bool
    @State private var width: CGFloat = 0
    @State private var page: Int? = 0
    @State private var pressCount = 0

    var body: some View {
        let length = max(Int(width / Self.narrowestKey), 1)
        let pages = keyBar.pages(of: length)
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    HStack(spacing: 0) {
                        ForEach(pages[index]) { cap($0.key).frame(width: width / CGFloat(length)) }
                    }
                    .frame(width: width, alignment: .leading)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden).scrollTargetBehavior(.paging).scrollPosition(id: $page)
        .frame(height: Self.height)
        .onChange(of: pages.count) { page = min(page ?? 0, max(pages.count - 1, 0)) }
        .background { GeometryReader { area in Color.clear.onChange(of: area.size.width, initial: true) { width = area.size.width } } }
        .padding(.horizontal, 4)
        .overlay(alignment: .bottom) { if pages.count > 1 { dots(pages.count) } }
        .clipShape(Capsule())
        .barSurface(radius: 23)
        .sensoryFeedback(.impact(weight: .light), trigger: pressCount)
    }

    private func dots(_ count: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { Circle().fill(Color.white.opacity($0 == page ? 1 : 0.3)).frame(width: 4, height: 4) }
        }
        .padding(.bottom, 4)
        .accessibilityElement().accessibilityLabel("Page \((page ?? 0) + 1) of \(count)").accessibilityIdentifier("terminal-key-page")
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func cap(_ key: TerminalKey) -> some View {
        if case .modifier(let modifier) = key {
            let state = modifier == .ctrl ? session.ctrl : session.alt
            label(key, isOn: state.isOn, isLocked: state == .locked)
                .onTapGesture { press(key) }
                .onLongPressGesture { hold(modifier) }
                .accessibilityElement().accessibilityLabel(key.spokenName).accessibilityIdentifier("key-" + key.label)
                .accessibilityValue(state == .locked ? "Locked" : state.isOn ? "On for the next key" : "Off")
                .accessibilityAddTraits(state.isOn ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(named: "Lock") { hold(modifier) }
        } else {
            let isOn = key == .arrows && isShowingArrows
            Button { press(key) } label: { label(key, isOn: isOn, isLocked: false) }
                .buttonStyle(CardButtonStyle())
                .accessibilityLabel(key.spokenName).accessibilityIdentifier("key-" + key.label)
                .accessibilityAddTraits(isOn ? .isSelected : [])
        }
    }

    private func label(_ key: TerminalKey, isOn: Bool, isLocked: Bool) -> some View {
        Group {
            if let icon = key.icon { Image(systemName: icon).font(.system(size: 16)) }
            else { Text(key.label).font(.system(size: 14, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.6) }
        }
        .foregroundStyle(isLocked ? .white : isOn ? Color.action : .primary)
        .padding(.horizontal, 3).frame(maxWidth: .infinity).frame(height: 26)
        .background { if isLocked { Capsule().fill(Color.action) } }
        .padding(.horizontal, 1)
        .frame(height: Self.height).contentShape(Rectangle())
    }

    private func press(_ key: TerminalKey) {
        pressCount += 1
        if key == .arrows { withAnimation(.snappy(duration: 0.2)) { isShowingArrows.toggle() } } else { session.press(key) }
    }

    private func hold(_ modifier: TerminalKey.Modifier) {
        pressCount += 1
        session.hold(modifier)
    }
}
