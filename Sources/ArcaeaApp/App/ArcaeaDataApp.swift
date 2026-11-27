import ArcaeaCore
import SwiftUI

/// Entry point for the ArcaeaData iOS application.
@main
@MainActor
struct ArcaeaDataApp: App {
    @StateObject private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .tint(Ink.color(Ink.primary))
                .task { @MainActor in store.load() }
        }
    }
}
