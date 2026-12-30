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
            ActionRow(spacing: 36) {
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

private struct ActionRow: Layout {
    let spacing: CGFloat
    private let smallestSpacing: CGFloat = 4

    private func rows(_ subviews: Subviews, in width: CGFloat) -> [[LayoutSubview]] {
        var rows: [[LayoutSubview]] = [], used = CGFloat.zero
        for subview in subviews {
            let needed = subview.sizeThatFits(.unspecified).width
            if rows.isEmpty || used + smallestSpacing + needed > width {
                rows.append([subview])
                used = needed
            } else {
                rows[rows.count - 1].append(subview)
                used += smallestSpacing + needed
            }
        }
        return rows
    }

    private func height(_ row: [LayoutSubview]) -> CGFloat { row.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: CGFloat.infinity, height: 0)).width
        let rows = rows(subviews, in: width)
        let widest = rows.map { $0.map { $0.sizeThatFits(.unspecified).width }.reduce(spacing * CGFloat($0.count - 1), +) }.max() ?? 0
        return CGSize(width: min(width, widest), height: rows.map(height).reduce(12 * CGFloat(max(0, rows.count - 1)), +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var top = bounds.minY
        for row in rows(subviews, in: bounds.width) {
            let widths = row.map { $0.sizeThatFits(.unspecified).width }, total = widths.reduce(0, +), gaps = CGFloat(row.count - 1)
            let gap = gaps > 0 ? min(spacing, (bounds.width - total) / gaps) : 0
            var left = bounds.midX - (total + gap * gaps) / 2
            for (subview, width) in zip(row, widths) {
                subview.place(at: CGPoint(x: left, y: top), proposal: .unspecified)
                left += width + gap
            }
            top += height(row) + 12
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
