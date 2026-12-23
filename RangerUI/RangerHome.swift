import SwiftUI

struct RangerHome: View {
    @AppStorage("ranger.appearance") private var appearance = "System"

    var body: some View {
        TabView {
            MetricsTab().tabItem { Label("Metrics", systemImage: "cpu").environment(\.symbolVariants, .none) }
            ContainersTab().tabItem { Label("Containers", systemImage: "shippingbox").environment(\.symbolVariants, .none) }
            NavigationStack { RangerSettings() }
                .tabItem { Label("Settings", systemImage: "gearshape").environment(\.symbolVariants, .none) }
        }
        .tint(.action)
        .showsContainerFailures()
        .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
    }
}
