import SwiftUI

struct ContainerPage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID
    let containerID: String
    @State private var confirming: ContainerRequest?

    var body: some View {
        let host = fleet.hosts.first { $0.id == hostID }
        let snapshot = fleet.snapshots[hostID]
        let container = snapshot?.inventory?.first { $0.id == containerID }
        ScrollView {
            VStack(spacing: 14) {
                if let host { ConnectionNotice(host: host) }
                if let host, let snapshot, let container {
                    header(container)
                    if container.isNearMemoryLimit { MemoryLimitNotice(containers: [container]) }
                    ContainerActions(container: container, host: host, snapshot: snapshot, confirming: $confirming)
                    StatTiles(columns: 2) {
                        StatTile(title: "CPU", icon: "cpu", color: .action, use: snapshot.system?.use(of: .cpu, by: container))
                        StatTile(title: "Memory", icon: "memorychip", color: .purple, use: snapshot.system?.use(of: .memory, by: container))
                    }
                    details(container, host: host)
                    LogsLink(title: container.name, containers: [container], host: host)
                } else if host == nil {
                    ContentUnavailableView("Server removed", systemImage: "server.rack").padding(.top, 60)
                } else {
                    ContentUnavailableView("Container unavailable", systemImage: "shippingbox",
                                           description: Text(snapshot?.containersError ?? "Docker no longer lists this container."))
                        .padding(.top, 60)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(Color.page)
        .navigationTitle(container?.name ?? "Container")
        .navigationBarTitleDisplayMode(.inline)
        .pullToRefresh { if let host { await fleet.refresh(host) } }
        .confirms($confirming)
    }

    private func header(_ container: ManagedContainer) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(color: container.severity.color).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(container.name).font(.title3.weight(.semibold))
                    if let health = container.health { HealthMark(health: health).font(.subheadline) }
                }
                Text(container.image).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                ContainerStatus(container: container).font(.footnote).accessibilityIdentifier("container-status")
            }
        }
        .padding(18)
        .panel()
    }

    private func details(_ container: ManagedContainer, host: Host) -> some View {
        VStack(spacing: 0) {
            DetailRow("State", container.state.capitalized)
            DetailRow("Health", container.health?.rawValue.capitalized
                      ?? (container.isRunning && container.status != nil ? "No health check" : ReadingText.missing))
            if let ports = container.ports, !ports.isEmpty {
                DetailRow("Ports") { PortChips(ports: ports) }
            } else {
                DetailRow("Ports", container.ports == nil ? ReadingText.missing : "None published")
            }
            if let project = container.project { DetailRow("Project", project) }
            if let service = container.service { DetailRow("Service", service) }
            DetailRow("Server", host.name)
            DetailRow("Image", container.image)
            DetailRow("ID", String(container.id.prefix(12)), isLast: true)
        }
        .panel()
    }
}

struct DetailRow<Value: View>: View {
    let title: String
    let isLast: Bool
    let value: Value

    init(_ title: String, isLast: Bool = false, @ViewBuilder value: () -> Value) {
        self.title = title
        self.isLast = isLast
        self.value = value()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { Text(title); Spacer(minLength: 0); value }
            VStack(alignment: .leading, spacing: 4) { Text(title); value }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .overlay(alignment: .bottom) { if !isLast { Divider().padding(.leading, 18) } }
        .accessibilityElement(children: .combine)
    }
}

extension DetailRow where Value == Text {
    init(_ title: String, _ text: String, isLast: Bool = false) {
        self.init(title, isLast: isLast) { Text(text).foregroundStyle(.secondary) }
    }
}
