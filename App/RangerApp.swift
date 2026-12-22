import BackgroundTasks
import SwiftUI

@main
struct RangerApp: App {
    @StateObject private var store = FleetStore()
    @Environment(\.scenePhase) private var phase
    private let refreshID = "com.paul.ranger.refresh"

    var body: some Scene {
        WindowGroup {
            RangerHome().environmentObject(store)
                .task(id: phase) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        await store.refresh()
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
        }
        .onChange(of: phase) { _, next in
            if next == .background { schedule() }
        }
        .backgroundTask(.appRefresh(refreshID)) {
            await schedule()
            await store.refresh()
            await store.finishDeliveries()
        }
    }

    private func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
