import SwiftUI

struct ServerContainersPage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID

    var body: some View {
        if let host = fleet.hosts.first(where: { $0.id == hostID }) {
            HostDocker(host: host).id(host.credentialKey)
        } else {
            ContentUnavailableView("Server removed", systemImage: "server.rack")
        }
    }
}

private enum DockerSection: String, CaseIterable {
    case containers = "Containers", images = "Images", volumes = "Volumes", networks = "Networks", system = "System"

    var icon: String {
        switch self {
        case .containers: "shippingbox.fill"
        case .images: "square.3.layers.3d"
        case .volumes: "externaldrive.fill"
        case .networks: "network"
        case .system: "gauge.with.dots.needle.50percent"
        }
    }

    var searchPrompt: String {
        switch self {
        case .containers: "Name, image, or project"
        case .images: "Repository, tag, or ID"
        case .volumes: "Name or driver"
        case .networks: "Name, driver, or subnet"
        case .system: "Filter events"
        }
    }
}

private struct HostDocker: View {
    @EnvironmentObject private var fleet: FleetStore
    let host: Host
    @State private var section = DockerSection.containers
    @State private var query = ""
    @State private var images = Loading<[DockerImage]>.loading(last: nil)
    @State private var volumes = Loading<[DockerVolume]>.loading(last: nil)
    @State private var networks = Loading<[DockerNetwork]>.loading(last: nil)
    @State private var system = Loading<DockerSystem>.loading(last: nil)

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                if host.isSSH { sectionPills }
                switch section {
                case .containers: ContainersSection(host: host, query: query)
                case .images: ImagesSection(state: images, query: query)
                case .volumes: VolumesSection(state: volumes, query: query)
                case .networks: NetworksSection(state: networks, query: query)
                case .system: SystemSection(host: host, state: system, query: query)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(Color.page)
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: section.searchPrompt)
        .pullToRefresh {
            if section == .containers { await fleet.refresh(host) } else { await load() }
        }
        .task(id: section) { await load() }
        .onChange(of: fleet.running.cleanup(on: host.id) == nil) { _, hasEnded in
            if hasEnded, section == .system { Task { await load() } }
        }
    }

    private func load() async {
        switch section {
        case .containers: break
        case .images: await $images.load { try await SSHMonitor.images(on: host) }
        case .volumes: await $volumes.load { try await SSHMonitor.volumes(on: host) }
        case .networks: await $networks.load { try await SSHMonitor.networks(on: host) }
        case .system: await $system.load { try await SSHMonitor.system(on: host) }
        }
    }

    private var sectionPills: some View {
        PillRow(selection: section) {
            ForEach(DockerSection.allCases, id: \.self) { item in
                SectionPill(section: item, isSelected: item == section) { section = item }
            }
        }
        .scrollClipDisabled()
        .padding(.bottom, 4)
    }
}

private struct SectionPill: View {
    let section: DockerSection
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 7) {
                Image(systemName: section.icon).imageScale(.small).accessibilityHidden(true)
                Text(section.rawValue)
            }
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .foregroundStyle(isSelected ? Color.white : .primary)
            .background(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.panel), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("section-" + section.rawValue)
    }
}

private struct ContainersSection: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dynamicTypeSize) private var typeSize
    let host: Host
    let query: String
    @State private var filter = ContainerFilter.all

    var body: some View {
        ConnectionNotice(host: host)
        if let containers = fleet.snapshots[host.id]?.inventory {
            summary(containers, loads: fleet.snapshots[host.id]?.loads ?? [])
            filters(containers)
            inventory(ContainerInventory(containers).matching(filter, query: query), of: containers)
        } else {
            ContentUnavailableView("Containers unavailable", systemImage: "shippingbox",
                                   description: Text(fleet.snapshots[host.id]?.containersError ?? "Waiting for the first reading."))
                .padding(.top, 60)
        }
    }

    private func summary(_ containers: [ManagedContainer], loads: [ServerLoad]) -> some View {
        func total(_ resource: LoadResource) -> ResourceUse? { loads.first { $0.resource == resource }?.containers }
        return StatTiles(columns: typeSize > .xLarge ? 2 : 4) {
            StatTile(title: "Running", icon: "play.fill", color: Severity.normal.color, value: containers.count(.running).formatted())
            StatTile(title: "Stopped", icon: "stop.fill", color: Severity.elevated.color, value: containers.count(.stopped).formatted())
            StatTile(title: "CPU", icon: "cpu", color: .action, use: total(.cpu))
            StatTile(title: "Memory", icon: "memorychip", color: .purple, use: total(.memory))
        }
    }

    private func filters(_ containers: [ManagedContainer]) -> some View {
        PillRow(selection: filter) {
            ForEach(ContainerFilter.allCases, id: \.self) { item in
                SelectionPill(title: item.rawValue, count: containers.count(item), isSelected: item == filter) { filter = item }
                    .accessibilityIdentifier("filter-" + item.rawValue)
            }
        }
        .scrollClipDisabled()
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
                ForEach(shown.standalone) { ContainerLink(hostID: host.id, container: $0) }
            }
            if !shown.projects.isEmpty {
                InventorySectionHeader(title: "Compose Projects", icon: "square.3.layers.3d", count: shown.projects.count)
                ForEach(shown.projects) { ProjectLink(hostID: host.id, project: $0) }
            }
        }
    }
}

struct StatTiles<Tiles: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let columns: Int
    @ViewBuilder let tiles: Tiles

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: typeSize.isAccessibilitySize ? 1 : columns), spacing: 8) { tiles }
    }
}

struct StatTile: View {
    let title: String
    let icon: String
    let color: Color
    let value: String?
    var detail: String?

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
            if let detail {
                Text(detail).scaledFont(12, relativeTo: .caption).foregroundStyle(.secondary).minimumScaleFactor(0.8)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 11)
        .frame(maxHeight: .infinity, alignment: .top)
        .panel(radius: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([value ?? "Unavailable", detail].compactMap(\.self).joined(separator: ", "))
        .accessibilityIdentifier("stat-" + title)
    }
}

extension StatTile {
    init(title: String, icon: String, color: Color, use: ResourceUse?) {
        self.init(title: title, icon: icon, color: color, value: use?.shareText, detail: use?.amountText)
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
                        Text("\(project.runningCount)/\(project.serviceContainers.count)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(project.color)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(project.color.opacity(0.18), in: Capsule())
                            .accessibilityLabel("\(project.runningCount) of \(project.serviceContainers.count) running")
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
