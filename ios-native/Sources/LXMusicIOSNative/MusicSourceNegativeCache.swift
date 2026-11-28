import Foundation

/// 播放会话级（条目, 音源）失败负缓存（FR-005/BR-003）：内存态、不落盘。
/// 作用域 = 一次播放链路（点播/自动切歌发起的 play，含其换站与恢复路径）；
/// 显式新播放重置。跳过决策以可选参数注入 MusicScriptStore，不改变其池序/降档/预算语义。
@MainActor
final class MusicSourceNegativeCache {
    private var failed: Set<String> = []

    private static func key(itemID: String, sourceID: UUID) -> String {
        "\(itemID)|\(sourceID.uuidString)"
    }

    /// 该（条目, 音源）组合在本次播放内是否已失败。
    func hasFailed(itemID: String, sourceID: UUID) -> Bool {
        failed.contains(Self.key(itemID: itemID, sourceID: sourceID))
    }

    /// 记录一次失败组合；成功组合永不入缓存（同播放内可复用）。
    func record(itemID: String, sourceID: UUID) {
        failed.insert(Self.key(itemID: itemID, sourceID: sourceID))
    }

    /// 显式新播放：清空（负缓存仅会话内，不落盘）。
    func reset() {
        failed.removeAll()
    }
}
