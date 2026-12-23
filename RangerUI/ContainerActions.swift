import SwiftUI

struct ContainerActions: View {
    @EnvironmentObject private var fleet: FleetStore
    let name: String
    let containers: [ManagedContainer]
    var isWholeProject = false
    let host: Host
    let snapshot: Snapshot
    @Binding var confirming: ContainerRequest?

    var body: some View {
        if snapshot.controlsEnabled == true {
            let running = fleet.runningAction(on: containers, of: host.id)
            let isUnavailable = running != nil || fleet.errors[host.id] != nil || snapshot.sample.isStale
            HStack(spacing: 36) {
                ForEach([ContainerAction.start, .restart, .stop], id: \.self) { action in
                    let targets = containers.accepting(action)
                    if !targets.isEmpty || running == action {
                        Button {
                            confirming = ContainerRequest(action: action, name: name, containers: targets,
                                                          isWholeProject: isWholeProject, host: host)
                        } label: { ActionLabel(action: action, isExecuting: running == action) }
                            .buttonStyle(CardButtonStyle())
                            .opacity(isUnavailable && running != action ? 0.3 : 1)
                            .accessibilityIdentifier("action-" + action.rawValue)
                    }
                }
            }
            .disabled(isUnavailable)
        } else if host.isSSH {
            Text("To start, stop, or restart containers, turn on Allow container actions in Edit server.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }
}

extension View {
    func confirms(_ request: Binding<ContainerRequest?>) -> some View { modifier(RequestAlert(request: request)) }
    func showsContainerFailures() -> some View { modifier(FailureAlert()) }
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

private struct FailureAlert: ViewModifier {
    @EnvironmentObject private var fleet: FleetStore
    @State private var shown: ContainerFailure?

    func body(content: Content) -> some View {
        content
            .alert(shown?.title ?? "", isPresented: Binding { shown != nil } set: { if !$0 { shown = nil } }, presenting: shown) { _ in
                Button("OK") { fleet.dismissContainerFailure() }
            } message: { Text($0.reason) }
            .onChange(of: fleet.containerFailures, initial: true) { showNext() }
            .onChange(of: shown) { showNext() }
    }

    /// An alert opens only after the one before it closes.
    private func showNext() {
        if shown == nil { shown = fleet.containerFailures.first }
    }
}

private extension ContainerRequest {
    var title: String { "\(action.title) \(name)?" }

    var message: String {
        let count = containers.count
        return "This changes \(isWholeProject ? count == 1 ? "1 container" : "\(count) containers" : "the container") on \(host.name)."
    }
}

private extension ContainerFailure {
    var title: String { "Could not \(request.action.rawValue) \(request.name) on \(request.host.name)" }
}

private struct ActionLabel: View {
    let action: ContainerAction
    let isExecuting: Bool
    @ScaledMetric private var size: CGFloat = 44

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: action.icon)
                .font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(action.color)
                .opacity(isExecuting ? 0 : 1)
                .overlay { if isExecuting { ProgressView() } }
                .frame(width: size, height: size)
                .background(action.color.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            Text(action.title).font(.caption.weight(.medium))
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
