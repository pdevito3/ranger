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
        ConnectionNotice(host: host)
        if let warning = fleet.historyWarnings[host.id] {
            NoticePanel(title: "History", icon: "externaldrive.badge.exclamationmark", severity: .elevated, details: [warning])
        }
        if let alerts = fleet.snapshots[host.id]?.alerts, !alerts.isEmpty {
            NoticePanel(title: "Alerts", icon: "bell.badge.fill", severity: .elevated, details: alerts)
        }
    }

    private func destinations(_ host: Host) -> some View {
        VStack(spacing: 0) {
            NavigationLink { ServerContainersPage(hostID: host.id) } label: {
                DestinationRow(title: "Containers", icon: "shippingbox.fill", color: .action,
                               detail: fleet.snapshots[host.id]?.inventory.map { "\($0.count(.running)) running" })
            }
            .accessibilityIdentifier("open-containers")
            Divider().padding(.leading, 58)
            if host.isSSH {
                Button { browsingFiles = true } label: {
                    DestinationRow(title: "Browse files", icon: "folder.fill", color: .cyan)
                }
                .accessibilityIdentifier("browse-files")
                Divider().padding(.leading, 58)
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
