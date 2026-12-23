import SwiftUI

struct ImagesSection: View {
    let state: Loading<[DockerImage]>
    let query: String
    @State private var filter = UsageFilter.all

    var body: some View {
        LoadingContent(state: state, unavailable: "Images unavailable", icon: "square.3.layers.3d") { images in
            ResourceTiles {
                StatTile(title: "Images", icon: "square.3.layers.3d", color: .action, value: images.count.formatted())
                StatTile(title: "Size", icon: "internaldrive", color: .purple, value: images.totalBytes.map(ReadingText.size))
                StatTile(title: "Unused", icon: "moon.zzz", color: .secondary, value: images.count(.unused).formatted())
            }
            UsageFilters(filter: $filter, resources: images)
            ResourceList(resources: images.matching(filter, query: query), empty: images.isEmpty ? "This server has no images." : "No images match.") { image in
                ResourceRow(icon: "square.3.layers.3d.top.filled", containerCount: image.containerCount) {
                    ForEach(image.references, id: \.self) { reference in
                        ResourceName(name: reference.repository, tag: reference.tag)
                    }
                    ResourceFacts(facts: [image.bytes.map(ReadingText.size) ?? ReadingText.missing, image.age ?? ReadingText.missing],
                                  code: image.shortID)
                }
                .accessibilityIdentifier("image-" + image.shortID)
            }
        }
    }
}

struct VolumesSection: View {
    let state: Loading<[DockerVolume]>
    let query: String
    @State private var filter = UsageFilter.all

    var body: some View {
        LoadingContent(state: state, unavailable: "Volumes unavailable", icon: "externaldrive") { volumes in
            ResourceTiles {
                StatTile(title: "Volumes", icon: "externaldrive.fill", color: .action, value: volumes.count.formatted())
                StatTile(title: "In use", icon: "link", color: .purple, value: volumes.count(.inUse).formatted())
                StatTile(title: "Unused", icon: "moon.zzz", color: .secondary, value: volumes.count(.unused).formatted())
            }
            UsageFilters(filter: $filter, resources: volumes)
            ResourceList(resources: volumes.matching(filter, query: query), empty: volumes.isEmpty ? "This server has no volumes." : "No volumes match.") { volume in
                ResourceRow(icon: "externaldrive.fill", containerCount: volume.containerCount) {
                    ResourceName(name: volume.name)
                    ResourceFacts(facts: [volume.driver])
                }
                .accessibilityIdentifier("volume-" + volume.name)
            }
        }
    }
}

struct NetworksSection: View {
    let state: Loading<[DockerNetwork]>
    let query: String

    var body: some View {
        LoadingContent(state: state, unavailable: "Networks unavailable", icon: "network") { networks in
            let shown = networks.matching(query: query)
            ResourceTiles {
                StatTile(title: "Networks", icon: "network", color: .action, value: networks.count.formatted())
                StatTile(title: "Endpoints", icon: "point.3.connected.trianglepath.dotted", color: .purple,
                         value: networks.endpointCount.formatted())
                StatTile(title: "Empty", icon: "circle.dashed", color: .secondary, value: networks.emptyCount.formatted())
            }
            if shown.isEmpty {
                ResourceList(resources: shown, empty: "No networks match.", row: row)
            } else {
                section("Custom", icon: "network", shown.filter { !$0.isBuiltIn })
                section("Built-in", icon: "gearshape.2", shown.filter(\.isBuiltIn))
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, icon: String, _ networks: [DockerNetwork]) -> some View {
        if !networks.isEmpty {
            InventorySectionHeader(title: title, icon: icon, count: networks.count)
            ResourceList(resources: networks, empty: "", row: row)
        }
    }

    private func row(_ network: DockerNetwork) -> some View {
        ResourceRow(icon: "network", containerCount: network.containerCount) {
            ResourceName(name: network.name)
            ResourceFacts(facts: [network.driver], code: network.subnets.isEmpty ? nil : network.subnets.joined(separator: "  "))
        }
        .accessibilityIdentifier("network-" + network.name)
    }
}

private struct ResourceTiles<Tiles: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let tiles: Tiles

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: typeSize.isAccessibilitySize ? 1 : 3), spacing: 8) { tiles }
    }
}

private struct UsageFilters<Resource: DockerResource>: View {
    @Binding var filter: UsageFilter
    let resources: [Resource]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(UsageFilter.allCases, id: \.self) { item in
                    SelectionPill(title: item.rawValue, count: resources.count(item), isSelected: item == filter) { filter = item }
                        .accessibilityIdentifier("filter-" + item.rawValue)
                }
            }
        }
        .scrollIndicators(.hidden).scrollClipDisabled()
        .padding(.vertical, 4)
    }
}

private struct ResourceList<Resource: DockerResource, Row: View>: View {
    let resources: [Resource]
    let empty: String
    @ViewBuilder let row: (Resource) -> Row

    var body: some View {
        if resources.isEmpty {
            Text(empty).font(.subheadline).foregroundStyle(.secondary).padding(.top, 40)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(resources) { resource in
                    row(resource).overlay(alignment: .bottom) {
                        if resource.id != resources.last?.id { Divider().padding(.leading, 18) }
                    }
                }
            }
            .panel()
        }
    }
}

private struct ResourceRow<Description: View>: View {
    let icon: String
    let containerCount: Int
    @ViewBuilder let description: Description
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var size: CGFloat = 32

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Image(systemName: icon)
                .font(.system(size: size * 0.45)).foregroundStyle(containerCount > 0 ? Color.action : .secondary)
                .frame(width: size, height: size)
                .background((containerCount > 0 ? Color.action : .secondary).opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) { description }
                .frame(maxWidth: .infinity, alignment: .leading)
            usage
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    private var usage: some View {
        HStack(spacing: 4) {
            if containerCount > 0 {
                Image(systemName: "shippingbox.fill").imageScale(.small)
                Text(containerCount, format: .number).monospacedDigit()
            } else {
                Text("Unused")
            }
        }
        .font(.footnote.weight(.medium)).foregroundStyle(containerCount > 0 ? Color.action : .secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(containerCount == 0 ? "Unused" : containerCount == 1 ? "1 container" : "\(containerCount) containers")
    }
}

private struct ResourceName: View {
    let name: String
    var tag: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 7))
        layout {
            Text(name).font(.callout.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 1).truncationMode(.middle)
            if let tag {
                Text(tag).font(.caption2.weight(.semibold)).foregroundStyle(.tint)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.action.opacity(0.14), in: Capsule())
                    .layoutPriority(1)
            }
        }
    }
}

private struct ResourceFacts: View {
    let facts: [String]
    var code: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) { factTexts; codeText }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { factTexts; codeText }
                    VStack(alignment: .leading, spacing: 3) { HStack(spacing: 10) { factTexts }; codeText }
                }
            }
        }
        .scaledFont(12.5, relativeTo: .footnote).foregroundStyle(.secondary)
        .lineLimit(3)
    }

    private var factTexts: some View {
        ForEach(facts.indices, id: \.self) { Text(facts[$0]) }
    }

    @ViewBuilder
    private var codeText: some View {
        if let code { Text(code).monospaced() }
    }
}
