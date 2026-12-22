import SwiftUI

struct HostDetails: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dismiss) private var dismiss
    let hostID: UUID
    @State private var editing = false
    @State private var browsingFiles = false
    @State private var showingTerminal = false
    @State private var deleting = false
    
    var body: some View {
        Group {
            if let host = fleet.hosts.first(where: { $0.id == hostID }) {
                ScrollView {
                    VStack(spacing: 12) {
                        ServerCard(host: host)
                        notices(host)
                        if let snapshot = fleet.snapshots[host.id] {
                            HistoryPanel(snapshot: snapshot, maximumGap: host.isSSH ? LocalHistory.maximumGap : snapshot.sample.freshnessWindow)
                            ContainerPanel(host: host, snapshot: snapshot, reachable: fleet.errors[host.id] == nil && !snapshot.sample.isStale)
                        }
                        destinations(host)
                        VStack(spacing: 4) {
                            if let osName = fleet.snapshots[host.id]?.system?.osName { Text(osName) }
                            Text(host.url.host ?? host.url.absoluteString).monospaced().textSelection(.enabled)
                        }
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                .background(Color.page)
                .navigationTitle(host.name)
                .navigationBarTitleDisplayMode(.inline)
                .refreshable { await fleet.refresh(host) }
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { Task { await fleet.refresh(host) } } label: {
                            if fleet.refreshing.contains(host.id) { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                        .disabled(fleet.refreshing.contains(host.id))
                        .accessibilityLabel("Refresh server")
                        Menu {
                            Button("Edit server", systemImage: "pencil") { editing = true }
                            Button("Remove server", systemImage: "trash", role: .destructive) { deleting = true }
                        } label: {
                            Label("Server options", systemImage: "ellipsis.circle")
                        }
                    }
                }
                .sheet(isPresented: $editing) { HostEditor(host: host) }
                .sheet(isPresented: $browsingFiles) { SFTPBrowser(host: host) }
                .sheet(isPresented: $showingTerminal) {
                    if host.isSSH { SSHShellPanel(host: host) }
                    else { TerminalPanel(host: host) }
                }
                .confirmationDialog("Remove \(host.name) from this device?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Remove server", role: .destructive) {
                        fleet.remove(host)
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func notices(_ host: Host) -> some View {
        if let failure = fleet.errors[host.id] {
            NoticePanel(title: "Offline", icon: "wifi.exclamationmark", severity: .critical, details: [failure])
        }
        if let warning = fleet.historyWarnings[host.id] {
            NoticePanel(title: "History", icon: "externaldrive.badge.exclamationmark", severity: .elevated, details: [warning])
        }
        if let snapshot = fleet.snapshots[host.id] {
            if snapshot.sample.isStale, fleet.errors[host.id] == nil {
                NoticePanel(title: "Stale readings", icon: "clock.badge.exclamationmark", severity: .elevated,
                            details: ["Refresh to check the server."])
            }
            if !snapshot.alerts.isEmpty {
                NoticePanel(title: "Alerts", icon: "bell.badge.fill", severity: .elevated, details: snapshot.alerts)
            }
        }
    }

    private func destinations(_ host: Host) -> some View {
        VStack(spacing: 0) {
            if host.isSSH {
                Button { browsingFiles = true } label: {
                    DestinationRow(title: "Browse files", icon: "folder.fill", color: .cyan)
                }
                .accessibilityIdentifier("browse-files")
                Divider().padding(.leading, 60)
            }
            Button { showingTerminal = true } label: {
                DestinationRow(title: "Open terminal", icon: "apple.terminal.fill", color: .indigo)
            }
            .accessibilityIdentifier("open-terminal")
        }
        .buttonStyle(CardButtonStyle())
        .cardSurface(tint: (fleet.snapshots[host.id]?.system).tint)
    }
}

private struct DestinationRow: View {
    let title: String
    let icon: String
    let color: Color
    var detail: String?
    @ScaledMetric private var size: CGFloat = 32

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: size * 0.45)).foregroundStyle(color)
                .frame(width: size, height: size)
                .background(color.opacity(0.18), in: Circle())
            Text(title).font(.callout)
            Spacer(minLength: 8)
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

private struct ContainerPanel: View {
    @EnvironmentObject var fleet: FleetStore
    let host: Host
    let snapshot: Snapshot
    let reachable: Bool
    @State private var pending: ContainerRequest?
    @State private var executing = false
    @State private var failure: String?

    private struct ContainerRequest: Identifiable {
        let action: ContainerAction
        let container: ManagedContainer
        var id: String { action.rawValue + container.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Containers", systemImage: "shippingbox").font(.headline)
            if let error = snapshot.containersError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            } else if snapshot.containers.isEmpty {
                Text("No containers reported.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(snapshot.containers, id: \.id) { container in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(container.name).font(.subheadline.bold())
                        Text(container.image).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text(container.status ?? container.state.capitalized)
                            .font(.caption)
                            .foregroundStyle(container.alert == nil ? Color.secondary : .orange)
                    }
                    Spacer()
                    if snapshot.controlsEnabled == true {
                        Menu {
                            ForEach(container.actions, id: \.self) { actionButton($0, container) }
                        } label: { Label("Actions for \(container.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly).padding(6) }
                        .disabled(executing || !reachable || snapshot.containersError != nil)
                    }
                }
            }
        }
        .padding(16).panel()
        .alert(item: $pending) { request in
            Alert(title: Text("\(request.action.rawValue.capitalized) \(request.container.name)?"),
                  message: Text("This changes the container on \(host.name)."),
                  primaryButton: .default(Text(request.action.rawValue.capitalized)) {
                      executing = true
                      Task {
                          defer { executing = false }
                          do { try await fleet.command(request.action, container: request.container, host: host) }
                          catch { failure = error.localizedDescription }
                      }
                  }, secondaryButton: .cancel())
        }
        .alert("Container action failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func actionButton(_ action: ContainerAction, _ container: ManagedContainer) -> some View {
        Button(action.rawValue.capitalized) { pending = ContainerRequest(action: action, container: container) }
    }
}
