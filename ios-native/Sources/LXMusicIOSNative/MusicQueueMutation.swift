import Foundation

/// 待播队列编辑纯逻辑（T4，离线可测）：移除/重排/清空只产出新数组、绝不返回「缺活跃曲目」
/// 的结果，调用方（MusicSession）照单全收即可保证当前播放不中断——播放按曲目身份
/// （playing.id → firstIndex）定位，下标在编辑后自然校正，无需额外修正步骤。
/// activeID 为当前（或载入中）曲目的 id；传 nil 表示无播放，编辑无保护对象。
/// 返回 nil 表示操作无效（索引越界/试图移除活跃曲目），调用方原样保留队列。
enum MusicQueueMutation {
    /// 移除 index 处曲目；index 正是活跃曲目时拒绝（播放中的曲目不提供移除）。
    static func removing(_ queue: [CatalogItem], at index: Int, activeID: String?) -> [CatalogItem]? {
        guard queue.indices.contains(index) else { return nil }
        if let activeID, queue[index].id == activeID { return nil }
        var updated = queue
        updated.remove(at: index)
        return updated
    }

    /// 按 SwiftUI onMove / Array.move(fromOffsets:toOffset:) 语义重排；
    /// move 不删元素，活跃曲目必被保留（被跨过甚至被拖动都安全：播放不中断）。
    /// 就地实现（Foundation-only）：Array.move 是 SwiftUI 扩展，Linux 测试不可用。
    static func reordered(_ queue: [CatalogItem], from offsets: IndexSet, to destination: Int, activeID: String?) -> [CatalogItem]? {
        guard !offsets.isEmpty, offsets.allSatisfy({ queue.indices.contains($0) }),
              (0...queue.count).contains(destination) else { return nil }
        var updated = queue
        let moving = offsets.map { queue[$0] }
        for offset in offsets.sorted(by: >) { updated.remove(at: offset) }
        // 目标位按原坐标计：扣除被移走且位于目标之前的元素数即插入下标。
        updated.insert(contentsOf: moving, at: destination - offsets.filter { $0 < destination }.count)
        return updated
    }

    /// 清空至仅剩活跃曲目（「清空后仅剩当前曲目」）；无活跃曲目（或不在队列中）则清成空队列。
    static func cleared(_ queue: [CatalogItem], activeID: String?) -> [CatalogItem] {
        guard let activeID, let active = queue.first(where: { $0.id == activeID }) else { return [] }
        return [active]
    }
}
