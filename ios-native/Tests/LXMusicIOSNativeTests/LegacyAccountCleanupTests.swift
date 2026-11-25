import XCTest
@testable import LXMusicIOSNative

// FR-031/AC-031：账号能力整块下线后，启动一次性清理旧版本写入的账号凭据与账号会话存档。
// Keychain 在 Linux 测试机不可用，迁移逻辑经协议注入内存替身验证。
final class LegacyAccountCleanupTests: XCTestCase {
    /// 内存 Keychain 替身：预置遗留项、记录删除调用。
    private final class MemoryKeychain: AccountKeychainCleaning, @unchecked Sendable {
        private(set) var items: Set<String> = []
        private(set) var deleteCalls: [String] = []

        func seed(service: String, account: String) { items.insert("\(service):\(account)") }

        func delete(service: String, account: String) throws {
            deleteCalls.append("\(service):\(account)")
            items.remove("\(service):\(account)")
        }
    }

    private func makeArchiveURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyAccountCleanupTests").appendingPathComponent("account-v1.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func seededKeychain() -> MemoryKeychain {
        let keychain = MemoryKeychain()
        for account in LegacyAccountCleanup.legacyAccounts {
            keychain.seed(service: LegacyAccountCleanup.keychainService, account: account)
        }
        // 同 service 无关项（他功能共用 service 前缀的假想项）不应被动到。
        keychain.seed(service: "other.service", account: "qq")
        return keychain
    }

    func testPerformRemovesAllLegacyPlatformCredentials() {
        let keychain = seededKeychain()
        LegacyAccountCleanup.perform(keychain: keychain, archive: FileManager.default.temporaryDirectory)
        XCTAssertEqual(keychain.items, ["other.service:qq"])
        XCTAssertEqual(keychain.deleteCalls.count, LegacyAccountCleanup.legacyAccounts.count)
        for account in LegacyAccountCleanup.legacyAccounts {
            XCTAssertTrue(keychain.deleteCalls.contains("\(LegacyAccountCleanup.keychainService):\(account)"))
        }
    }

    func testPerformIsHarmlessWhenNoCredentialsExist() {
        let keychain = MemoryKeychain()
        LegacyAccountCleanup.perform(keychain: keychain, archive: FileManager.default.temporaryDirectory)
        XCTAssertTrue(keychain.items.isEmpty)
        XCTAssertEqual(keychain.deleteCalls.count, LegacyAccountCleanup.legacyAccounts.count)
        // 再次启动（重复调用）不报错、状态不变。
        LegacyAccountCleanup.perform(keychain: keychain, archive: FileManager.default.temporaryDirectory)
        XCTAssertTrue(keychain.items.isEmpty)
    }

    func testPerformDeletesLegacySessionArchive() throws {
        let archive = try makeArchiveURL()
        LegacyAccountCleanup.perform(keychain: MemoryKeychain(), archive: archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
    }

    func testPerformKeepsArchiveAbsentCaseSilent() throws {
        // 存档不存在时同样无害（幂等）。
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyAccountCleanupTests").appendingPathComponent("absent.json")
        LegacyAccountCleanup.perform(keychain: MemoryKeychain(), archive: archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
    }
}
