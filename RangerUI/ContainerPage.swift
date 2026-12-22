import SwiftUI

struct ContainerPage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID
    let containerID: String
    @State private var pending: ContainerAction?
    @State private var executing = false
    @State private var failure: String?

    var body: some View {
        let host = fleet.hosts.first { $0.id == hostID }
        let snapshot = fleet.snapshots[hostID]
        let container = snapshot?.inventory?.first { $0.id == containerID }
        ScrollView {
            VStack(spacing: 14) {
                if let host { ConnectionNotice(host: host) }
                if let host, let snapshot, let container {
                    header(container)
                    actions(container, host: host, snapshot: snapshot)
                    HStack(spacing: 8) {
                        StatTile(title: "CPU", icon: "cpu", color: .action, value: container.cpuPercent.map(ReadingText.usage))
                        StatTile(title: "Memory", icon: "memorychip", color: .purple, value: container.memoryBytes.map(ReadingText.size))
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    details(container, host: host)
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
        .refreshable { if let host { await fleet.refresh(host) } }
        .alert(item: $pending) { action in
            Alert(title: Text("\(action.title) \(container?.name ?? "container")?"),
                  message: Text("This changes the container on \(host?.name ?? "the server")."),
                  primaryButton: .default(Text(action.title)) {
                      if let host, let container { perform(action, on: container, host: host) }
                  }, secondaryButton: .cancel())
        }
        .alert("Container action failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func perform(_ action: ContainerAction, on container: ManagedContainer, host: Host) {
        executing = true
        Task {
            defer { executing = false }
            do { try await fleet.command(action, container: container, host: host) }
            catch { failure = error.localizedDescription }
        }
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

    @ViewBuilder
    private func actions(_ container: ManagedContainer, host: Host, snapshot: Snapshot) -> some View {
        if snapshot.controlsEnabled == true {
            let isUnavailable = executing || fleet.errors[host.id] != nil || snapshot.sample.isStale
            HStack(spacing: 36) {
                ForEach(container.actions, id: \.self) { action in
                    Button { pending = action } label: { ActionLabel(action: action) }
                        .buttonStyle(CardButtonStyle())
                        .accessibilityIdentifier("action-" + action.rawValue)
                }
            }
            .opacity(isUnavailable ? 0.3 : 1)
            .overlay { if executing { ProgressView() } }
            .disabled(isUnavailable)
        } else if host.isSSH {
            Text("To start, stop, or restart containers, turn on Allow container actions in Edit server.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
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

private struct ActionLabel: View {
    let action: ContainerAction
    @ScaledMetric private var size: CGFloat = 44

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: action.icon)
                .font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(action.color)
                .frame(width: size, height: size)
                .background(action.color.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            Text(action.title).font(.caption.weight(.medium))
        }
        .frame(minWidth: 60)
        .contentShape(Rectangle())
    }
}

extension ContainerAction: Identifiable {
    var id: Self { self }
}

private extension ContainerAction {
    var title: String { rawValue.capitalized }

    var icon: String {
        switch self {
        case .start: "play.fill"
        case .stop: "stop.fill"
        case .restart: "arrow.clockwise"
        }
    }

    var color: Color {
        switch self {
        case .start: Severity.normal.color
        case .stop: Severity.elevated.color
        case .restart: .action
        }
    }
}

private struct DetailRow<Value: View>: View {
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

private extension DetailRow where Value == Text {
    init(_ title: String, _ text: String, isLast: Bool = false) {
        self.init(title, isLast: isLast) { Text(text).foregroundStyle(.secondary) }
    }
}
