import SwiftUI

@main
struct RedlanderApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(store)
                .onOpenURL { url in
                    store.handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        store.refreshDeviceIdentityAndBootstrap()
                        Task {
                            await store.reconnectIfNeeded()
                        }
                    }
                }
        }
    }
}
