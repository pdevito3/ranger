import SwiftUI

/// One tap on an alert. A second tap for the same server is a new visit.
struct ServerVisit: Hashable {
    let server: UUID
    private let tap = UUID()

    init(server: UUID) { self.server = server }
}

struct RangerHome: View {
    @EnvironmentObject private var fleet: FleetStore
    @AppStorage("ranger.appearance") private var appearance = "System"
    @State private var tab = Tab.metrics

    private enum Tab { case metrics, containers, settings }

    var body: some View {
        TabView(selection: $tab) {
            MetricsTab(opening: fleet.visit?.server).tag(Tab.metrics)
                .tabItem { Label("Metrics", systemImage: "cpu").environment(\.symbolVariants, .none) }
            ContainersTab().tag(Tab.containers)
                .tabItem { Label("Containers", systemImage: "shippingbox").environment(\.symbolVariants, .none) }
            NavigationStack { RangerSettings() }.tag(Tab.settings)
                .tabItem { Label("Settings", systemImage: "gearshape").environment(\.symbolVariants, .none) }
        }
        // New tabs also close each page and sheet that was open.
        .id(fleet.visit)
        .onChange(of: fleet.visit) { tab = .metrics }
        .tint(.action)
        .showsCommandFailures()
        .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
    }
}
