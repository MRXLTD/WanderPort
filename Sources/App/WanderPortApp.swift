import SwiftUI

@main
struct WanderPortApp: App {
    @StateObject private var state = AppState()

    init() { Theme.applyAppearance() }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(state)
                .tint(.wpBlue)
        }
    }
}
