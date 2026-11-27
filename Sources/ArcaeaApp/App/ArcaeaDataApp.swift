import ArcaeaCore
import SwiftUI

/// Entry point for the ArcaeaData iOS application.
@main
struct ArcaeaDataApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                .tint(Ink.color(Ink.primary))
        }
    }
}
