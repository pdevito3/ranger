import SwiftUI

extension Color {
    static let rangerGreen = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.49, green: 0.83, blue: 0.65, alpha: 1)
            : UIColor(red: 0.10, green: 0.39, blue: 0.27, alpha: 1)
    })
}

struct RangerHome: View {
    @EnvironmentObject private var fleet: FleetStore
    @AppStorage("ranger.appearance") private var appearance = "System"
    @State private var adding = false

    var body: some View {
        TabView {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        FleetSummary { adding = true }
                        if !fleet.hosts.isEmpty {
                            HStack {
                                Text("Servers").font(.title2.bold())
                                Spacer()
                                Button { adding = true } label: {
                                    Label("Add", systemImage: "plus")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                            }
                            ForEach(fleet.hosts) { host in
                                NavigationLink {
                                    HostDetails(hostID: host.id)
                                } label: {
                                    HostTile(host: host)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("Ranger")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { Task { await fleet.refresh() } } label: {
                            if fleet.refreshing.isEmpty { Image(systemName: "arrow.clockwise") }
                            else { ProgressView() }
                        }
                        .accessibilityLabel("Refresh servers")
                        .disabled(fleet.hosts.isEmpty || !fleet.refreshing.isEmpty)
                    }
                }
                .refreshable { await fleet.refresh() }
                .sheet(isPresented: $adding) { HostEditor(host: nil) }
            }
            .tabItem { Label("Fleet", systemImage: "square.stack.3d.up") }
            NavigationStack { RangerSettings() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .tint(.rangerGreen)
        .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
    }
}

private struct FleetSummary: View {
    @EnvironmentObject var fleet: FleetStore

    let add: () -> Void

    private var reporting: Int {
        fleet.hosts.filter { fleet.snapshots[$0.id]?.sample.isStale == false && fleet.errors[$0.id] == nil }.count
    }
    private var issues: Int {
        fleet.hosts.reduce(0) { total, host in
            let snapshot = fleet.snapshots[host.id]
            let connectionIssue = fleet.errors[host.id] != nil || snapshot?.sample.isStale == true
            return total + (snapshot?.alerts.count ?? 0) + (connectionIssue ? 1 : 0)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Label("FLEET OVERVIEW", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption.weight(.semibold)).tracking(1.4)
                .foregroundStyle(Color(red: 0.74, green: 0.88, blue: 0.79))
            if fleet.hosts.isEmpty {
                Text("Connect your first server")
                    .font(.system(.title, design: .rounded, weight: .bold))
                Text("Add a Ranger monitor to track server health, review temperature history and manage containers.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                Button(action: add) { Label("Add server", systemImage: "plus") }
                    .font(.subheadline.bold()).buttonStyle(.borderedProminent)
                    .tint(.white).foregroundStyle(Color(red: 0.06, green: 0.16, blue: 0.13))
            } else {
                Text(issues > 0 ? "Needs attention" : reporting == fleet.hosts.count ? "All systems clear" : "Awaiting readings")
                    .font(.system(.title, design: .rounded, weight: .bold))
                Divider().overlay(.white.opacity(0.3))
                HStack(spacing: 28) {
                    count(reporting, "Reporting")
                    count(issues, "Issues")
                    count(fleet.hosts.count, "Servers")
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background {
            ZStack {
                LinearGradient(colors: [Color(red: 0.06, green: 0.16, blue: 0.13), Color(red: 0.14, green: 0.31, blue: 0.23)], startPoint: .bottomLeading, endPoint: .topTrailing)
                Canvas { context, size in
                    for index in 0..<15 {
                        let shift = CGFloat(index) * 10
                        var path = Path()
                        path.move(to: CGPoint(x: size.width * 0.47 + shift, y: -9))
                        path.addCurve(to: CGPoint(x: size.width + 30, y: size.height * 0.84 - shift),
                                      control1: CGPoint(x: size.width * 0.74 + shift, y: size.height * 0.06),
                                      control2: CGPoint(x: size.width * 0.66 + shift, y: size.height * 0.72 - shift))
                        context.stroke(path, with: .color(.white.opacity(0.10)), lineWidth: 0.8)
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22))
    }
    private func count(_ number: Int, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(number, format: .number).font(.title2.monospacedDigit().bold())
            Text(title).font(.caption).foregroundStyle(.white.opacity(0.8))
        }
    }
}

private struct HostTile: View {
    @EnvironmentObject var fleet: FleetStore
    let host: Host

    var body: some View {
        let snapshot = fleet.snapshots[host.id]
        let offline = fleet.errors[host.id] != nil
        let alert = !(snapshot?.alerts.isEmpty ?? true)
        let stale = snapshot?.sample.isStale == true
        let status = offline ? "Unreachable" : snapshot == nil ? "Waiting" : stale ? "Stale sample" : alert ? "Alert" : "Reporting"
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.title3)
                    .foregroundStyle(Color.rangerGreen)
                    .frame(width: 43, height: 43)
                    .background(Color.rangerGreen.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text(host.name).font(.headline)
                    Text(host.url.host ?? host.url.absoluteString)
                        .font(.footnote.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
            Divider()
            HStack {
                Label(status, systemImage: offline || alert || stale ? "exclamationmark.circle.fill" : "circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(offline || alert || stale ? Color.orange : snapshot == nil ? .secondary : .rangerGreen)
                Spacer()
                if let temp = snapshot?.sample.temperature {
                    Label(temperatureString(temp), systemImage: "thermometer.medium")
                        .font(.subheadline.monospacedDigit())
                }
            }
        }
        .panel()
    }
}

extension View {
    func panel() -> some View {
        padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

func temperatureString(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...1))) + " °C"
}
