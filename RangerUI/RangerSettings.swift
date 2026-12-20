import SwiftUI
import UserNotifications

struct HostEditor: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dismiss) private var dismiss
    let host: Host?
    @State private var name: String
    @State private var address: String
    @State private var token = ""
    @State private var problem: String?

    init(host: Host?) {
        self.host = host
        _name = State(initialValue: host?.name ?? "")
        _address = State(initialValue: host?.url.absoluteString ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("Monitor URL", text: $address)
                        .keyboardType(.URL).textContentType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Server") } footer: {
                    Text("Enter the full address of your Ranger monitor, including the port if needed.")
                }
                Section {
                    SecureField("Access token", text: $token)
                        .textContentType(.oneTimeCode).keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Access") } footer: {
                    Text(host == nil ? "Use the token configured on your monitor." : "Leave blank to keep the saved token.")
                }
                if let problem {
                    Section { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
                }
            }
            .navigationTitle(host == nil ? "Add server" : "Edit server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try fleet.save(id: host?.id, name: name, address: address, token: token)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct RangerSettings: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("ranger.appearance") private var appearance = "System"
    @State private var icon = UIApplication.shared.alternateIconName ?? "Default"
    @State private var diagnostics: SharedFile?
    @State private var failure: String?
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined

    private struct SharedFile: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        Form {
            Section("Appearance") {
                Picker(selection: $appearance) {
                    Text("System").tag("System")
                    Text("Light").tag("Light")
                    Text("Dark").tag("Dark")
                } label: { Label("Theme", systemImage: "circle.lefthalf.filled") }
                Picker(selection: Binding(get: { icon }, set: changeIcon)) {
                    Text("Forest").tag("Default")
                    Text("Ember").tag("Ember")
                } label: { Label("App icon", systemImage: "app") }
                .disabled(!UIApplication.shared.supportsAlternateIcons)
            }
            Section {
                Button {
                    Task {
                        if notificationStatus == .denied, let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            await UIApplication.shared.open(url)
                        } else {
                            await fleet.requestNotifications()
                            await loadNotifications()
                        }
                    }
                } label: {
                    HStack {
                        Label("Alert notifications", systemImage: "bell.badge")
                        Spacer()
                        Text(notificationLabel).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .disabled(notificationStatus == .authorized || notificationStatus == .provisional || notificationStatus == .ephemeral)
            } header: { Text("Monitoring") } footer: {
                Text("Ranger checks for alerts when it receives server readings.")
            }
            Section("Support") {
                Button {
                    do { diagnostics = SharedFile(url: try fleet.diagnostics()) }
                    catch { failure = error.localizedDescription }
                } label: {
                    Label("Share diagnostics", systemImage: "square.and.arrow.up")
                }
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")
            }
        }
        .navigationTitle("Settings")
        .task(id: scenePhase) { if scenePhase == .active { await loadNotifications() } }
        .sheet(item: $diagnostics) { file in
            ActivitySheet(url: file.url)
        }
        .alert("Settings", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var notificationLabel: String {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral: "Enabled"
        case .denied: "Open Settings"
        default: "Enable"
        }
    }

    private func loadNotifications() async {
        notificationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func changeIcon(_ value: String) {
        Task {
            do {
                try await UIApplication.shared.setAlternateIconName(value == "Default" ? nil : value)
                icon = UIApplication.shared.alternateIconName ?? "Default"
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
