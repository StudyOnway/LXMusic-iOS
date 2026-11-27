import Foundation

struct MusicSilenceBounds: Equatable, Sendable {
    let start: Double
    let end: Double
}

/// Only contiguous edge silence is removable; any audible channel protects the frame.
struct MusicSilenceWindow {
    static let threshold: Float = 0.00003162278 // −90 dBFS; keep quiet intros and reverberation.
    static let minimumSilence = 0.35
    static let padding = 0.5
    let sampleRate: Double
    let channels: Int
    private(set) var frames = 0
    private(set) var firstAudible: Int?
    private(set) var lastAudible: Int?
    private(set) var valid = true

    mutating func append(_ samples: [Float]) {
        guard valid, sampleRate.isFinite, sampleRate > 0, (1...8).contains(channels),
              samples.count % channels == 0 else { valid = false; return }
        for frame in stride(from: 0, to: samples.count, by: channels) {
            var audible = false
            for channel in 0..<channels {
                let value = samples[frame + channel]
                guard value.isFinite else { valid = false; return }
                audible = audible || abs(value) > Self.threshold
            }
            if audible {
                if firstAudible == nil { firstAudible = frames }
                lastAudible = frames
            }
            frames += 1
        }
    }

    var duration: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }

    var leadingTrim: Double {
        guard valid, let firstAudible else { return 0 }
        let silence = Double(firstAudible) / sampleRate
        return silence >= Self.minimumSilence ? max(0, silence - Self.padding) : 0
    }

    var trailingTrim: Double {
        guard valid, let lastAudible else { return 0 }
        let silence = Double(frames - lastAudible - 1) / sampleRate
        return silence >= Self.minimumSilence ? max(0, silence - Self.padding) : 0
    }

    static func bounds(head: Self, tail: Self, duration: Double) -> MusicSilenceBounds? {
        guard duration.isFinite, duration > 0, head.valid, tail.valid,
              head.frames > 0, tail.frames > 0,
              head.duration <= duration + 0.02, tail.duration <= duration + 0.02,
              head.firstAudible != nil || tail.firstAudible != nil else { return nil }
        let start = head.leadingTrim, end = duration - tail.trailingTrim
        guard start.isFinite, end.isFinite, end > start, end - start >= min(0.5, duration) else { return nil }
        return MusicSilenceBounds(start: start, end: end)
    }
}

actor MusicSilenceAnalyzer {
    static let shared = MusicSilenceAnalyzer()
    typealias Loader = @Sendable (URL) async -> MusicSilenceBounds?
    private struct Key: Hashable {
        let url: URL
        var bytes: Int?
        var modified: Date?
    }
    private struct Entry {
        let bounds: MusicSilenceBounds?
        let expires: Date
    }
    private let loader: Loader
    private let now: @Sendable () -> Date
    private var cache: [Key: Entry] = [:]
    private var scanning: Set<Key> = []

    init(now: @escaping @Sendable () -> Date = { Date() }, loader: Loader? = nil) {
        self.now = now
        self.loader = loader ?? { url in
            #if canImport(AVFoundation)
            return await MusicSilenceScan.read(url)
            #else
            return nil
            #endif
        }
    }

    func bounds(for url: URL) async -> MusicSilenceBounds? {
        guard !Task.isCancelled else { return nil }
        var key = Key(url: url)
        if url.isFileURL {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else { return nil }
            key.bytes = bytes
            key.modified = values.contentModificationDate
        } else {
            guard (try? MusicScript.webURL(url.absoluteString)) != nil else { return nil }
        }
        if let entry = cache[key], entry.expires > now() { return entry.bounds }
        // Keep at most current + next scans; playback never waits for an analysis slot.
        guard scanning.count < 2, scanning.insert(key).inserted else { return nil }
        defer { scanning.remove(key) }
        let value = await loader(url)
        guard !Task.isCancelled else { return nil }
        if url.isFileURL {
            guard let current = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  current.fileSize == key.bytes, current.contentModificationDate == key.modified else { return nil }
        }
        let bounds = value.flatMap { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start ? $0 : nil }
        if cache.count >= 32, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key { cache[oldest] = nil }
        cache[key] = Entry(bounds: bounds, expires: now().addingTimeInterval(bounds == nil ? 15 : 600))
        return bounds
    }
}
