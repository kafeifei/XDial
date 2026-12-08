import SwiftUI

@main
struct XDialIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            IOSRootView(store: store)
                .task {
                    if !store.isBootstrapped {
                        await store.bootstrap()
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        Task { await store.handleScenePhase(isActive: true) }
                    } else if newPhase == .background {
                        Task { await store.handleScenePhase(isActive: false) }
                    }
                }
        }
    }
}
