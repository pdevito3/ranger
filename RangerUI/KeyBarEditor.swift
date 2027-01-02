import SwiftUI

struct KeyBarEditor: View {
    @Binding var keyBar: KeyBar
    @Environment(\.dismiss) private var dismiss
    @State private var isAddingCustomKey = false
    @State private var isResetting = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(keyBar.slots) { slot in
                        KeyRow(key: slot.key).accessibilityElement(children: .combine).accessibilityIdentifier("slot-" + slot.key.label)
                    }
                    .onMove { keyBar.move(from: $0, to: $1) }
                    .onDelete { keyBar.remove(at: $0) }
                } header: { Text("In the bar") } footer: {
                    Text("Drag a key to change the order. Swipe the bar to see more keys. Tap ctrl or alt for the next key, or hold it to lock it.")
                }
                Section {
                    Button("Custom key…", systemImage: "plus.circle") { isAddingCustomKey = true }.accessibilityIdentifier("add-custom")
                } footer: { Text("A custom key types its text, and can press Enter.") }
                ForEach(keyBar.unusedKeys) { group in
                    Section(group.title) {
                        ForEach(group.keys, id: \.self) { key in
                            Button { withAnimation { keyBar.append(key) } } label: {
                                Label { KeyRow(key: key) } icon: { Image(systemName: "plus.circle") }
                            }
                            .accessibilityLabel("Add \(key.spokenName)").accessibilityIdentifier("add-" + key.label)
                        }
                    }
                }
                Section {
                    Button("Reset to default", role: .destructive) { isResetting = true }.accessibilityIdentifier("reset-keys")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Key bar").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .navigationDestination(isPresented: $isAddingCustomKey) {
                CustomKeyForm { keyBar.insertFirst($0) }
            }
            .confirmationDialog("Reset the key bar?", isPresented: $isResetting, titleVisibility: .visible) {
                Button("Reset", role: .destructive) { withAnimation { keyBar = KeyBar() } }
            } message: { Text("This removes your custom keys.") }
        }
        .tint(Color.action)
        .coveredOutsideApp()
        .preferredColorScheme(.dark)
    }
}

private struct KeyRow: View {
    let key: TerminalKey

    var body: some View {
        HStack(spacing: 12) {
            Text(key.label).monospaced().lineLimit(1).minimumScaleFactor(0.5).layoutPriority(1)
            if case .custom(let key) = key {
                Text(key.text + (key.pressesEnter ? " ↵" : "")).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

private struct CustomKeyForm: View {
    let add: (TerminalKey.Custom) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var text = ExactText(label: "Text", identifier: "custom-text")
    @State private var pressesEnter = true

    var body: some View {
        let key = TerminalKey.Custom(label: label, text: text.text, pressesEnter: pressesEnter)
        Form {
            Section {
                TextField("Label", text: $label)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("custom-label")
                    .onChange(of: label) { label = String(label.prefix(TerminalKey.Custom.longestLabel)) }
                ExactTextField(input: text, prompt: "Text")
                Toggle("Press Enter", isOn: $pressesEnter)
            } footer: {
                Text("The label has up to \(TerminalKey.Custom.longestLabel) characters. Do not put a password in a key, because Ranger does not keep keys in the Keychain.")
            }
            Button("Add key") {
                if let key { add(key) }
                dismiss()
            }
            .disabled(key == nil).accessibilityIdentifier("custom-add")
        }
        .navigationTitle("Custom key")
    }
}
