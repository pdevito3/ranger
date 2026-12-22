import SwiftUI

struct RangerHome: View {
    @AppStorage("ranger.appearance") private var appearance = "System"

    var body: some View {
        TabView {
            MetricsTab().tabItem { Label("Metrics", systemImage: "cpu") }
            NavigationStack { RangerSettings() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
    }
}
