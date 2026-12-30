import SwiftUI

struct ComposeProjectPage: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.scenePhase) private var scenePhase
    let hostID: UUID
    let projectName: String
    @State private var confirming: ContainerRequest?
    @State private var composeRequest: ComposeRequest?
    @State private var check = Loading<ComposeCheck>.loading(last: nil)

    private struct CheckedState: Equatable {
        let host: Host?
        let isOnline: Bool
        let isUpdating: Bool
        let isInBackground: Bool
        let containers: [String]
        let sources: [ComposeSource]
    }

    private var project: ComposeProject? {
        fleet.snapshots[hostID]?.inventory.flatMap { containers in ContainerInventory(containers).projects.first { $0.name == projectName } }
    }

    var body: some View {
        let host = fleet.hosts.first { $0.id == hostID }
        let project = project
        let isUpdating = project.map { fleet.running.composeCommand(on: $0.containers, of: hostID) == .update } == true
        let isBusy = project.map { fleet.running.composeCommand(on: $0.containers, of: hostID) != nil || fleet.running.action(on: $0.containers, of: hostID) != nil } == true
        let hasServices = host?.isSSH == true && project?.composeContainers.isEmpty == false
        ScrollView {
            VStack(spacing: 10) {
                if let host { ConnectionNotice(host: host) }
                if host == nil {
                    ContentUnavailableView("Server removed", systemImage: "server.rack").padding(.top, 60)
                } else if let host, let snapshot = fleet.snapshots[hostID], let project {
                    header(project)
                    ContainerActions(name: project.name, containers: project.serviceContainers, isWholeProject: true,
                                     host: host, snapshot: snapshot, confirming: $confirming) {
                        if hasServices { ComposeActions(project: project, host: host, check: check, confirming: $composeRequest) }
                    }
                    .padding(.vertical, 6)
                    if hasServices {
                        ComposeNotices(check: check, update: fleet.composeUpdates[ComposeTarget(hostID: hostID, name: projectName)],
                                       isUpdating: isUpdating, allowsActions: snapshot.controlsEnabled == true,
                                       isServerBusy: fleet.running.hasAction(on: host.id) && !isBusy)
                        if check.value?.fileViewProblem == nil { ComposeFileLink(project: project, host: host) }
                    }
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
        .pullToRefresh {
            guard let host else { return }
            await fleet.refresh(host)
            if hasServices { await load(self.project, on: host) }
        }
        .task(id: CheckedState(host: host, isOnline: fleet.errors[hostID] == nil, isUpdating: isUpdating, isInBackground: scenePhase == .background,
                               containers: project?.containers.map { $0.id + ($0.isStarted ? " started" : "") } ?? [], sources: project?.sources ?? [])) {
            if hasServices, fleet.errors[hostID] == nil, !isUpdating, scenePhase != .background { await load(project, on: host) }
        }
        .confirms($confirming)
        .confirms($composeRequest)
    }

    private func load(_ project: ComposeProject?, on host: Host?) async {
        guard let host, let project else { return }
        await $check.load { try await fleet.check(project, on: host) }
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
