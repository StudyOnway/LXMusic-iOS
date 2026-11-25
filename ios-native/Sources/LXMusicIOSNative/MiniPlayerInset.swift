#if canImport(UIKit)
import SwiftUI

/// 迷你播放器逐屏 inset：由各屏根部（含 push 进入的榜单/歌单等二级页）调用 `.miniPlayerInset()`。
/// 不再挂在 NavigationView/tab 根上——那会让 push 页拿不到迷你条。
/// 内容与播放条分别分组；源码声明次序本身不保证 VoiceOver 导航顺序。
struct MiniPlayerInsetModifier: ViewModifier {
    @EnvironmentObject var session: MusicSession

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .contain)
            .accessibilitySortPriority(1)
            .safeAreaInset(edge: .bottom, spacing: 0) {
            if session.pending != nil || session.playing != nil {
                MusicMiniPlayer(session: session, player: session.player)
                    .accessibilitySortPriority(0)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

extension View {
    func miniPlayerInset() -> some View { modifier(MiniPlayerInsetModifier()) }
}
#endif
