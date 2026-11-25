import XCTest
@testable import LXMusicIOSNative

/// FR-016 全表断言（AC-020）：每条旧下载文案映射到新「添加」文案；
/// 资料库分区标题「已下载」在白名单内保留（映射表不承载分区标题语义）。
final class DownloadCopyMapTests: XCTestCase {
    func testAllFixedPairsMapDownloadToAdd() {
        XCTAssertEqual(DownloadCopyMap.pairs, [
            "下载歌曲": "添加到资料库",
            "下载": "添加到资料库",
            "继续下载": "继续添加",
            "重试下载": "重试添加",
            "待下载": "待添加",
            "已下载": "已添加",
            "下载失败": "添加失败",
            "下载音质": "添加音质",
        ])
    }

    func testAllMappedValuesUseAddWording() {
        for value in DownloadCopyMap.pairs.values {
            XCTAssertTrue(value.contains("添加"), "映射值「\(value)」未使用「添加」词表")
        }
    }

    func testProgressAndFailureTemplates() {
        XCTAssertEqual(DownloadCopyMap.progress(added: 3, total: 12), "正在添加 3/12 首")
        XCTAssertEqual(DownloadCopyMap.failureSummary(2), "有 2 首添加失败，可在下方单曲行重试。")
    }

    func testLibrarySectionTitleIsPreservedWhitelist() {
        XCTAssertEqual(DownloadCopyMap.preservedSectionTitles, ["已下载"])
        // FR-016 状态词「已下载」→「已添加」仍然成立；白名单只豁免资料库分区标题语境。
        XCTAssertEqual(DownloadCopyMap.pairs["已下载"], "已添加")
    }
}
