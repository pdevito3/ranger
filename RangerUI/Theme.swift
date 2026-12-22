import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    static let page = Color(uiColor: .systemGroupedBackground)
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    static let action = Color(light: 0x1F66D6, dark: 0x3F82F7)
    static let incoming = Color(light: 0x0B7A75, dark: 0x5CC8BE)
    static let outgoing = Color(light: 0x1F66D6, dark: 0x5292F2)
}

extension Severity {
    var color: Color {
        switch self {
        case .normal: Color(light: 0x1E7F3C, dark: 0x64CA76)
        case .elevated: Color(light: 0xB45C00, dark: 0xF09C46)
        case .critical: Color(light: 0xC8202E, dark: 0xEB5454)
        }
    }
}

extension WidgetHostSummary.Health {
    var severity: Severity? {
        switch self {
        case .unknown: nil
        case .healthy: .normal
        case .alert, .stale: .elevated
        case .offline: .critical
        }
    }

    /// Offline and stale servers keep their last readings on screen, dimmed.
    var isCurrent: Bool { self == .healthy || self == .alert }

    func label(alertCount: Int) -> String {
        switch self {
        case .unknown: "Waiting"
        case .healthy: "Online"
        case .alert: alertCount == 1 ? "1 alert" : "\(alertCount) alerts"
        case .stale: "Stale"
        case .offline: "Offline"
        }
    }
}

extension SystemInfo? {
    var tint: Color {
        switch self?.osID {
        case "debian": Color(light: 0xC4123F, dark: 0xCF2348)
        case "ubuntu": Color(light: 0xD9480F, dark: 0xE95420)
        default: Color(light: 0x4A6FA5, dark: 0x5B7DB8)
        }
    }
}

private struct ScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View { content.font(.system(size: size, weight: weight)) }
}

private struct CardSurface: ViewModifier {
    let tint: Color
    let strength: Double
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape.fill(Color(light: 0xFCFCFE, dark: 0x0E121B))
                shape.fill(RadialGradient(stops: [(0, 1), (0.25, 0.62), (0.5, 0.3), (0.75, 0.12), (1, 0)].map {
                    .init(color: tint.opacity(strength * $0.1), location: $0.0)
                }, center: .topLeading, startRadius: 0, endRadius: 230))
            }
            .overlay { shape.strokeBorder(Color.primary.opacity(0.11), lineWidth: 1) }
            .contentShape(shape)
    }
}

extension View {
    func scaledFont(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .caption2) -> some View {
        modifier(ScaledFont(size: size, weight: weight, relativeTo: style))
    }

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

struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct ServerIcon: View {
    let tint: Color
    @ScaledMetric private var size: CGFloat = 40

    var body: some View {
        Image(systemName: "server.rack")
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.24), in: Circle())
            .overlay { Circle().strokeBorder(tint.opacity(0.3), lineWidth: 1) }
            .accessibilityHidden(true)
    }
}

/// Sits at the middle of the first line of text beside it.
struct HealthDot: View {
    let color: Color
    @ScaledMetric(relativeTo: .caption2) private var size: CGFloat = 6

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + size / 6 }
            .accessibilityHidden(true)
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
