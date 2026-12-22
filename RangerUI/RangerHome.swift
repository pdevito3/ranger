import SwiftUI

struct RangerHome: View {
    @AppStorage("ranger.appearance") private var appearance = "System"

    var body: some View {
        TabView {
            MetricsTab().tabItem { Label("Metrics", systemImage: "cpu") }
            ContainersTab().tabItem { Label("Containers", systemImage: "shippingbox") }
            NavigationStack { RangerSettings() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .tint(.action)
        .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
    }
}
