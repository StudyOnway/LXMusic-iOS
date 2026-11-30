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

    func testFailureRecoveryLandsFromStartAndExhaustionKeepsBreakpoint() {
        // BR-006（am-streaming T5）：预算机发放自动恢复动作（重取/换源）即从头播放
        // ——断点清空，落点按 0 起；恢复穷尽保留断点，供报错后手动重试续播。
        XCTAssertNil(MusicPlaybackRecovery.landingResume(breakpoint: 37.5, action: .reload))
        XCTAssertNil(MusicPlaybackRecovery.landingResume(breakpoint: 37.5, action: .switchSource))
        XCTAssertEqual(MusicPlaybackRecovery.landingResume(breakpoint: 37.5, action: nil), 37.5)
    }
}
