import SwiftUI

struct MetricsTab: View {
    @EnvironmentObject private var fleet: FleetStore
    @State private var adding = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(fleet.hosts) { host in
                        NavigationLink {
                            HostDetails(hostID: host.id)
                        } label: {
                            ServerCard(host: host, isLink: true)
                        }
                        .buttonStyle(CardButtonStyle())
                        .accessibilityIdentifier("server-card-" + host.name)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            .background(Color.page)
            .overlay {
                if fleet.hosts.isEmpty {
                    ContentUnavailableView {
                        Label("No servers", systemImage: "server.rack")
                    } description: {
                        Text("Add a server over SSH to see its health on this iPhone.")
                    } actions: {
                        Button("Add server") { adding = true }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("add-first-server")
                    }
                }
            }
            .pullToRefresh { await fleet.refresh() }
            .navigationTitle("Metrics")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus.app") }
                        .accessibilityLabel("Add server")
                        .accessibilityIdentifier("add-server")
                }
            }
            .sheet(isPresented: $adding) { HostEditor(host: nil) }
        }
    }
}
