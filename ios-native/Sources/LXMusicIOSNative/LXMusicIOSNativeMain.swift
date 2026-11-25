#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI

@main
struct LXMusicIOSNativeMainApp: SwiftUI.App {
    var body: some Scene {
        WindowGroup {
            MusicAppView()
        }
    }
}
#endif
