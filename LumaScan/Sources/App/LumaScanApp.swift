import SwiftUI

@main
struct LumaScanApp: App {
    @StateObject private var store = ScanStore()
    @StateObject private var preferences = ScanPreferences()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(preferences)
                .preferredColorScheme(.light)
        }
    }
}
