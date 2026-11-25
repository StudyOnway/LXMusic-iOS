#if canImport(UIKit)
import UIKit

// MARK: 共享专辑（FR-011/AC-016，T8）：MusicSession 侧辅助以跨文件 extension 承载，
// 与 shareSong（MusicShareClipboard.swift，T2 模式）共用同一去重状态与播报惯例。

extension MusicSession {
    /// 共享专辑：生成逐字专辑口令（提示语+《专辑名》-艺人+lxmusic://album 链接）写入
    /// 剪贴板；本会话内同一口令免提示（BR-002，markGenerated 指纹=CatalogItem.id）。
    /// 反馈沿用应用现有成功播报惯例（VoiceOver 可达）。
    func shareAlbum(_ item: CatalogItem) {
        guard let token = AlbumTokenLink(item: item) else { return }
        UIPasteboard.general.string = token.text
        shareDedupe.markGenerated(token.fingerprint)
        SystemAccessibilityAnnouncer().announce("口令已复制")
    }
}
#endif
