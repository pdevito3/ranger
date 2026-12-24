import SwiftUI

struct LogsLink: View {
    let title: String
    let containers: [ManagedContainer]
    let host: Host

    var body: some View {
        if host.isSSH {
            NavigationLink {
                LogsPage(hostID: host.id, title: title, containers: containers)
            } label: {
                DestinationRow(title: "Logs", icon: "text.alignleft", color: .action)
            }
            .buttonStyle(CardButtonStyle())
            .panel()
            .accessibilityIdentifier("open-logs")
        }
    }
}

struct LogsPage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID
    let title: String
    let containers: [ManagedContainer]

    var body: some View {
        Group {
            if let host = fleet.hosts.first(where: { $0.id == hostID }) {
                HostLogs(host: host, containers: containers).id(host.credentialKey)
            } else {
                ContentUnavailableView("Server removed", systemImage: "server.rack")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct HostLogs: View {
    let host: Host
    let containers: [ManagedContainer]
    @Environment(\.scenePhase) private var scenePhase
    @State private var logs = Loading<ContainerLogs>.loading(last: nil)
    @State private var reload = 0
    @State private var query = ""

    var body: some View {
        // The scroll anchor pins short content to the bottom, so the content fills the page.
        GeometryReader { page in
            ScrollView {
                VStack(spacing: 10) {
                    LoadingContent(state: logs, unavailable: "Logs unavailable", icon: "text.alignleft") { logs in
                        if !logs.failures.isEmpty {
                            NoticePanel(title: "Some logs are unavailable", icon: "exclamationmark.triangle.fill", severity: .elevated,
                                        details: logs.failures)
                        }
                        lines(logs)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .frame(minHeight: page.size.height, alignment: .top)
            }
            .defaultScrollAnchor(.bottom)
        }
        .background(Color.page)
        .overlay {
            // iOS saves an image of the screen for the app switcher, and logs can hold secrets.
            if scenePhase != .active { Color.page.ignoresSafeArea() }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter logs")
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .pullToRefresh { await load() }
        .task(id: reload) { await load() }
        .toolbar {
            Button { reload += 1 } label: {
                if logs.isLoading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
            }
            .disabled(logs.isLoading)
            .accessibilityLabel("Refresh logs")
            .accessibilityIdentifier("refresh-logs")
        }
    }

    private func load() async {
        await $logs.load {
            var logs = ContainerLogs()
            for try await frame in try SSHMonitor.logs(of: containers, after: logs, on: host) {
                logs.append(frame)
                break
            }
            return logs
        }
    }

    @ViewBuilder
    private func lines(_ logs: ContainerLogs) -> some View {
        let shown = logs.matching(query)
        if shown.isEmpty {
            Text(logs.lines.isEmpty ? "No log lines." : "No lines match.")
                .font(.subheadline).foregroundStyle(.secondary).padding(.top, 40)
        } else {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(shown) { line in
                    VStack(alignment: .leading, spacing: 1) {
                        if containers.count > 1 {
                            Text(line.container).font(.caption2.weight(.semibold)).foregroundStyle(.tint)
                        }
                        Text(line.text.isEmpty ? " " : line.text).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(14)
            .panel(radius: 18)
            Text(shown.count == logs.lines.count ? "Last \(shown.count) lines" : "\(shown.count) of \(logs.lines.count) lines")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit().accessibilityIdentifier("log-count")
        }
    }
}
