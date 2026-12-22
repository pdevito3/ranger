import SwiftUI

enum ContainerOperation {
    struct Request {
        let action: ContainerAction
        let name: String
        let containers: [ManagedContainer]
        let isWholeProject: Bool
        let host: Host

        var title: String { "\(action.title) \(name)?" }

        var message: String {
            let count = containers.count
            return "This changes \(isWholeProject ? count == 1 ? "1 container" : "\(count) containers" : "the container") on \(host.name)."
        }
    }

    case idle
    case confirming(Request)
    case executing
    case failed(String)

    var request: Request? {
        if case .confirming(let request) = self { request } else { nil }
    }

    var failure: String? {
        if case .failed(let message) = self { message } else { nil }
    }

    var isExecuting: Bool {
        if case .executing = self { true } else { false }
    }
}

struct ContainerActions: View {
    @EnvironmentObject private var fleet: FleetStore
    let name: String
    let containers: [ManagedContainer]
    var isWholeProject = false
    let host: Host
    let snapshot: Snapshot
    @Binding var operation: ContainerOperation

    var body: some View {
        if snapshot.controlsEnabled == true {
            let isUnavailable = operation.isExecuting || fleet.errors[host.id] != nil || snapshot.sample.isStale
            HStack(spacing: 36) {
                ForEach([ContainerAction.start, .restart, .stop], id: \.self) { action in
                    let targets = containers.accepting(action)
                    if !targets.isEmpty {
                        Button {
                            operation = .confirming(.init(action: action, name: name, containers: targets,
                                                          isWholeProject: isWholeProject, host: host))
                        } label: { ActionLabel(action: action) }
                            .buttonStyle(CardButtonStyle())
                            .accessibilityIdentifier("action-" + action.rawValue)
                    }
                }
            }
            .opacity(isUnavailable ? 0.3 : 1)
            .overlay { if operation.isExecuting { ProgressView() } }
            .disabled(isUnavailable)
        } else if host.isSSH {
            Text("To start, stop, or restart containers, turn on Allow container actions in Edit server.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }
}

extension View {
    /// Belongs on the page and not on the buttons, because a refresh can remove the buttons before the action ends.
    func confirms(_ operation: Binding<ContainerOperation>) -> some View { modifier(OperationAlerts(operation: operation)) }
}

private struct OperationAlerts: ViewModifier {
    @EnvironmentObject private var fleet: FleetStore
    @Binding var operation: ContainerOperation

    func body(content: Content) -> some View {
        content
            .alert(operation.request?.title ?? "", isPresented: Binding { operation.request != nil } set: { isShown in
                if !isShown, operation.request != nil { operation = .idle }
            }, presenting: operation.request) { request in
                Button(request.action.title) { perform(request) }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .alert("Container action failed", isPresented: Binding { operation.failure != nil } set: { isShown in
                if !isShown, operation.failure != nil { operation = .idle }
            }, presenting: operation.failure) { _ in
                Button("OK") {}
            } message: { Text($0) }
    }

    private func perform(_ request: ContainerOperation.Request) {
        operation = .executing
        Task {
            do {
                try await fleet.command(request.action, containers: request.containers, host: request.host)
                operation = .idle
            } catch {
                operation = .failed(error.localizedDescription)
            }
        }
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
