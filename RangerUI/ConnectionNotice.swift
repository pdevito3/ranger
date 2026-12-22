import SwiftUI

struct ConnectionNotice: View {
    @EnvironmentObject private var fleet: FleetStore
    let host: Host

    var body: some View {
        if let failure = fleet.errors[host.id] {
            NoticePanel(title: "Offline", icon: "wifi.exclamationmark", severity: .critical, details: [failure])
        } else if fleet.snapshots[host.id]?.sample.isStale == true {
            NoticePanel(title: "Stale readings", icon: "clock.badge.exclamationmark", severity: .elevated,
                        details: ["Refresh to check the server."])
        }
    }
}
