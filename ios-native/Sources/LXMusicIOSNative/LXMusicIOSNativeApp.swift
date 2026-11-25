#if canImport(SwiftUI)
import SwiftUI

public struct LXMusicNativeHarnessView: View {
    private let model: AccessibleMusicModel

    public init() {
        model = AccessibleMusicModel(service: UnavailableNativeMusicService())
    }

    public var body: some View {
        AccessibleMusicRootView(model: model)
    }
}
#endif
