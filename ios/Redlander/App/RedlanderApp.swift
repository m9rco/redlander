import SwiftUI

@main
struct RedlanderApp: App {
    @StateObject private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(store)
                .onOpenURL { url in
                    store.handleIncomingURL(url)
                }
        }
    }
}
