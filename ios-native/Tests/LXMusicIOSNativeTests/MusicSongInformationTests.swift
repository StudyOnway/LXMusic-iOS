import XCTest
@testable import LXMusicIOSNative

final class MusicSongInformationTests: XCTestCase {
    func testInformationPreservesParametersWithoutInventingMissingMetadata() {
        let item = CatalogItem(site: .am, kind: .song, key: "1", title: "Song",
                               fields: ["isrc": "TEST001", "interval": "03:45", "recordLabel": " \n "])
        let values = Dictionary(uniqueKeysWithValues: MusicSongInformation.parameters(item).map { ($0.name, $0.value) })
        XCTAssertEqual(values["ISRC"], "TEST001")
        XCTAssertEqual(values["时长"], "03:45")
        XCTAssertNil(values["唱片公司"])
        XCTAssertNil(values["发行日期"])
    }
}
