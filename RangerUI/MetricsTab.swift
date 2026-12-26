import SwiftUI

struct MetricsTab: View {
    @EnvironmentObject private var fleet: FleetStore
    @State private var adding = false
    @State private var path: [UUID]

    init(opening server: UUID?) { _path = State(initialValue: server.map { [$0] } ?? []) }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(fleet.hosts) { host in
                        NavigationLink(value: host.id) {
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
            .navigationDestination(for: UUID.self) { HostDetails(hostID: $0) }
            .sheet(isPresented: $adding) { HostEditor(host: nil) }
        }
    }
}
