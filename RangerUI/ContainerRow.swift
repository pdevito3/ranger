import SwiftUI

struct StatusDot: View {
    let color: Color
    @ScaledMetric private var size: CGFloat = 16

    var body: some View {
        Circle().fill(color).frame(width: size * 0.55, height: size * 0.55)
            .frame(width: size, height: size)
            .background(color.opacity(0.2), in: Circle())
            .accessibilityHidden(true)
    }
}

struct ContainerStatus: View {
    let container: ManagedContainer

    var body: some View {
        Text(container.status ?? container.state.capitalized).foregroundStyle(container.severity.color)
    }
}

struct HealthMark: View {
    let health: ManagedContainer.Health

    var body: some View {
        switch health {
        case .healthy: Image(systemName: "heart.fill").foregroundStyle(Severity.normal.color).accessibilityLabel("Healthy")
        case .unhealthy: Image(systemName: "heart.slash.fill").foregroundStyle(Severity.critical.color).accessibilityLabel("Unhealthy")
        case .starting: Image(systemName: "heart").foregroundStyle(.secondary).accessibilityLabel("Health check starting")
        }
    }
}

struct ContainerLink: View {
    let hostID: UUID
    let container: ManagedContainer
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var dot: CGFloat = 16

    var body: some View {
        NavigationLink {
            ContainerPage(hostID: hostID, containerID: container.id)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        StatusDot(color: container.severity.color)
                        Text(container.name).font(.callout.weight(.semibold))
                        if let health = container.health { HealthMark(health: health).font(.caption) }
                    }
                    Group {
                        Text(container.image).foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                        ContainerStatus(container: container)
                        if let ports = container.ports, !ports.isEmpty { PortChips(ports: ports) }
                    }
                    .scaledFont(12.5, relativeTo: .footnote).padding(.leading, dot + 10)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 18).padding(.vertical, 17)
            .panel()
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityIdentifier("container-" + container.name)
    }
}

struct PortChips: View {
    let ports: [PublishedPort]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(ports, id: \.self) { port in
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square").accessibilityHidden(true)
                    Text(port.label).accessibilityLabel("Port " + port.label)
                }
                .font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(.tint)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.action.opacity(0.14), in: Capsule())
            }
        }
    }
}

private struct FlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var origin = CGPoint.zero, rowHeight: CGFloat = 0
        return subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if origin.x > 0, origin.x + size.width > width {
                origin = CGPoint(x: 0, y: origin.y + rowHeight + spacing)
                rowHeight = 0
            }
            defer {
                origin.x += size.width + spacing
                rowHeight = max(rowHeight, size.height)
            }
            return CGRect(origin: origin, size: size)
        }
    }
}

struct InventorySectionHeader: View {
    let title: String
    let icon: String
    var count: Int?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title)
            if let count { Text(count, format: .number).font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .font(.callout.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.top, 14)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
