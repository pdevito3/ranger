import SwiftUI

struct ServerContainersPage: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dynamicTypeSize) private var typeSize
    let hostID: UUID
    @State private var filter = ContainerFilter.all
    @State private var query = ""

    var body: some View {
        let host = fleet.hosts.first { $0.id == hostID }
        ScrollView {
            if let host {
                VStack(spacing: 10) {
                    ConnectionNotice(host: host)
                    if let containers = fleet.snapshots[hostID]?.inventory {
                        summary(containers)
                        filters(containers)
                        inventory(ContainerInventory(containers).matching(filter, query: query), of: containers)
                    } else {
                        ContentUnavailableView("Containers unavailable", systemImage: "shippingbox",
                                               description: Text(fleet.snapshots[hostID]?.containersError ?? "Waiting for the first reading."))
                            .padding(.top, 60)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            } else {
                ContentUnavailableView("Server removed", systemImage: "server.rack").padding(.top, 60)
            }
        }
        .background(Color.page)
        .navigationTitle(host?.name ?? "Containers")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Name, image, or project")
        .refreshable { if let host { await fleet.refresh(host) } }
    }

    private func summary(_ containers: [ManagedContainer]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: typeSize > .xLarge ? 2 : 4), spacing: 8) {
            StatTile(title: "Running", icon: "play.fill", color: Severity.normal.color, value: containers.count(.running).formatted())
            StatTile(title: "Stopped", icon: "stop.fill", color: Severity.elevated.color, value: containers.count(.stopped).formatted())
            StatTile(title: "CPU", icon: "cpu", color: .action, value: containers.totalCPUPercent.map(ReadingText.usage))
            StatTile(title: "Memory", icon: "memorychip", color: .purple, value: containers.totalMemoryBytes.map(ReadingText.size))
        }
    }

    private func filters(_ containers: [ManagedContainer]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(ContainerFilter.allCases, id: \.self) { item in
                    SelectionPill(title: item.rawValue, count: containers.count(item), isSelected: item == filter) { filter = item }
                        .accessibilityIdentifier("filter-" + item.rawValue)
                }
            }
        }
        .scrollIndicators(.hidden).scrollClipDisabled()
        .padding(.top, 4)
    }

    @ViewBuilder
    private func inventory(_ shown: ContainerInventory, of containers: [ManagedContainer]) -> some View {
        let includesProjectData = containers.contains { $0.ports != nil }
        if shown.isEmpty {
            Text(containers.isEmpty ? "This server has no containers." : "No containers match.")
                .font(.subheadline).foregroundStyle(.secondary).padding(.top, 40)
        }
        LazyVStack(spacing: 10) {
            if !shown.standalone.isEmpty {
                InventorySectionHeader(title: includesProjectData ? "Standalone" : "Containers", icon: "shippingbox", count: shown.standalone.count)
                ForEach(shown.standalone) { ContainerLink(hostID: hostID, container: $0) }
            }
            if !shown.projects.isEmpty {
                InventorySectionHeader(title: "Compose Projects", icon: "square.3.layers.3d", count: shown.projects.count)
                ForEach(shown.projects) { ProjectLink(hostID: hostID, project: $0) }
            }
        }
    }
}

struct StatTile: View {
    let title: String
    let icon: String
    let color: Color
    let value: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: icon).foregroundStyle(color).imageScale(.small)
                Text(title).foregroundStyle(.secondary)
            }
            .scaledFont(12, relativeTo: .caption)
            Text(value ?? ReadingText.missing)
                .scaledFont(20, .semibold, relativeTo: .title3)
                .foregroundStyle(value == nil ? .secondary : .primary)
                .minimumScaleFactor(0.6)
        }
        .lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 11)
        .frame(maxHeight: .infinity, alignment: .top)
        .panel(radius: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "Unavailable")
        .accessibilityIdentifier("stat-" + title)
    }
}

private struct ProjectLink: View {
    let hostID: UUID
    let project: ComposeProject
    @ScaledMetric private var size: CGFloat = 32

    var body: some View {
        NavigationLink {
            ComposeProjectPage(hostID: hostID, projectName: project.name)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.system(size: size * 0.45)).foregroundStyle(.tint)
                    .frame(width: size, height: size)
                    .background(Color.action.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text(project.name).font(.callout.weight(.semibold))
                        Text("\(project.runningCount)/\(project.containers.count)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(project.severity.color)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(project.severity.color.opacity(0.18), in: Capsule())
                            .accessibilityLabel("\(project.runningCount) of \(project.containers.count) running")
                    }
                    HStack(spacing: 4) {
                        ForEach(project.containers.prefix(12)) { container in
                            Circle().fill(container.severity.color).frame(width: 6, height: 6)
                        }
                    }
                    .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.horizontal, 18).padding(.vertical, 17)
            .panel()
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityIdentifier("project-" + project.name)
    }
}
