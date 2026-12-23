import SwiftUI

struct ComposeProjectPage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID
    let projectName: String
    @State private var operation = ContainerOperation.idle

    var body: some View {
        let host = fleet.hosts.first { $0.id == hostID }
        let project = fleet.snapshots[hostID]?.inventory.flatMap { containers in
            ContainerInventory(containers).projects.first { $0.name == projectName }
        }
        ScrollView {
            VStack(spacing: 10) {
                if let host { ConnectionNotice(host: host) }
                if host == nil {
                    ContentUnavailableView("Server removed", systemImage: "server.rack").padding(.top, 60)
                } else if let host, let snapshot = fleet.snapshots[hostID], let project {
                    header(project)
                    ContainerActions(name: project.name, containers: project.serviceContainers, isWholeProject: true,
                                     host: host, snapshot: snapshot, operation: $operation)
                        .padding(.vertical, 6)
                    if !project.serviceContainers.isEmpty {
                        LogsLink(title: project.name, containers: project.serviceContainers, host: host)
                    }
                    LazyVStack(spacing: 10) {
                        ForEach(project.services) { service in
                            InventorySectionHeader(title: service.name, icon: "circle.grid.cross.fill")
                            ForEach(service.containers) { ContainerLink(hostID: hostID, container: $0) }
                        }
                    }
                } else {
                    ContentUnavailableView("Project unavailable", systemImage: "square.3.layers.3d",
                                           description: Text(fleet.snapshots[hostID]?.containersError ?? "Docker no longer lists this project."))
                        .padding(.top, 60)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(Color.page)
        .navigationTitle(projectName)
        .navigationBarTitleDisplayMode(.inline)
        .pullToRefresh { if let host { await fleet.refresh(host) } }
        .confirms($operation)
    }

    private func header(_ project: ComposeProject) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { count(project); Spacer(minLength: 12); file(project) }
            VStack(alignment: .leading, spacing: 6) { count(project); file(project) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
    }

    private func count(_ project: ComposeProject) -> some View {
        HStack(spacing: 10) {
            StatusDot(color: project.color)
            Text(project.serviceContainers.isEmpty ? "No service containers" : "\(project.runningCount)/\(project.serviceContainers.count) running")
                .font(.callout.weight(.medium)).foregroundStyle(project.color)
                .accessibilityIdentifier("project-running")
        }
    }

    private func file(_ project: ComposeProject) -> some View {
        Text(project.fileNames ?? ReadingText.missing)
            .font(.footnote.monospaced()).foregroundStyle(.secondary)
            .accessibilityLabel("Compose file " + (project.fileNames ?? "unavailable"))
    }
}

extension ComposeProject {
    var color: Color { severity?.color ?? .secondary }
}
