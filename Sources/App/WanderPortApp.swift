import SwiftUI
import BackgroundTasks

@main
struct WanderPortApp: App {
    @StateObject private var state = AppState()

    init() {
        Theme.applyAppearance()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: SigningManager.backgroundTaskID, using: nil) { task in
            let work = Task { @MainActor in
                let ok = await AppState.shared?.backgroundSigningRefresh() ?? false
                AppState.shared?.signing.scheduleBackgroundRefresh()
                task.setTaskCompleted(success: ok)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(state)
                .tint(.wpBlue)
                .preferredColorScheme(state.appearance.scheme)
        }
    }
}
