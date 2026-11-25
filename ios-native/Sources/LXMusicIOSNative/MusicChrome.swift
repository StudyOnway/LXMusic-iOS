#if canImport(UIKit)
import SwiftUI

/// 迷你播放器表面样式：高对比/降透明降级为实底+分隔线，其余走 iOS 26 玻璃材质。
struct MusicMiniPlayerSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(uiColor: .secondarySystemBackground))
                .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 8).padding(.vertical, 4)
        } else {
            content.background(.regularMaterial)
                .overlay(alignment: .top) { Divider().accessibilityHidden(true) }
        }
    }
}
#endif
