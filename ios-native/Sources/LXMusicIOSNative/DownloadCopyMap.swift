import Foundation

/// FR-016：全应用下载→添加文案映射（一次成形、集中管理；UI 任务查表使用）。
enum DownloadCopyMap {
    static let pairs: [String: String] = [
        "下载歌曲": "添加到资料库",
        "下载": "添加到资料库",
        "继续下载": "继续添加",
        "重试下载": "重试添加",
        "待下载": "待添加",
        "已下载": "已添加",
        "下载失败": "添加失败",
        "下载音质": "添加音质",
    ]

    /// 「正在下载 x/y 首」→「正在添加 x/y 首」。
    static func progress(added: Int, total: Int) -> String { "正在添加 \(added)/\(total) 首" }

    /// 「有 N 首下载失败，可在下方单曲行重试。」→「有 N 首添加失败，可在下方单曲行重试。」。
    static func failureSummary(_ count: Int) -> String { "有 \(count) 首添加失败，可在下方单曲行重试。" }

    /// 白名单（AC-020）：资料库分区标题（Apple Music 官方术语）保留不改；
    /// grep 收口（T8）时必须跳过这些标题。
    static let preservedSectionTitles: Set<String> = ["已下载"]
}
