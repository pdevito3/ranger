import SwiftUI

extension Color {
    static let page = Color(uiColor: .systemGroupedBackground)
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    static let action = Color(light: 0x1F66D6, dark: 0x3F82F7)
}

extension SystemInfo? {
    var tint: Color { .distribution(self?.osID) }
}

private struct CardSurface: ViewModifier {
    let tint: Color
    let strength: Double
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background { CardGradient(tint: tint, strength: strength).clipShape(shape) }
            .overlay { shape.strokeBorder(Color.primary.opacity(0.11), lineWidth: 1) }
            .contentShape(shape)
    }
}

extension View {
    func cardSurface(tint: Color, strength: Double = 0.2, radius: CGFloat = 18) -> some View {
        modifier(CardSurface(tint: tint, strength: strength, radius: radius))
    }

    func tile(radius: CGFloat = 11) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Color.primary.opacity(0.05), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 1) }
    }

    func panel(radius: CGFloat = 24) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// iOS saves an image of the screen for the app switcher, and logs and compose files can hold secrets.
private struct CoverOutsideApp: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.overlay { if scenePhase != .active { Color.page.ignoresSafeArea() } }
    }
}

extension View {
    func coveredOutsideApp() -> some View { modifier(CoverOutsideApp()) }
}

struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct NoticePanel: View {
    let title: String
    let icon: String
    let severity: Severity
    var details: [String] = []
    @ScaledMetric(relativeTo: .body) private var iconWidth = 24.0

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(severity.color).frame(width: iconWidth).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                ForEach(details, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .padding(14)
        .panel(radius: 18)
    }
}

struct PillRow<Selection: Hashable, Pills: View>: View {
    let selection: Selection
    @ViewBuilder let pills: Pills

    var body: some View {
        ScrollViewReader { row in
            ScrollView(.horizontal) { HStack(spacing: 8) { pills } }
                .scrollIndicators(.hidden)
                .onChange(of: selection) { withAnimation { row.scrollTo(selection, anchor: .center) } }
        }
    }
}

struct SelectionPill: View {
    let title: String
    var count: Int?
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 6) {
                Text(title)
                if let count {
                    Text(count, format: .number)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(isSelected ? Color.white.opacity(0.22) : Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : .primary)
            .background(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.panel), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(isSelected ? 0 : 0.1), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
