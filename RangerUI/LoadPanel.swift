import SwiftUI

extension ContainerColors.Choice {
    private static let own = [Color(light: 0x1F66D6, dark: 0x3F82F7), Color(light: 0x0E93B5, dark: 0x4FC6E0), Color(light: 0x7A45CF, dark: 0xA77BF3),
                              Color(light: 0xC74A9B, dark: 0xEE8CCB), Color(light: 0x1B2F6B, dark: 0xC9DBFF)]

    var color: Color {
        switch self {
        case .own(let number): Self.own[number]
        case .others: Color(light: 0x7F838F, dark: 0x9599A5)
        case .outside: Color(light: 0xADB2BE, dark: 0x5F6370)
        }
    }
}

struct LoadPanel: View {
    let hostID: UUID
    let loads: [ServerLoad]
    @State private var selected = LoadResource.cpu
    @State private var showsAll = false
    @State private var colors = ContainerColors()

    private static let shortList = 5

    var body: some View {
        if let shown {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Where the load is").font(.headline).padding(.horizontal, 10).accessibilityAddTraits(.isHeader)
                    ForEach(loads, id: \.resource) { load in
                        LoadBar(load: load, colors: colors, isSelected: load.resource == shown.resource) { selected = load.resource }
                    }
                }
                .padding(.horizontal, 6).padding(.top, 16).padding(.bottom, 6)
                .panel()
                list(shown)
            }
            .onChange(of: loads, initial: true) { colors.update(for: loads) }
        }
    }

    private var shown: ServerLoad? { loads.first { $0.resource == selected } ?? loads.first }

    private func list(_ load: ServerLoad) -> some View {
        let isShort = !showsAll && load.items.count > Self.shortList + 1
        return VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title(load); Spacer(minLength: 12); subtitle }
                VStack(alignment: .leading, spacing: 4) { title(load); subtitle }
            }
            .padding(.bottom, 4)
            ForEach(isShort ? Array(load.items.prefix(Self.shortList)) : load.items) { item in
                NavigationLink { ContainerPage(hostID: hostID, containerID: item.id) } label: {
                    LoadRow(name: item.container.name, color: colors.choice(for: item.id), use: item.use,
                            limitPercent: load.resource == .memory && item.container.isNearMemoryLimit ? item.container.memoryLimitPercent : nil)
                }
                .buttonStyle(CardButtonStyle())
                .accessibilityIdentifier("load-" + item.container.name)
                Divider()
            }
            if isShort {
                Button("Show all \(load.items.count) containers") { showsAll = true }
                    .font(.subheadline).multilineTextAlignment(.leading).padding(.vertical, 13)
                    .accessibilityIdentifier("load-show-all")
                Divider()
            }
            if let outside = load.outside {
                LoadRow(name: "Not in a container", color: .outside, use: outside)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("load-outside")
            }
        }
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 4)
        .panel()
    }

    private func title(_ load: ServerLoad) -> some View {
        Text(load.resource.rawValue + " by container").font(.headline).accessibilityAddTraits(.isHeader)
    }

    private var subtitle: some View { Text("Share of server").font(.footnote).foregroundStyle(.secondary) }
}

private struct LoadBar: View {
    let load: ServerLoad
    let colors: ContainerColors
    let isSelected: Bool
    let select: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
        Button(action: select) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    layout {
                        Text(load.resource.rawValue).font(.subheadline.weight(.medium))
                        Text(load.containers.capacityText).font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text(load.percent.map(ReadingText.percent) ?? ReadingText.missing)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(load.percent.map { Severity(percent: $0).color } ?? .secondary)
                }
                bar
            }
            .padding(10)
            .background(Color.primary.opacity(isSelected ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityLabel(load.resource.rawValue + " load")
        .accessibilityValue(ReadingText.spokenUsage(load.percent, total: load.containers.capacityText))
        .accessibilityHint("Shows the containers in order of use")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("load-bar-" + load.resource.rawValue)
    }

    private var bar: some View {
        GeometryReader { space in
            HStack(spacing: 0) {
                ForEach(load.bar(colors), id: \.color) { part in
                    let width = part.fractionOfServer * space.size.width
                    part.color.color.frame(width: max(width - 1.5, 0)).frame(width: width, alignment: .leading)
                }
            }
        }
        .frame(height: 24)
        .background(Color.primary.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct LoadRow: View {
    let name: String
    let color: ContainerColors.Choice
    let use: ResourceUse
    var limitPercent: Double?
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var dot = 9.0
    @ScaledMetric(relativeTo: .subheadline) private var shareWidth = 42.0

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            RoundedRectangle(cornerRadius: dot / 3, style: .continuous).fill(color.color).frame(width: dot, height: dot)
                .accessibilityHidden(true)
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).foregroundStyle(color == .outside ? .secondary : .primary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : typeSize > .xLarge ? 2 : 1)
                    if let limitPercent { MemoryLimitLabel(percent: limitPercent) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(use.amountText).font(.footnote).foregroundStyle(.secondary)
                    Text(use.shareText).fontWeight(.semibold).foregroundStyle(color == .outside ? .secondary : .primary)
                        .frame(minWidth: typeSize.isAccessibilitySize ? 0 : shareWidth, alignment: .trailing)
                }
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6).layoutPriority(1)
            }
        }
        .font(.subheadline)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

private struct MemoryLimitLabel: View {
    let percent: Double

    var body: some View {
        Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(ReadingText.percent(percent)) of its memory limit")
            .font(.caption.weight(.medium)).foregroundStyle(Severity.critical.color)
            .accessibilityLabel(ReadingText.percent(percent) + " of its memory limit")
    }
}

struct MemoryLimitNotice: View {
    let containers: [ManagedContainer]

    var body: some View {
        NoticePanel(title: "Near the memory limit", icon: "exclamationmark.triangle.fill", severity: .critical, details: containers.compactMap { container in
            guard let percent = container.memoryLimitPercent, let limit = container.memoryLimitBytes else { return nil }
            return "\(container.name) uses \(ReadingText.percent(percent)) of its \(ReadingText.size(limit))."
        } + ["At the limit, Linux can stop a container."])
    }
}

struct TopContainers: View {
    let snapshot: Snapshot
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let top = snapshot.loads.compactMap(\.greatest), nearLimit = snapshot.containersNearMemoryLimit
        if !top.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
                    ForEach(top, id: \.use.resource) { item in line(item) }
                }
                if let first = nearLimit.first {
                    Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(nearLimit.count == 1 ? first.name + " is" : "\(nearLimit.count) containers are") near the memory limit")
                        .foregroundStyle(Severity.critical.color).lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .scaledFont(11.5, .medium)
            .padding(.horizontal, 4).padding(.top, 2)
        }
    }

    @ViewBuilder
    private func line(_ item: ServerLoad.Item) -> some View {
        let title = Text(item.use.resource.rawValue).foregroundStyle(.secondary)
        let name = Text(item.container.name).lineLimit(typeSize > .xLarge ? 2 : 1).frame(maxWidth: .infinity, alignment: .leading)
        let amount = Text(item.use.amountText).foregroundStyle(.secondary)
        let share = Text(item.use.shareText).fontWeight(.semibold)
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                title
                name
                HStack(spacing: 10) { amount; share }
            }
        } else {
            GridRow {
                title.fixedSize()
                name
                amount.fixedSize().gridColumnAlignment(.trailing)
                share.fixedSize().gridColumnAlignment(.trailing)
            }
        }
    }
}
