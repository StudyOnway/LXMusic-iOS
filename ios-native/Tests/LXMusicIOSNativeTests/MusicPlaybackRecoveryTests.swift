import XCTest
@testable import LXMusicIOSNative

final class MusicPlaybackRecoveryTests: XCTestCase {
    func testFreshAddressGetsOneReloadAndOneOptionalSwitch() {
        var recovery = MusicPlaybackRecovery()
        XCTAssertEqual(recovery.next(isLocal: false, isShared: false, allowSwitch: true), .reload)
        XCTAssertEqual(recovery.next(isLocal: false, isShared: false, allowSwitch: true), .switchSource)
        XCTAssertNil(recovery.next(isLocal: false, isShared: false, allowSwitch: true))
    }

    func testDisablingSwitchStillAllowsReloadAndResolutionFallbackConsumesSwitchBudget() {
        var recovery = MusicPlaybackRecovery()
        XCTAssertEqual(recovery.next(isLocal: false, isShared: false, allowSwitch: false), .reload)
        XCTAssertNil(recovery.next(isLocal: false, isShared: false, allowSwitch: false))
        recovery.didSwitchSource()
        XCTAssertNil(recovery.next(isLocal: false, isShared: false, allowSwitch: true))
    }

    func testLocalAndSharedResourcesDoNotUseScriptRecovery() {
        var recovery = MusicPlaybackRecovery()
        XCTAssertNil(recovery.next(isLocal: true, isShared: false, allowSwitch: true))
        XCTAssertNil(recovery.next(isLocal: false, isShared: true, allowSwitch: true))
        XCTAssertEqual(recovery.next(isLocal: false, isShared: false, allowSwitch: true), .reload)
    }
}
