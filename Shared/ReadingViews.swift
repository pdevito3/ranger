import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    static let incoming = Color(light: 0x0B7A75, dark: 0x5CC8BE)
    static let outgoing = Color(light: 0x1F66D6, dark: 0x5292F2)

    static func distribution(_ osID: String?) -> Color {
        switch osID {
        case "debian": Color(light: 0xC4123F, dark: 0xCF2348)
        case "ubuntu": Color(light: 0xD9480F, dark: 0xE95420)
        default: Color(light: 0x4A6FA5, dark: 0x5B7DB8)
        }
    }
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

private struct ScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View { content.font(.system(size: size, weight: weight)) }
}

extension View {
    func scaledFont(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .caption2) -> some View {
        modifier(ScaledFont(size: size, weight: weight, relativeTo: style))
    }
}

struct CardGradient: View {
    let tint: Color
    var strength = 0.2

    var body: some View {
        ZStack {
            Color(light: 0xFCFCFE, dark: 0x0E121B)
            RadialGradient(stops: [(0, 1), (0.25, 0.62), (0.5, 0.3), (0.75, 0.12), (1, 0)].map {
                .init(color: tint.opacity(strength * $0.1), location: $0.0)
            }, center: .topLeading, startRadius: 0, endRadius: 230)
        }
    }
}

struct ServerIcon: View {
    let tint: Color
    @ScaledMetric private var size: CGFloat

    init(tint: Color, size: CGFloat = 40) {
        self.tint = tint
        _size = ScaledMetric(wrappedValue: size)
    }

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

struct HealthDot: View {
    let color: Color
    @ScaledMetric private var size: CGFloat

    init(color: Color, size: CGFloat = 6) {
        self.color = color
        _size = ScaledMetric(wrappedValue: size, relativeTo: .caption2)
    }

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + size / 6 }
            .accessibilityHidden(true)
    }
}

struct TemperatureLabel: View {
    let celsius: Double?
    let textSize: CGFloat

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "thermometer.medium")
            Text(celsius.map(ReadingText.temperature) ?? ReadingText.missing)
        }
        .scaledFont(textSize, .semibold).lineLimit(1).minimumScaleFactor(0.6)
        .foregroundStyle(celsius.map { Severity(celsius: $0).color } ?? .secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Temperature " + (celsius.map(ReadingText.temperature) ?? "unavailable"))
    }
}

struct PercentRing: View {
    let percent: Double?
    let textSize: CGFloat
    let textInset: CGFloat

    var body: some View {
        let color = percent.map { Severity(percent: $0).color } ?? .secondary
        RingShape(fraction: 1)
            .fill(color.opacity(0.22))
            .overlay {
                if let percent { RingShape(fraction: percent / 100).fill(color) }
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Text(percent.map(ReadingText.percent) ?? ReadingText.missing)
                    .scaledFont(textSize, .semibold).foregroundStyle(color)
                    .lineLimit(1).minimumScaleFactor(0.6).padding(textInset)
            }
    }
}

/// An arc that starts at the top and fills counterclockwise.
private struct RingShape: Shape {
    let fraction: Double

    func path(in rect: CGRect) -> Path {
        let width = rect.width * 0.095
        return Path { path in
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: (rect.width - width) / 2,
                        startAngle: .degrees(-90), endAngle: .degrees(-90 - 360 * min(max(fraction, 0), 1)), clockwise: true)
        }
        .strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

struct RateLines: View {
    let value: Throughput?
    let textSize: CGFloat
    var spacing: CGFloat = 3

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            line("arrow.down", value?.down, .incoming)
            line("arrow.up", value?.up, .outgoing)
        }
    }

    private func line(_ icon: String, _ amount: Double?, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(color)
            Text(amount.map(ReadingText.rate) ?? ReadingText.missing)
        }
        .scaledFont(textSize, .semibold).lineLimit(1)
    }
}
