import SwiftUI

struct ContainerActions<ProjectActions: View>: View {
    @EnvironmentObject private var fleet: FleetStore
    let name: String
    let containers: [ManagedContainer]
    let isWholeProject: Bool
    let host: Host
    let snapshot: Snapshot
    @Binding var confirming: ContainerRequest?
    @ViewBuilder let projectActions: ProjectActions

    var body: some View {
        if snapshot.controlsEnabled == true {
            let running = fleet.running.action(on: containers, of: host.id)
            let isCleaning = fleet.running.cleanup(on: host.id) != nil
            let composeCommand = fleet.running.composeCommand(on: containers, of: host.id)
            let isUnavailable = running != nil || isCleaning || fleet.errors[host.id] != nil || snapshot.sample.isStale
            ActionRow {
                ForEach([ContainerAction.start, .restart, .stop], id: \.self) { action in
                    let targets = containers.accepting(action)
                    if !targets.isEmpty || running == action {
                        ActionButton(title: action.title, icon: action.icon, color: action.color, isExecuting: running == action) {
                            confirming = ContainerRequest(action: action, name: name, containers: targets,
                                                          isWholeProject: isWholeProject, host: host)
                        }
                        .disabled(composeCommand != nil && (isWholeProject || composeCommand == .down || action != .stop))
                        .accessibilityIdentifier("action-" + action.rawValue)
                    }
                }
                projectActions.disabled(composeCommand != nil)
            }
            .disabled(isUnavailable)
            if isCleaning {
                ActionNote("Container actions are unavailable while a cleanup runs on this server.")
            } else if composeCommand != nil, !isWholeProject {
                ActionNote(composeCommand == .update ? "Docker updates the project of this container. Until it ends, you can only stop the container. The update can start it again."
                           : "Container actions are unavailable while Docker takes down the project of this container.")
            }
        } else if host.isSSH {
            ActionNote(isWholeProject ? "To change this project, turn on Allow container actions in Edit server."
                       : "To start, stop, or restart containers, turn on Allow container actions in Edit server.")
        }
    }
}

extension ContainerActions where ProjectActions == EmptyView {
    init(container: ManagedContainer, host: Host, snapshot: Snapshot, confirming: Binding<ContainerRequest?>) {
        self.init(name: container.name, containers: [container], isWholeProject: false, host: host, snapshot: snapshot,
                  confirming: confirming) { EmptyView() }
    }
}

struct ActionNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }
}

private struct ActionRow<Actions: View>: View {
    @ViewBuilder let actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach([36, 14, 4] as [CGFloat], id: \.self) { HStack(spacing: $0) { actions } }
            LazyVGrid(columns: [GridItem(), GridItem()], spacing: 12) { actions }
        }
    }
}

extension View {
    func confirms(_ request: Binding<ContainerRequest?>) -> some View { modifier(RequestAlert(request: request)) }
    func showsCommandFailures() -> some View { modifier(FailureAlert()) }
}

private struct RequestAlert: ViewModifier {
    @EnvironmentObject private var fleet: FleetStore
    @Binding var request: ContainerRequest?

    func body(content: Content) -> some View {
        content.alert(request?.title ?? "", isPresented: Binding { request != nil } set: { if !$0 { request = nil } },
                      presenting: request) { request in
            Button(request.action.title) { fleet.perform(request) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }
}

/// Uses its own window, because a SwiftUI alert here closes an open sheet and its unsaved text.
private struct FailureAlert: ViewModifier {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var window: UIWindow?

    func body(content: Content) -> some View {
        content.onChange(of: fleet.commandFailures, initial: true) { showNext() }
    }

    private func showNext() {
        guard window == nil, let failure = fleet.commandFailures.first,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        let alert = UIAlertController(title: failure.title, message: failure.reason, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            window.isHidden = true
            self.window = nil
            fleet.dismissCommandFailure()
        })
        window.windowLevel = .alert
        window.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        window.rootViewController = UIViewController()
        window.isHidden = false
        window.rootViewController?.present(alert, animated: true)
        self.window = window
    }
}

private extension ContainerRequest {
    var title: String { "\(action.title) \(name)?" }

    var message: String {
        let count = containers.count
        return "This changes \(isWholeProject ? count == 1 ? "1 container" : "\(count) containers" : "the container") on \(host.name)."
    }
}

struct ActionButton: View {
    let title: String
    let icon: String
    let color: Color
    let isExecuting: Bool
    let perform: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: perform) { ActionLabel(title: title, icon: icon, color: color, isExecuting: isExecuting) }
            .buttonStyle(CardButtonStyle())
            .opacity(isEnabled || isExecuting ? 1 : 0.3)
    }
}

private struct ActionLabel: View {
    let title: String
    let icon: String
    let color: Color
    let isExecuting: Bool
    @ScaledMetric private var size: CGFloat = 44

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(color)
                .opacity(isExecuting ? 0 : 1)
                .overlay { if isExecuting { ProgressView() } }
                .frame(width: size, height: size)
                .background(color.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            Text(title).font(.caption.weight(.medium)).lineLimit(1).fixedSize()
        }
        .frame(minWidth: 60)
        .contentShape(Rectangle())
    }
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
