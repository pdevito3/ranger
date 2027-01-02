import SwiftUI

struct TerminalPage: View {
    let host: Host
    @State private var session: TerminalSession
    @State private var keyBar = KeyBar(saved: UserDefaults.standard.data(forKey: Self.savedKeyBar))
    @State private var message = ExactText(label: "Message or command", identifier: "terminal-message", takesFocus: true)
    @State private var isComposing = false
    @State private var isKeyboardUp = false
    @State private var isShowingArrows = false
    @State private var isEditingKeys = false
    @State private var opensKeyboardAfterEditing = false
    @Environment(\.verticalSizeClass) private var height
    private static let savedKeyBar = "terminal.key-bar"

    init(host: Host) {
        self.host = host
        _session = State(initialValue: TerminalSession(host: host))
    }

    private var isConnected: Bool { session.state == .connected }
    private var isLow: Bool { height == .compact }

    var body: some View {
        VStack(spacing: 0) {
            TerminalHeader(host: host, session: session, isEditingKeys: $isEditingKeys)
            TerminalSurface(view: session.view)
                .id(ObjectIdentifier(session))
                .padding(.horizontal, 6)
                .overlay { if case .ended(let reason) = session.state { endedPanel(reason) } }
                .overlay(alignment: .bottomTrailing) {
                    if isShowingArrows, isConnected, !(isLow && isComposing) {
                        ArrowPad(isLow: isLow, press: session.press).padding(.trailing, 10)
                            .transition(.scale(scale: 0.8, anchor: .bottomTrailing).combined(with: .opacity))
                    }
                }
            if isComposing { composer }
            bar
        }
        .background(Color(uiColor: EmulatorView.background).ignoresSafeArea())
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .coveredOutsideApp()
        .preferredColorScheme(.dark)
        .task(id: ObjectIdentifier(session)) { await session.run() }
        .onChange(of: session.state) { _, state in
            guard state == .connected, !isComposing else { return }
            if isEditingKeys { opensKeyboardAfterEditing = true } else { _ = session.view.becomeFirstResponder() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { isKeyboardUp = Self.hasKeyboard($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in isKeyboardUp = false }
        .onChange(of: keyBar) { UserDefaults.standard.set(keyBar.saved, forKey: Self.savedKeyBar) }
        .onChange(of: isEditingKeys) {
            guard isEditingKeys else { return }
            opensKeyboardAfterEditing = isKeyboardUp
            input.resignFirstResponder()
        }
        .sheet(isPresented: $isEditingKeys) {
            if opensKeyboardAfterEditing, isConnected { input.becomeFirstResponder() }
        } content: { KeyBarEditor(keyBar: $keyBar) }
    }

    /// After a rotation, iOS also announces a keyboard that is not there, with no height.
    private static func hasKeyboard(_ notification: Notification) -> Bool {
        (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0 > 0
    }

    private func endedPanel(_ reason: String) -> some View {
        VStack(spacing: 14) {
            Text(reason).font(.subheadline).multilineTextAlignment(.center).accessibilityIdentifier("terminal-end-reason")
            Button("Connect again") { session = TerminalSession(host: host) }
                .buttonStyle(.borderedProminent).tint(Color.action).accessibilityIdentifier("terminal-reconnect")
        }
        .padding(20).barSurface(radius: 24).padding(24)
    }

    private var composer: some View {
        ExactTextField(input: message, prompt: "Message or command", topInset: isLow ? 16 : 14, longestHeightInLines: isLow ? 2 : 6)
            .padding(.leading, isLow ? 52 : 16).padding(.trailing, isLow ? 60 : 16).padding(.bottom, isLow ? 16 : 54)
            .overlay(alignment: .bottom) {
                HStack {
                    Button { message.view.paste(nil) } label: { Image(systemName: "doc.on.clipboard").frame(width: 44, height: 44) }
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Paste into message").accessibilityIdentifier("terminal-message-paste")
                    Spacer()
                    Button {
                        session.submit(message.text)
                        message.clear()
                    } label: {
                        Image(systemName: "return").fontWeight(.semibold).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(Color.action.opacity(isConnected ? 1 : 0.35), in: Circle())
                    }
                    .disabled(!isConnected)
                    .accessibilityLabel("Send message").accessibilityIdentifier("terminal-send")
                }
                .font(.system(size: 17))
                .padding(.leading, 4).padding([.trailing, .bottom], isLow ? 4 : 8)
            }
            .buttonStyle(CardButtonStyle())
            .background(Color.black.opacity(0.25))
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(Color.white.opacity(0.16)) }
            .padding(.horizontal, 10).padding(.top, 6)
    }

    private var bar: some View {
        HStack(spacing: 8) {
            KeyPager(keyBar: keyBar, session: session, isShowingArrows: $isShowingArrows)
            HStack(spacing: 0) {
                if !isKeyboardUp, !isComposing {
                    Button { session.press(.enter) } label: { Image(systemName: "return").frame(width: 44, height: 46) }
                        .foregroundStyle(Color.action).accessibilityLabel("Enter").accessibilityIdentifier("terminal-enter")
                    Divider().frame(height: 18)
                }
                Button(action: toggleKeyboard) {
                    Image(systemName: isKeyboardUp ? "keyboard.chevron.compact.down" : "keyboard").frame(width: 44, height: 46)
                }
                .accessibilityLabel(isKeyboardUp ? "Hide keyboard" : "Show keyboard").accessibilityIdentifier("terminal-keyboard")
                Divider().frame(height: 18)
                Button(action: toggleComposer) {
                    Image(systemName: "square.and.pencil").frame(width: 44, height: 46).foregroundStyle(isComposing ? Color.action : .primary)
                }
                .accessibilityLabel("Write a message").accessibilityAddTraits(isComposing ? .isSelected : [])
                .accessibilityIdentifier("terminal-compose")
            }
            .font(.system(size: 17))
            .barSurface(radius: 23)
        }
        .buttonStyle(CardButtonStyle())
        .disabled(!isConnected).opacity(isConnected ? 1 : 0.5)
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    private var input: UIView { isComposing ? message.view : session.view }

    private func toggleKeyboard() {
        guard isKeyboardUp else { return _ = input.becomeFirstResponder() }
        // A tap on the terminal moves the keyboard there, also while the message is open.
        for view in [message.view, session.view] { view.resignFirstResponder() }
    }

    private func toggleComposer() {
        isComposing.toggle()
        if !isComposing { _ = session.view.becomeFirstResponder() }
    }
}

private struct TerminalSurface: UIViewRepresentable {
    let view: EmulatorView
    func makeUIView(context: Context) -> EmulatorView { view }
    func updateUIView(_ view: EmulatorView, context: Context) {}
    static func dismantleUIView(_ view: EmulatorView, coordinator: ()) { _ = view.updateUiClosed() }
}

private struct TerminalHeader: View {
    let host: Host
    let session: TerminalSession
    @Binding var isEditingKeys: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        let lines = height == .compact ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 1))
        HStack(spacing: 4) {
            Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                .accessibilityLabel("Close terminal").accessibilityIdentifier("terminal-close")
            lines {
                Text(host.name).font(.headline).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("terminal-status")
                }
            }
            .frame(maxWidth: .infinity)
            TerminalMenu(session: session, isEditingKeys: $isEditingKeys)
        }
        .font(.system(size: 20)).foregroundStyle(.primary).tint(Color.action)
        .padding(.horizontal, 6).padding(.bottom, height == .compact ? 0 : 4)
    }

    private var color: Color {
        switch session.state {
        case .connecting: .yellow
        case .connected: .green
        case .ended: .red
        }
    }

    private var status: String {
        let account = [host.url.user, host.url.host].compactMap(\.self).joined(separator: "@")
        return switch session.state {
        case .connecting: "Connecting to \(account)"
        case .connected: session.title.isEmpty ? account : session.title
        case .ended: "Disconnected"
        }
    }
}

/// A separate view, because a new title updates the header, and an update of an open menu loses a tap.
private struct TerminalMenu: View {
    let session: TerminalSession
    @Binding var isEditingKeys: Bool

    var body: some View {
        Menu {
            Section("Text size") {
                sizeButton("Larger", icon: "textformat.size.larger", change: 1)
                sizeButton("Smaller", icon: "textformat.size.smaller", change: -1)
            }
            Button("Edit key bar", systemImage: "keyboard") { isEditingKeys = true }.accessibilityIdentifier("terminal-edit-keys")
        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
            .accessibilityLabel("Terminal options").accessibilityIdentifier("terminal-options")
    }

    private func sizeButton(_ title: String, icon: String, change: Double) -> some View {
        let size = session.fontSize + change
        return Button(title, systemImage: icon) { session.setFontSize(size) }
            .menuActionDismissBehavior(.disabled)
            .disabled(!TerminalSession.fontSizes.contains(size))
    }
}

private struct ArrowPad: View {
    let isLow: Bool
    let press: (SpecialKey) -> Void

    var body: some View {
        Group {
            if isLow {
                HStack(spacing: 6) { arrow(.left); arrow(.up); arrow(.down); arrow(.right) }
            } else {
                VStack(spacing: 6) {
                    arrow(.up)
                    HStack(spacing: 6) { arrow(.left); arrow(.down); arrow(.right) }
                }
            }
        }
        .padding(10).barSurface(radius: 28)
    }

    private func arrow(_ key: SpecialKey) -> some View {
        Button { press(key) } label: {
            Image(systemName: "chevron." + key.rawValue).font(.title3.weight(.semibold)).foregroundStyle(Color.action)
                .frame(width: 60, height: 46).background(Color.action.opacity(0.18), in: Capsule())
        }
        .buttonStyle(CardButtonStyle()).buttonRepeatBehavior(.enabled)
        .accessibilityLabel(key.spokenName).accessibilityIdentifier("arrow-" + key.rawValue)
    }
}

extension View {
    @ViewBuilder func barSurface(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(iOS 26.0, *) { glassEffect(.regular.interactive(), in: shape) }
        else { background(.ultraThinMaterial, in: shape).overlay { shape.strokeBorder(Color.white.opacity(0.12)) } }
    }
}
