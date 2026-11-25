import Foundation

// Same request signature as src/utils/musicSdk/tx/utils/crypto.js; hashes the exact transmitted body.
enum CatalogQQSigning {
    static func sign(_ body: Data) -> String {
        let digest = sha1(body)
        let hex = Array(digest.map { String(format: "%02x", $0) }.joined())
        func pick(_ indexes: [Int]) -> String { String(indexes.compactMap { hex.indices.contains($0) ? hex[$0] : nil }) }
        let scramble: [UInt8] = [89, 39, 179, 150, 218, 82, 58, 252, 177, 52, 186, 123, 120, 64, 242, 133, 143, 161, 121, 179]
        let middle = Data(zip(digest, scramble).map { $0 ^ $1 }).base64EncodedString().filter { !"\\/+=".contains($0) }
        return ("zzc" + pick([23, 14, 6, 36, 16, 40, 7, 19]) + middle + pick([16, 1, 32, 12, 19, 27, 8, 5])).lowercased()
    }

    static func sha1(_ input: Data) -> [UInt8] {
        var bytes = Array(input)
        let bitCount = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: bitCount >> shift)) }
        func rotate(_ value: UInt32, _ bits: UInt32) -> UInt32 { (value << bits) | (value >> (32 - bits)) }
        var state: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0]
        for start in stride(from: 0, to: bytes.count, by: 64) {
            var words = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 {
                words[i] = (0..<4).reduce(UInt32(0)) { ($0 << 8) | UInt32(bytes[start + i * 4 + $1]) }
            }
            for i in 16..<80 { words[i] = rotate(words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16], 1) }
            var a = state[0], b = state[1], c = state[2], d = state[3], e = state[4]
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                switch i {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5a827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ed9eba1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc
                default: f = b ^ c ^ d; k = 0xca62c1d6
                }
                let next = rotate(a, 5) &+ f &+ e &+ k &+ words[i]
                e = d; d = c; c = rotate(b, 30); b = a; a = next
            }
            state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d; state[4] &+= e
        }
        return state.flatMap { word in stride(from: 24, through: 0, by: -8).map { UInt8(truncatingIfNeeded: word >> $0) } }
    }
}
