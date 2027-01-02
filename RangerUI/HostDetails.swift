import SwiftUI

struct HostDetails: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dismiss) private var dismiss
    let hostID: UUID
    @State private var editing = false
    @State private var browsingFiles = false
    @State private var showingTerminal = false
    @State private var deleting = false
    @State private var timeline = TimelineReader()
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric private var iconSize: CGFloat = 32

    private struct TimelineSource: Equatable {
        let host: Host
        let sender: String?
        let canRead: Bool
        let retries: Int
    }

    private func timelineSource(_ host: Host) -> TimelineSource {
        let sender = fleet.snapshots[host.id]?.inventory?.runningAlertSender?.id
        return TimelineSource(host: host, sender: sender, canRead: sender != nil && fleet.errors[host.id] == nil && scenePhase != .background,
                              retries: timeline.retries)
    }

    var body: some View {
        Group {
            if let host = fleet.hosts.first(where: { $0.id == hostID }) {
                ScrollView {
                    VStack(spacing: 12) {
                        ServerCard(host: host)
                        notices(host)
                        if let snapshot = fleet.snapshots[host.id] {
                            LoadPanel(hostID: host.id, snapshot: snapshot, timeline: timeline, currentOpacity: fleet.health(of: host).readingOpacity)
                            HistoryPanel(snapshot: snapshot, week: timeline.saved[.week], maximumGap: host.isSSH ? LocalHistory.maximumGap : snapshot.sample.freshnessWindow,
                                         live: host.isSSH ? fleet.liveReadings[host.id]?.readings ?? [] : nil,
                                         isOffline: fleet.errors[host.id] != nil)
                        }
                        destinations(host)
                        VStack(spacing: 4) {
                            if let osName = fleet.snapshots[host.id]?.system?.osName { Text(osName) }
                            Text(host.url.host ?? host.url.absoluteString).monospaced().textSelection(.enabled)
                        }
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.vertical, 8)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                .background(Color.page)
                .navigationTitle(host.name)
                .navigationBarTitleDisplayMode(.inline)
                .pullToRefresh { await fleet.refresh(host) }
                .task(id: timelineSource(host)) {
                    let source = timelineSource(host)
                    await timeline.follow(host, canRead: source.canRead)
                }
                .onChange(of: editing || fleet.refreshing.contains(host.id)) { _, isBusy in if !isBusy { timeline.retryAfterFailure() } }
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { Task { await fleet.refresh(host) } } label: {
                            if fleet.refreshing.contains(host.id) { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                        .disabled(fleet.refreshing.contains(host.id))
                        .accessibilityLabel("Refresh server")
                        ServerMenu(editing: $editing, deleting: $deleting)
                    }
                }
                .sheet(isPresented: $editing) { HostEditor(host: host) }
                .sheet(isPresented: $browsingFiles) { SFTPBrowser(host: host) }
                .sheet(isPresented: host.isSSH ? .constant(false) : $showingTerminal) { TerminalPanel(host: host) }
                .fullScreenCover(isPresented: host.isSSH ? $showingTerminal : .constant(false)) { TerminalPage(host: host) }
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
        if let containers = fleet.snapshots[host.id]?.containersNearMemoryLimit, !containers.isEmpty {
            MemoryLimitNotice(containers: containers)
        }
    }

    private func destinations(_ host: Host) -> some View {
        VStack(spacing: 0) {
            NavigationLink { ServerContainersPage(hostID: host.id) } label: {
                DestinationRow(title: "Containers", icon: "shippingbox.fill", color: .action,
                               detail: fleet.snapshots[host.id]?.inventory.map { "\($0.count(.running)) running" })
            }
            .accessibilityIdentifier("open-containers")
            Divider().padding(.leading, 26 + iconSize)
            if host.isSSH {
                Button { browsingFiles = true } label: {
                    DestinationRow(title: "Browse files", icon: "folder.fill", color: .cyan)
                }
                .accessibilityIdentifier("browse-files")
                Divider().padding(.leading, 26 + iconSize)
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

/// A separate view, because each reading updates the page, and an update of an open menu replaces its items and loses a tap.
private struct ServerMenu: View {
    @Binding var editing: Bool
    @Binding var deleting: Bool

    var body: some View {
        Menu {
            Button("Edit server", systemImage: "pencil") { editing = true }
            Button("Remove server", systemImage: "trash", role: .destructive) { deleting = true }
        } label: {
            Label("Server options", systemImage: "ellipsis.circle")
        }
    }
}

struct DestinationRow: View {
    let title: String
    let icon: String
    let color: Color
    var detail: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var size: CGFloat = 32

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: size * 0.45)).foregroundStyle(color)
                .frame(width: size, height: size)
                .background(color.opacity(0.18), in: Circle())
                .accessibilityHidden(true)
            layout {
                Text(title).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}
