import Foundation

/// Build once per lyric load; playback ticks only perform a binary search.
struct LyricPlaybackTimeline: Sendable {
    private let entries: [(time: Double, index: Int)]

    init(_ lines: [BuiltinLyrics.LyricLine]) {
        entries = lines.enumerated().compactMap { index, line in
            guard let time = line.time, time.isFinite else { return nil }
            return (time, index)
        }.sorted { ($0.time, $0.index) < ($1.time, $1.index) }
    }

    func index(at position: Double) -> Int? {
        guard !entries.isEmpty else { return nil }
        guard !position.isNaN else { return entries.first?.index }
        let lead = position + 0.3
        var lower = 0
        var upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].time <= lead { lower = middle + 1 }
            else { upper = middle }
        }
        return entries[max(0, lower - 1)].index
    }
}
