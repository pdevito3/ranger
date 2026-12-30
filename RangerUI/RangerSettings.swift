import SwiftUI
import UserNotifications

struct HostEditor: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dismiss) private var dismiss
    let host: Host?
    @State private var isSSH: Bool
    @State private var name: String
    @State private var hostname: String
    @State private var port: String
    @State private var username: String
    @State private var password = ""
    @State private var replaceKey = false
    @State private var discovery: Task<Void, Never>?
    @State private var candidate: ServerIdentity?

    private struct ServerIdentity {
        let url: URL
        let fingerprint: String
    }
    @State private var controlsEnabled: Bool
    @State private var monitorURL: String
    @State private var token = ""
    @State private var problem: String?

    init(host: Host?) {
        self.host = host
        _isSSH = State(initialValue: host?.isSSH ?? true)
        _name = State(initialValue: host?.name ?? "")
        _hostname = State(initialValue: host?.url.host(percentEncoded: false) ?? "")
        _port = State(initialValue: host?.url.port.map(String.init) ?? "")
        _username = State(initialValue: host?.url.user(percentEncoded: false) ?? "")
        _controlsEnabled = State(initialValue: host?.sshControlsEnabled == true)
        _monitorURL = State(initialValue: host?.url.absoluteString ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if host == nil {
                    Picker("Connection", selection: $isSSH) {
                        Text("SSH").tag(true)
                        Text("Collector").tag(false)
                    }.pickerStyle(.segmented)
                }
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    if isSSH {
                        TextField("Hostname", text: $hostname)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        LabeledContent("Port") {
                            TextField("22", text: $port)
                                .accessibilityIdentifier("sshPort")
                                .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                        }
                    } else {
                        TextField("Monitor URL", text: $monitorURL)
                            .keyboardType(.URL).textContentType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                } header: { Text("Server") } footer: {
                    if !isSSH { Text("Enter the full address of your Ranger monitor, including the port if needed.") }
                }
                if isSSH {
                    Section {
                        TextField("Username", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                    } header: { Text("SSH login") } footer: {
                        Text(host == nil ? "Ranger saves the password in this device’s Keychain." : "Leave the password blank to keep it when the SSH connection details stay the same.")
                    }
                    if host?.isSSH == true {
                        Section {
                            Toggle("Replace trusted host key", isOn: $replaceKey)
                        } footer: {
                            if replaceKey {
                                Text("Re-enter your password. Before saving, compare the new fingerprint with your server console.")
                            }
                        }
                    }
                    Section {
                        Toggle("Allow container actions", isOn: $controlsEnabled)
                    } footer: {
                        Text("Allow this device to start, stop and restart Docker containers, to update and take down Compose projects, and to delete unused Docker data. File access follows the SSH account’s permissions.")
                    }
                } else {
                    Section {
                        SecureField("Access token", text: $token)
                            .textContentType(.oneTimeCode).keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    } header: { Text("Access") } footer: {
                        Text(host == nil ? "Use the token configured on your monitor." : "Leave blank to keep the saved token.")
                    }
                }
            }
            .disabled(discovery != nil)
            .navigationTitle(host == nil ? "Add server" : "Edit server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { discovery?.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(discovery == nil ? "Save" : "Checking…") { save() }
                        .disabled(discovery != nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onDisappear { discovery?.cancel() }
            .alert("Verify server identity", isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
                   presenting: candidate) { identity in
                Button("Trust and save") { save(confirmed: identity) }
                Button("Cancel", role: .cancel) {}
            } message: { identity in
                Text("Compare the fingerprint for \(identity.url.host ?? hostname):\(String(identity.url.port ?? 22)) with the one on your server before trusting it.\n\n\(identity.fingerprint)")
            }
            .alert("Couldn’t save server", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(problem ?? "") }
        }
    }

    private func save(confirmed: ServerIdentity? = nil) {
        do {
            if isSSH {
                guard let portNumber = Int(port.isEmpty ? "22" : port), (1...65535).contains(portNumber) else {
                    throw RangerError("Enter a port between 1 and 65535.")
                }
                let url = try Host.sshURL(address: hostname, username: username, port: portNumber)
                let sameServer = host?.isSSH == true && host?.url.host == url.host && (host?.url.port ?? 22) == portNumber
                if password.isEmpty && (replaceKey || !sameServer || host?.url != url) {
                    throw RangerError("Enter the password for this SSH account.")
                }
                let savedPin = sameServer && !replaceKey ? host?.fingerprint : nil
                guard let fingerprint = savedPin ?? (confirmed?.url == url ? confirmed?.fingerprint : nil) else {
                    discovery = Task { @MainActor in
                        defer { discovery = nil }
                        do {
                            let pin = try await SSHConnection.discoverFingerprint(url: url)
                            try Task.checkCancellation()
                            candidate = ServerIdentity(url: url, fingerprint: pin)
                        } catch {
                            if !Task.isCancelled { problem = error.localizedDescription }
                        }
                    }
                    return
                }
                try fleet.saveSSH(id: host?.id, name: name, address: hostname, username: username, port: portNumber,
                                  password: password, fingerprint: fingerprint, controlsEnabled: controlsEnabled)
            } else {
                try fleet.save(id: host?.id, name: name, address: monitorURL, token: token)
            }
            dismiss()
        } catch { problem = error.localizedDescription }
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
                        Text(notificationLabel).font(.subheadline).foregroundStyle(Color.secondary)
                    }
                }
                .disabled(notificationStatus == .authorized || notificationStatus == .provisional || notificationStatus == .ephemeral)
            } header: { Text("Monitoring") } footer: {
                Text("Ranger checks for alerts when it receives server readings.")
            }
            if !fleet.hosts.isEmpty {
                Section {
                    ForEach(fleet.hosts) { ServerAlertsRow(host: $0) }
                } header: { Text("Alerts while Ranger is closed") } footer: {
                    Text("A server with the Ranger alert sender tells this iPhone about problems at any time.")
                }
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

struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
