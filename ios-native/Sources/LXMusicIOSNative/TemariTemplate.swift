import Foundation
import CoreFoundation
import LXTemari

enum TemariError: LocalizedError, Equatable {
    case invalidTemplate, invalidSample, processingFailed

    var errorDescription: String? {
        switch self {
        case .invalidTemplate: "Apple Music 密钥模板无效。"
        case .invalidSample: "Apple Music 音频样本大小无效。"
        case .processingFailed: "Apple Music 音频样本处理失败。"
        }
    }
}

// The native template is immutable; each call owns its output and sample state.
final class TemariTemplate: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    init(json: Data) throws {
        guard !json.isEmpty, json.count <= 1024 * 1024,
              let fields = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let context = fields["ctx"] as? String, let state = fields["state"] as? String,
              let contextBytes = Data(base64Encoded: context), contextBytes.count >= 0x8000,
              let stateBytes = Data(base64Encoded: state), stateBytes.count >= 0x2000 else {
            throw TemariError.invalidTemplate
        }
        var normalized = ["ctx": context, "state": state]
        for register in ["rcx", "rax", "rdx", "r9", "rbp"] {
            let value: String
            if let string = fields[register] as? String { value = string }
            else if let number = fields[register] as? NSNumber,
                    CFGetTypeID(number) != CFBooleanGetTypeID() { value = number.stringValue }
            else if fields[register] == nil { value = "0" }
            else { throw TemariError.invalidTemplate }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let hex = trimmed.hasPrefix("0x") ? String(trimmed.dropFirst(2)) : trimmed
            guard UInt64(hex, radix: 16) != nil else { throw TemariError.invalidTemplate }
            normalized[register] = trimmed
        }
        // Strict JSON/base64 validation precedes the upstream's permissive flat parser.
        let data = try JSONSerialization.data(withJSONObject: normalized)
        guard let handle = data.withUnsafeBytes({ bytes in
            lx_temari_create(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }) else { throw TemariError.invalidTemplate }
        self.handle = handle
    }

    deinit { lx_temari_destroy(handle) }

    func decrypt(_ sample: Data) throws -> Data {
        guard sample.count <= 31 * 1024 * 1024 else { throw TemariError.invalidSample }
        guard !sample.isEmpty else { return Data() }
        var output = Data(count: sample.count)
        let written = sample.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { result in
                lx_temari_decrypt(handle, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                 result.bindMemory(to: UInt8.self).baseAddress, result.count)
            }
        }
        guard written == sample.count else { throw TemariError.processingFailed }
        return output
    }
}
