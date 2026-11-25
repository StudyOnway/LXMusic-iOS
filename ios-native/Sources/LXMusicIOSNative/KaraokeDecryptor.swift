import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import LXUserApiEngine

// MARK: - 字级歌词密文解密（FR-033 原生直连取链后半段，2026-11-22 端点实测取证）

/// 字级歌词解密纯函数（Foundation-only，Linux 可测）：
/// - QQ qrc：回包 `data.lyric`（大写 hex）→ 变体 3DES-ECB → zlib inflate → UTF-8 XML
///   （解析见 KaraokeLyrics.parse(qrc:)）。变体 = DES-EDE 结构、置换/密钥表非标准（与
///   标准 DES 不兼容）；直接采用 MIT 授权的 WXRIW/QQMusicDecoder C# 实现的 C 移植。
///   原始版权、许可及固定来源见 LICENSES/QQMusicDecoder-MIT.txt 与 LXQQMusicDES.c。
/// - 酷狗 krc：base64 解码二进制（"krc1" 魔数 4 字节 + 密文）→ 16 字节循环异或 →
///   zlib inflate → UTF-8 kwlrc（解析见 KaraokeLyrics.parse(kwlrc:)）。
enum KaraokeDecryptor {
    /// QQ qrc 明文 XML；hex/块长/密文形态异常一律 nil（上层按解析失败回退逐行）。
    static func qqQrc(_ hex: String) -> String? {
        guard let cipher = tripleDesDecrypt(hex) else { return nil }
        return inflate(cipher)
    }

    /// 变体 3DES-ECB 解密（hex 密文 → 明文字节）。`D(K3)→E(K2)→D(K1)`，块长非 8 倍数
    /// 返回 nil。
    static func tripleDesDecrypt(_ hex: String) -> Data? {
        guard let cipher = hexData(hex), !cipher.isEmpty, cipher.count % 8 == 0 else { return nil }
        var plain = Data(count: cipher.count)
        let success = plain.withUnsafeMutableBytes { output in
            cipher.withUnsafeBytes { input in
                LXQQMusicDecrypt(input.bindMemory(to: UInt8.self).baseAddress, cipher.count,
                                 output.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return success ? plain : nil
    }

    /// 酷狗 krc 明文（kwlrc）；魔数缺失或 zlib 流异常 nil。
    static func kugouKrc(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count > 4, Array(bytes[0..<4]) == Array("krc1".utf8) else { return nil }
        let key = kugouKey
        let decrypted = (4..<bytes.count).map { bytes[$0] ^ key[($0 - 4) % key.count] }
        return inflate(Data(decrypted))
    }

    // KRC 格式的固定 XOR 掩码；不是用户凭据。
    private static let kugouKey: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
                                            0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69]

    /// 大小写不敏感 hex → 字节；含非 hex 字符或半字节 nil。
    private static func hexData(_ hex: String) -> Data? {
        let characters = Array(hex.utf8)
        guard !characters.isEmpty, characters.count % 2 == 0 else { return nil }
        func nibble(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
        var data = Data(); data.reserveCapacity(characters.count / 2)
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let high = nibble(characters[index]), let low = nibble(characters[index + 1]) else { return nil }
            data.append(high << 4 | low)
        }
        return data
    }

    /// zlib inflate（LXUserApiZlib 桥，语义 = node zlib.inflate）→ UTF-8；失败 nil。
    private static func inflate(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        var output: UnsafeMutablePointer<UInt8>? = nil
        var length: Int64 = 0
        let status = data.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            return LXUserApiZlibInflate(base.assumingMemoryBound(to: UInt8.self), Int64(data.count), &output, &length)
        }
        guard status == 0, let bytes = output, length > 0 else {
            if let pointer = output { free(pointer) }
            return nil
        }
        defer { free(bytes) }
        return String(bytes: UnsafeBufferPointer(start: bytes, count: Int(length)), encoding: .utf8)
    }
}
