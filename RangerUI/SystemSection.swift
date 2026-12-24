import SwiftUI

struct SystemSection: View {
    @EnvironmentObject private var fleet: FleetStore
    let host: Host
    let state: Loading<DockerSystem>
    let query: String
    @State private var selection = CleanupPart.selectedAtFirst
    @State private var confirming: CleanupRequest?

    var body: some View {
        VStack(spacing: 10) {
            LoadingContent(state: state, unavailable: "Docker unavailable", icon: "gauge.with.dots.needle.50percent") { system in
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    EngineDetails(engine: system.engine)
                    DiskUseDetails(uses: system.diskUse)
                    CleanupPanel(host: host, selection: $selection, confirming: $confirming)
                }
                RecentEvents(events: system.events, query: query)
            }
        }
        .confirms($confirming)
        .onDisappear { fleet.dismissCleanupResult(of: host.id) }
    }
}

private struct EngineDetails: View {
    let engine: DockerEngine

    var body: some View {
        InventorySectionHeader(title: "Engine", icon: "gearshape.2")
        StatTiles(columns: 3) {
            StatTile(title: "CPUs", icon: "cpu", color: .action, value: engine.cpus.formatted())
            StatTile(title: "Memory", icon: "memorychip", color: .purple, value: ReadingText.size(engine.memoryBytes))
            StatTile(title: "Images", icon: "square.3.layers.3d", color: .cyan, value: engine.images.formatted())
        }
        VStack(spacing: 0) {
            DetailRow("Docker", engine.version)
            DetailRow("System", engine.os)
            DetailRow("Kernel", engine.kernel)
            DetailRow("Architecture", engine.architecture)
            DetailRow("Storage driver", engine.storageDriver)
            DetailRow("Cgroup", "\(engine.cgroupDriver), v\(engine.cgroupVersion)")
            DetailRow("Logging driver", engine.loggingDriver)
            DetailRow("Root directory", engine.rootDirectory, isLast: true)
        }
        .panel()
    }
}

private struct DiskUseDetails: View {
    let uses: [DockerDiskUse]?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        InventorySectionHeader(title: "Disk use", icon: "internaldrive")
        if let uses, !uses.isEmpty {
            VStack(spacing: 0) {
                VStack(spacing: 12) {
                    SplitRow { total(uses) } trailing: { reclaimable(uses) }
                    UsageBar(reclaimableShare: uses.reclaimableShare, isEmpty: (uses.totalBytes ?? 0) <= 0)
                }
                .padding(.horizontal, 18).padding(.vertical, 16)
                ForEach(uses, id: \.kind) { use in
                    Divider().padding(.leading, 18)
                    row(use)
                }
            }
            .panel()
        } else {
            NoticePanel(title: "Disk use unavailable", icon: "exclamationmark.triangle.fill", severity: .elevated,
                        details: ["Docker did not measure its disk use in time, or this SSH account cannot read it."])
        }
    }

    private func total(_ uses: [DockerDiskUse]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(uses.totalBytes.map(ReadingText.size) ?? ReadingText.missing).font(.title2.weight(.semibold))
            Text("used").font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("disk-total")
    }

    private func reclaimable(_ uses: [DockerDiskUse]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(uses.reclaimableBytes.map(ReadingText.size) ?? ReadingText.missing).fontWeight(.semibold)
            Text("reclaimable")
        }
        .font(.subheadline).foregroundStyle(Severity.normal.color)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("disk-reclaimable")
    }

    private func row(_ use: DockerDiskUse) -> some View {
        SplitRow {
            VStack(alignment: .leading, spacing: 3) {
                Text(use.kind.title).font(.subheadline.weight(.medium))
                Text("\(use.count) total, \(use.activeCount) in use").font(.footnote).foregroundStyle(.secondary)
            }
        } trailing: {
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 3) {
                Text(use.bytes.map(ReadingText.size) ?? ReadingText.missing).font(.subheadline.weight(.medium))
                if let bytes = use.reclaimableBytes, bytes > 0 {
                    Text("\(ReadingText.size(bytes)) reclaimable").font(.footnote).foregroundStyle(Severity.normal.color)
                }
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 18).padding(.vertical, 11)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("disk-" + use.kind.title)
    }
}

private struct SplitRow<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) { leading; trailing }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline) { leading; Spacer(minLength: 12); trailing }
        }
    }
}

private struct UsageBar: View {
    let reclaimableShare: Double
    let isEmpty: Bool

    var body: some View {
        GeometryReader { bar in
            HStack(spacing: 2) {
                Rectangle().fill(isEmpty ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.tint))
                if reclaimableShare > 0 {
                    Rectangle().fill(Severity.normal.color).frame(width: max(bar.size.width * reclaimableShare, 4))
                }
            }
        }
        .frame(height: 10)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

private extension DockerDiskUse.Kind {
    var title: String {
        switch self {
        case .images: "Images"
        case .containers: "Containers"
        case .volumes: "Volumes"
        case .buildCache: "Build cache"
        }
    }
}

private struct RecentEvents: View {
    let events: [DockerEvent]?
    let query: String

    var body: some View {
        InventorySectionHeader(title: "Recent events", icon: "clock.arrow.circlepath")
        if let events {
            ResourceList(resources: events.matching(query),
                         empty: events.isEmpty ? "No events in the last 24 hours." : "No events match.") { EventRow(event: $0) }
            Text("Up to \(DockerEvent.limit) events of the last 24 hours. Docker keeps only its newest 256 events. Commands in containers, such as health checks, are left out.")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18)
        } else {
            NoticePanel(title: "Events unavailable", icon: "exclamationmark.triangle.fill", severity: .elevated,
                        details: ["Docker did not return its events."])
        }
    }
}

private struct EventRow: View {
    let event: DockerEvent
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var size: CGFloat = 32

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Image(systemName: icon)
                .font(.system(size: size * 0.45)).foregroundStyle(.tint)
                .frame(width: size, height: size)
                .background(Color.action.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(event.name.isEmpty ? event.type.capitalized : event.name).font(.callout.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 1).truncationMode(.middle)
                Text("\(event.type) \(event.action)").scaledFont(12.5, relativeTo: .footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(event.date, format: .dateTime.hour().minute())
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("event-\(event.id)")
    }

    private var icon: String {
        switch event.type {
        case "container": "shippingbox.fill"
        case "image": "square.3.layers.3d.top.filled"
        case "volume": "externaldrive.fill"
        case "network": "network"
        default: "gearshape.fill"
        }
    }
}
