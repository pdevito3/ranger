import SwiftUI

struct ComposeActions: View {
    @EnvironmentObject private var fleet: FleetStore
    let project: ComposeProject
    let host: Host
    let check: Loading<ComposeCheck>
    @Binding var confirming: ComposeRequest?

    var body: some View {
        let command = fleet.running.composeCommand(on: project.containers, of: host.id)
        if check.value == nil && check.failure == nil || command == .update || plan != nil {
            ActionButton(title: "Update", icon: "arrow.down.to.line", color: .action, isExecuting: command == .update) {
                guard let plan else { return }
                confirming = .update(ComposeUpdateRequest(project: project, plan: plan, host: host))
            }
            .disabled(plan == nil)
            .accessibilityIdentifier("action-update")
        }
        if check.value?.hasCompose != false || command == .down {
            ActionButton(title: "Down", icon: "trash.fill", color: Severity.critical.color, isExecuting: command == .down) {
                confirming = .down(ComposeDownRequest(project: project, host: host))
            }
            .disabled(fleet.running.hasAction(on: host.id))
            .accessibilityIdentifier("action-down")
        }
    }

    private var plan: ComposePlan? {
        if case .available(let plan) = check.value?.availability { plan } else { nil }
    }
}

struct ComposeNotices: View {
    let check: Loading<ComposeCheck>
    let update: ComposeUpdate?
    let isUpdating: Bool
    let allowsActions: Bool
    let isServerBusy: Bool

    var body: some View {
        if isUpdating {
            UpdateProgress(update: update)
        } else if let update, update.date.timeIntervalSinceNow > -24 * 3600 {
            UpdateResult(update: update)
        }
        if isServerBusy, allowsActions { ActionNote("Down is unavailable until the other Docker command from Ranger on this server ends.") }
        if let text { ActionNote(text).accessibilityIdentifier("compose-unavailable").coveredOutsideApp() }
    }

    private var text: String? {
        if let failure = check.failure { return "Ranger could not check the compose file. " + failure }
        return check.value?.obstacles(allowsActions: allowsActions) ?? (allowsActions ? check.value?.warning : nil)
    }
}

private struct UpdateProgress: View {
    let update: ComposeUpdate?
    @ScaledMetric(relativeTo: .body) private var iconWidth = 24.0

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ProgressView().frame(width: iconWidth)
            VStack(alignment: .leading, spacing: 4) {
                Text("Updating").font(.subheadline.weight(.semibold))
                Text(step + (update == nil ? "" : " You can close the app. The update continues on the server."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .panel(radius: 18)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("update-progress")
    }

    private var step: String {
        switch update?.state {
        case .running(.pull): "Docker gets the new images. This can take minutes."
        case .running(.up): "Docker starts the project with the new images."
        default: "Ranger waits for an answer from the server. Keep the app open."
        }
    }
}

private struct UpdateResult: View {
    let update: ComposeUpdate

    var body: some View {
        let hasFailed = update.failure != nil
        NoticePanel(title: hasFailed ? "Update failed" : "Updated", icon: hasFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    severity: hasFailed ? .elevated : .normal, details: details)
            .coveredOutsideApp()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("update-result")
    }

    private var details: [String] {
        var details = [update.failure ?? "Docker checked for new images and started the project."]
        if let reason = update.dockerReport { details.append("Docker reported: " + reason) }
        return details + [update.date.formatted(date: .abbreviated, time: .shortened)]
    }
}

enum ComposeRequest: Equatable {
    case update(ComposeUpdateRequest)
    case down(ComposeDownRequest)

    fileprivate var title: String {
        switch self {
        case .update(let request): "Update \(request.project.name)?"
        case .down(let request): "Take down \(request.project.name)?"
        }
    }

    fileprivate var message: String {
        switch self {
        case .update(let request): request.consequences
        case .down(let request): request.consequences
        }
    }
}

extension View {
    func confirms(_ request: Binding<ComposeRequest?>) -> some View { modifier(ComposeAlert(request: request)) }
}

private struct ComposeAlert: ViewModifier {
    @EnvironmentObject private var fleet: FleetStore
    @Binding var request: ComposeRequest?

    func body(content: Content) -> some View {
        content.alert(request?.title ?? "", isPresented: Binding { request != nil } set: { if !$0 { request = nil } },
                      presenting: request) { request in
            switch request {
            case .update(let update): Button("Update") { fleet.update(update) }
            case .down(let down): Button("Down", role: .destructive) { fleet.takeDown(down) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }
}
