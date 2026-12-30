import SwiftUI

struct CleanupPanel: View {
    @EnvironmentObject private var fleet: FleetStore
    let host: Host
    @Binding var selection: Set<CleanupPart>
    @Binding var confirming: CleanupRequest?
    @ScaledMetric private var mark: CGFloat = 24

    var body: some View {
        let running = fleet.running.cleanup(on: host.id)
        InventorySectionHeader(title: "Cleanup", icon: "sparkles")
        if host.sshControlsEnabled == true || running != nil {
            VStack(spacing: 0) {
                ForEach(CleanupPart.allCases, id: \.self) { part in
                    choice(part, isSelected: running.map { $0.parts.contains(part) } ?? selection.contains(part))
                    Divider().padding(.leading, 30 + mark)
                }
                .disabled(running != nil)
                if let running { progress(running) } else { button }
            }
            .panel()
        } else {
            Text("To free space, turn on Allow container actions in Edit server.")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18)
        }
        if let result = fleet.cleanupResults[host.id] {
            NoticePanel(title: result.title, icon: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        severity: result.failures.isEmpty ? .normal : .elevated, details: result.failures)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("cleanup-result")
        }
    }

    private func choice(_ part: CleanupPart, isSelected: Bool) -> some View {
        Button {
            selection.formSymmetricDifference([part])
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: mark * 0.9)).foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .frame(width: mark)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(part.title).font(.subheadline.weight(.medium))
                        if part.isRisky {
                            Image(systemName: "exclamationmark.triangle.fill").font(.caption)
                                .foregroundStyle(Severity.critical.color).accessibilityLabel("Warning")
                        }
                    }
                    Text(part.effect).font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("cleanup-" + part.rawValue)
    }

    private var button: some View {
        let obstacle = obstacle
        return Button {
            confirming = CleanupRequest(selection, host: host)
        } label: {
            VStack(spacing: 4) {
                Text("Clean up selected").font(.callout.weight(.semibold))
                    .foregroundStyle(selection.isEmpty || obstacle != nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                if let obstacle { Text(obstacle).font(.footnote).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity).padding(.horizontal, 18).padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .disabled(selection.isEmpty || obstacle != nil)
        .accessibilityIdentifier("clean-up")
    }

    private var obstacle: String? {
        if fleet.errors[host.id] != nil { return "The server is offline." }
        return fleet.running.hasAction(on: host.id) ? "Wait until the container action or project update on this server ends." : nil
    }

    private func progress(_ request: CleanupRequest) -> some View {
        HStack(spacing: 12) {
            ProgressView().frame(width: mark)
            VStack(alignment: .leading, spacing: 3) {
                Text("Cleaning up").font(.subheadline.weight(.medium))
                Text("Docker removes \(request.parts.list). This can take minutes. You can leave this page, but keep the app open.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cleanup-progress")
    }
}

extension View {
    func confirms(_ request: Binding<CleanupRequest?>) -> some View { modifier(CleanupAlert(request: request)) }
}

private struct CleanupAlert: ViewModifier {
    @EnvironmentObject private var fleet: FleetStore
    @Binding var request: CleanupRequest?

    func body(content: Content) -> some View {
        content.alert("Clean up \(request?.host.name ?? "")?", isPresented: Binding { request != nil } set: { if !$0 { request = nil } },
                      presenting: request) { request in
            Button("Clean up", role: .destructive) { fleet.cleanUp(request) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.consequences) }
    }
}

private extension CleanupPart {
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var isRisky: Bool { [.stoppedContainers, .unusedImages, .unusedVolumes].contains(self) }

    var effect: String {
        switch self {
        case .stoppedContainers: "Remove each container that does not run, also finished jobs, with the data inside it."
        case .danglingImages: "Remove images that have no tag and no container."
        case .unusedImages: "Remove each image that no container uses. To use it again, you must download or build it again."
        case .unusedNetworks: "Remove each custom network that no running container uses."
        case .unusedVolumes: "Remove unused local volumes, also those with a name. Volumes with driver options, such as NFS, stay. Data will be lost."
        case .buildCache: "Remove build cache that no image uses. The next build can take longer."
        }
    }
}
