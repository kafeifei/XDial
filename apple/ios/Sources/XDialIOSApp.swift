import SwiftUI

@main
struct XDialIOSApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            IOSRootView(store: store)
                .task {
                    if !store.isBootstrapped {
                        await store.bootstrap()
                    }
                }
        }
    }
}
