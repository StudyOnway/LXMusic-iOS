import Foundation
#if canImport(Darwin)
import Security
#endif

/// 旧版账号凭据 Keychain 访问协议（FR-031 一次性清理）。
/// 真机走 Security 框架；Linux 单测注入内存替身（账号能力已整块下线，仅清理入口存活）。
protocol AccountKeychainCleaning: Sendable {
    /// 删除 service+account 定位的通用密码项；项不存在视为成功（幂等）。
    func delete(service: String, account: String) throws
}

/// 清理路径的 Keychain 操作错误（仅真机可产生）。
enum AccountCleanupError: Error, Equatable {
    case status(Int32)
}

#if canImport(Darwin)
/// Security 框架实现：按 service+account 删除 kSecClassGenericPassword 项。
/// 键名与已下线的 MusicAccountCredentialStore 完全一致（service 固定、account=平台 rawValue）。
struct SecurityAccountKeychainCleaner: AccountKeychainCleaning {
    func delete(service: String, account: String) throws {
        let query = [kSecClass as String: kSecClassGenericPassword,
                     kSecAttrService as String: service,
                     kSecAttrAccount as String: account] as CFDictionary
        let status = SecItemDelete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AccountCleanupError.status(status)
        }
    }
}
#endif

/// 账号能力下线（FR-031）的一次性清理：删除旧版本写入 Keychain 的四平台账号凭据
/// 与沙盒中的账号会话存档。幂等——无凭据/无存档时为无害空操作，可每次启动调用。
enum LegacyAccountCleanup {
    /// 旧凭据 Keychain service（与下线前的 MusicAccountCredentialStore 固定值一致）。
    static let keychainService = "LXMusic.account"
    /// 旧凭据 Keychain account 键 = 原四平台 rawValue（qq/kuwo/kugou/netease）。
    static let legacyAccounts = ["qq", "kuwo", "kugou", "netease"]
    /// 旧账号会话存档默认路径（与下线前的 AccountSessionStore 默认文件一致）。
    static var legacyArchiveURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LXMusic/account-v1.json")
    }

    /// 启动时调用一次：清空四平台 Keychain 凭据并删除账号会话存档。
    /// 单项失败不中断其余项（尽力清理，残留项下次启动重试）。
    static func perform(keychain: any AccountKeychainCleaning, archive: URL = LegacyAccountCleanup.legacyArchiveURL) {
        for account in legacyAccounts {
            try? keychain.delete(service: keychainService, account: account)
        }
        try? FileManager.default.removeItem(at: archive)
    }
}
