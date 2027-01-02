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
