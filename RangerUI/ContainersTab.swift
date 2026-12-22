import SwiftUI

struct ContainersTab: View {
    @EnvironmentObject private var fleet: FleetStore

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(fleet.hosts) { host in
                        NavigationLink {
                            ServerContainersPage(hostID: host.id)
                        } label: {
                            ContainerServerCard(host: host)
                        }
                        .buttonStyle(CardButtonStyle())
                        .accessibilityIdentifier("container-server-" + host.name)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .background(Color.page)
            .overlay {
                if fleet.hosts.isEmpty {
                    ContentUnavailableView("No servers", systemImage: "shippingbox",
                                           description: Text("Add a server in Metrics to see its containers."))
                }
            }
            .pullToRefresh { await fleet.refresh() }
            .navigationTitle("Containers")
        }
    }
}

private struct ContainerServerCard: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dynamicTypeSize) private var typeSize
    let host: Host

    var body: some View {
        let snapshot = fleet.snapshots[host.id], system = snapshot?.system
        let health = fleet.health(of: host)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        VStack(spacing: 12) {
            header(snapshot, health: health)
            Group {
                layout {
                    CountTile(title: "Running", icon: "play.fill", color: Severity.normal.color, count: snapshot?.inventory?.count(.running))
                    CountTile(title: "Stopped", icon: "stop.fill", color: Severity.elevated.color, count: snapshot?.inventory?.count(.stopped))
                    CountTile(title: "Total", icon: "shippingbox.fill", color: .action, count: snapshot?.inventory?.count)
                }
                layout {
                    fact("cpu", system?.cores.map(ReadingText.cores), name: "Processor")
                    fact("memorychip", system?.memoryBytes.map(ReadingText.size), name: "Memory")
                    fact("square.3.layers.3d", system?.imageCount?.formatted(), name: "Images")
                }
            }
            .opacity(health.isCurrent || health == .unknown ? 1 : 0.5)
        }
        .padding(12)
        .cardSurface(tint: system.tint, strength: 0.3)
    }

    private func header(_ snapshot: Snapshot?, health: WidgetHostSummary.Health) -> some View {
        let version = HStack(spacing: 5) {
            Image(systemName: "shippingbox.fill").foregroundStyle(.tint).accessibilityHidden(true)
            Text(snapshot?.system?.dockerVersion ?? ReadingText.missing).foregroundStyle(.secondary)
                .accessibilityLabel("Docker version " + (snapshot?.system?.dockerVersion ?? "unavailable"))
        }
        .scaledFont(12.5, relativeTo: .caption).lineLimit(1)
        return HStack(spacing: 10) {
            ServerIcon(tint: (snapshot?.system).tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(host.name).scaledFont(16, .semibold, relativeTo: .headline).lineLimit(2)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    HealthDot(color: health.severity?.color ?? .secondary)
                    Text("\(Text(health.label(alertCount: snapshot?.alerts.count ?? 0)).foregroundStyle(health.severity?.color ?? .secondary)) · \(snapshot?.containersError == nil ? "Docker" : "Docker unavailable")")
                        .scaledFont(12.5, relativeTo: .caption).foregroundStyle(.secondary)
                }
                if typeSize.isAccessibilitySize { version }
            }
            Spacer(minLength: 4)
            if !typeSize.isAccessibilitySize { version }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
    }

    private func fact(_ icon: String, _ value: String?, name: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(.secondary)
            Text(value ?? ReadingText.missing).foregroundStyle(value == nil ? .secondary : .primary)
        }
        .scaledFont(12, .medium, relativeTo: .caption).lineLimit(1)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) \(value ?? "unavailable")")
    }
}

private struct CountTile: View {
    let title: String
    let icon: String
    let color: Color
    let count: Int?

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: icon).foregroundStyle(color).imageScale(.small)
                Text(title).foregroundStyle(.secondary)
            }
            .scaledFont(12.5, relativeTo: .caption)
            Text(count?.formatted() ?? ReadingText.missing)
                .scaledFont(21, .semibold, relativeTo: .title3)
                .foregroundStyle(count == nil ? .secondary : color)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity).padding(.vertical, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(count?.formatted() ?? "Unavailable")
    }
}
