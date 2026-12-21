import SwiftUI
import WebKit

struct TerminalPanel: View {
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var endpoint: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let endpoint {
                    TerminalBrowser(endpoint: endpoint, error: $error)
                } else {
                    Form {
                        Section {
                            TextField("https://server.example.ts.net/terminal/", text: $address)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            Button("Open terminal") {
                                guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
                                      url.scheme == "https", url.host?.isEmpty == false,
                                      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                                    error = "Enter an HTTPS address without embedded credentials."
                                    return
                                }
                                UserDefaults.standard.set(url.absoluteString, forKey: key)
                                endpoint = url
                            }
                        } header: { Text("Web terminal") } footer: {
                            Text("Enter the URL of an authenticated web terminal for " + host.name + ". Sign in with its own account.")
                        }
                    }
                }
            }
            .navigationTitle("Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if endpoint != nil {
                    ToolbarItem(placement: .primaryAction) { Button("Address") { endpoint = nil } }
                }
            }
        }
        .onAppear {
            address = UserDefaults.standard.string(forKey: key) ?? ""
            endpoint = address.isEmpty ? nil : URL(string: address)
        }
        .alert("Terminal unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private var key: String { "terminal." + host.id.uuidString }
}

private struct TerminalBrowser: UIViewRepresentable {
    let endpoint: URL
    @Binding var error: String?

    func makeCoordinator() -> Coordinator { Coordinator(error: $error) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: endpoint))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var error: String?
        init(error: Binding<String?>) { _error = error }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.request.url?.scheme == "https" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { self.error = error.localizedDescription }
        }
    }
}

struct SSHShellPanel: View {
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @State private var shell = SSHShell()
    @State private var command = ""
    @State private var concealed = false
    @State private var output = ""
    @State private var status = "Connecting…"
    @State private var ready = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading) {
                HStack {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Ctrl-C") { send("\u{3}") }
                        .disabled(!ready).accessibilityLabel("Interrupt command")
                }
                ScrollViewReader { reader in
                    ScrollView {
                        Text(output).font(.system(.footnote, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("terminalOutput")
                        Color.clear.frame(height: 1).id("end")
                    }
                    .onChange(of: output) { reader.scrollTo("end") }
                }
                HStack {
                    Button {
                        command = ""
                        concealed.toggle()
                    } label: {
                        Image(systemName: concealed ? "eye.slash" : "eye")
                    }
                    .accessibilityLabel(concealed ? "Use visible input" : "Use concealed input")
                    Group {
                        if concealed { SecureField("Concealed input", text: $command) }
                        else { TextField("Command", text: $command) }
                    }
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).onSubmit(submit)
                    Button("Send", action: submit)
                }.disabled(!ready)
                if concealed {
                    Text("Input is hidden here. The remote shell controls whether it echoes in the transcript.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
            .navigationTitle(host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task {
            let display = Task {
                var revision = -1
                while !Task.isCancelled {
                    if let (next, text, connected) = shell.display(after: revision) {
                        revision = next
                        output = text
                        ready = connected
                        if connected { status = "Connected" }
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { display.cancel(); ready = false }
            do {
                try await shell.run(host: host)
                output = shell.display(after: -1)?.1 ?? output
                status = "Disconnected"
            } catch { status = error.localizedDescription }
        }
    }

    private func submit() {
        guard ready else { return }
        let line = command
        command = ""
        send(line + "\n")
    }

    private func send(_ input: String) {
        Task {
            do { try await shell.send(input) }
            catch { status = error.localizedDescription }
        }
    }
}
