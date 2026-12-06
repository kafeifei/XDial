import SwiftUI

@main
struct XDialTVApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            TVRootView(store: store)
                .task {
                    if !store.isBootstrapped {
                        await store.bootstrap()
                    }
                }
        }
    }
}
