import SwiftUI

struct ServerAlertsRow: View {
    @EnvironmentObject private var fleet: FleetStore
    @EnvironmentObject private var registrar: AlertRegistrar
    @Environment(\.dynamicTypeSize) private var size
    let host: Host

    var body: some View {
        let alerts = fleet.serverAlerts(of: host)
        Group {
            // Large text wraps below the icon of a label, so there the state is below the label.
            if size.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Label { Text(host.name) } icon: { icon(of: alerts) }
                    state(alerts)
                }
            } else {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(host.name)
                        state(alerts)
                    }
                } icon: { icon(of: alerts) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("server-alerts-" + host.name)
    }

    private func icon(of alerts: ServerAlerts) -> some View {
        Image(systemName: alerts.icon).foregroundStyle(alerts.severity?.color ?? .secondary)
    }

    @ViewBuilder
    private func state(_ alerts: ServerAlerts) -> some View {
        Text(alerts.title).font(.subheadline).foregroundStyle(.secondary)
        ForEach(alerts.details, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
        switch alerts {
        case .failed, .refused: Button("Try again") { fleet.turnOnAlerts(of: host) }.buttonStyle(ServerAlertsButton())
        case .senderRemoved: Button("Stop checking for it") { registrar.forget(host) }.buttonStyle(ServerAlertsButton())
        default: EmptyView()
        }
    }
}

private struct ServerAlertsButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.medium)).foregroundStyle(.tint)
            .padding(.vertical, 6).contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

private extension ServerAlerts {
    var icon: String {
        switch self {
        case .on: "bell.fill"
        case .noSender, .notificationsOff: "bell.slash"
        case .turningOn: "bell"
        case .senderStopped, .senderRemoved, .failed, .refused: "exclamationmark.triangle.fill"
        }
    }
}
