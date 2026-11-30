import Foundation
import CoreFoundation
import LXTemari

enum TemariError: LocalizedError, Equatable {
    case invalidTemplate, invalidSample, processingFailed, streamClosed

    var errorDescription: String? {
        switch self {
        case .invalidTemplate: "Apple Music 密钥模板无效。"
        case .invalidSample: "Apple Music 音频样本大小无效。"
        case .processingFailed: "Apple Music 音频样本处理失败。"
        case .streamClosed: "Apple Music 流式解密通道已关闭。"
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

    /// Decrypt all samples in one native parallel-batch call; output order
    /// matches input order.
    func decryptBatch(_ samples: [Data]) throws -> [Data] {
        guard samples.allSatisfy({ $0.count <= 31 * 1024 * 1024 }) else {
            throw TemariError.invalidSample
        }
        let total = samples.reduce(0) { $0 + $1.count }
        guard total > 0 else { return samples.map { _ in Data() } }
        var ciphertext = Data(capacity: total)
        for sample in samples where !sample.isEmpty { ciphertext.append(sample) }
        var output = Data(count: total)
        let written = ciphertext.withUnsafeBytes { cipher in
            output.withUnsafeMutableBytes { result in
                let base = cipher.bindMemory(to: UInt8.self).baseAddress!
                var pointers: [UnsafePointer<UInt8>?] = []
                var lengths: [Int] = []
                var offset = 0
                for sample in samples {
                    pointers.append(base + offset)
                    lengths.append(sample.count)
                    offset += sample.count
                }
                return lx_temari_decrypt_samples_par(
                    handle, &pointers, &lengths, samples.count,
                    result.bindMemory(to: UInt8.self).baseAddress!)
            }
        }
        guard written == total else { throw TemariError.processingFailed }
        var results: [Data] = []
        var offset = 0
        for sample in samples {
            results.append(output.subdata(in: offset..<(offset + sample.count)))
            offset += sample.count
        }
        return results
    }

    /// Streaming decryptor over this template (single producer, single consumer).
    func makeStream(batchSize: Int = 16) throws -> TemariDecryptStream {
        guard let stream = lx_temari_stream_create(handle, batchSize) else {
            throw TemariError.processingFailed
        }
        return TemariDecryptStream(handle: stream)
    }
}

// Single producer submits, single consumer drains; do not drop the stream
// while a submit or next call is still in flight (the native destroy joins
// its coordinator thread).
final class TemariDecryptStream: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer
    private let state = NSCondition()
    private var pendingLengths: [Int] = []
    private var finished = false

    init(handle: UnsafeMutableRawPointer) { self.handle = handle }

    deinit { lx_temari_stream_destroy(handle) }

    func submit(_ sample: Data) throws {
        guard sample.count <= 31 * 1024 * 1024 else { throw TemariError.invalidSample }
        state.lock()
        guard !finished else {
            state.unlock()
            throw TemariError.streamClosed
        }
        pendingLengths.append(sample.count)
        state.signal()
        state.unlock()
        sample.withUnsafeBytes { bytes in
            lx_temari_stream_submit(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    /// Block until the next plaintext (in submission order) is ready; returns
    /// nil once the stream is finished and fully drained.
    func next() throws -> Data? {
        state.lock()
        while pendingLengths.isEmpty {
            guard !finished else {
                state.unlock()
                return nil
            }
            state.wait()
        }
        let expected = pendingLengths.removeFirst()
        state.unlock()
        var buffer = [UInt8](repeating: 0, count: max(expected, 1))
        let written = buffer.withUnsafeMutableBytes { bytes in
            lx_temari_stream_next(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        guard written == expected else { throw TemariError.processingFailed }
        return Data(buffer[0..<expected])
    }

    /// Close the input side; already submitted samples still drain via next().
    func finish() {
        state.lock()
        guard !finished else { state.unlock(); return }
        finished = true
        state.broadcast()
        state.unlock()
        lx_temari_stream_finish(handle)
    }
}
