import BackgroundTasks
import SwiftUI

@main
struct RangerApp: App {
    @StateObject private var store = FleetStore()
    @Environment(\.scenePhase) private var phase
    private let refreshID = "com.paul.ranger.refresh"

    init() { LogExport.removeFiles() }

    var body: some Scene {
        WindowGroup {
            RangerHome().environmentObject(store)
        }
        .onChange(of: phase, initial: true) { _, next in
            switch next {
            case .active: store.startLive()
            case .background:
                store.stopLive()
                schedule()
            default: break
            }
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
