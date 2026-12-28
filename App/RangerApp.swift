import BackgroundTasks
import SwiftUI

@main
struct RangerApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.scenePhase) private var phase
    private let refreshID = "com.paul.ranger.refresh"
    private var store: FleetStore { delegate.store }

    init() { LogExport.removeFiles() }

    var body: some Scene {
        WindowGroup {
            RangerHome().environmentObject(store).environmentObject(store.alertRegistrar)
        }
        .onChange(of: phase, initial: true) { _, next in
            switch next {
            case .active: store.startLive()
            case .background:
                store.stopLive()
                schedule()
                #if targetEnvironment(simulator) && DEBUG
                if SimulatorStandIn.token != nil { Task { await refreshInBackground() } }
                #endif
            default: break
            }
        }
        .backgroundTask(.appRefresh(refreshID)) {
            await schedule()
            await refreshInBackground()
        }
    }

    private func refreshInBackground() async {
        store.alertRegistrar.allowNewAttempts()
        await store.refresh()
        await store.alertRegistrar.finishRegistrations()
        await store.finishHistoryReads()
        await store.finishDeliveries()
    }

    private func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
