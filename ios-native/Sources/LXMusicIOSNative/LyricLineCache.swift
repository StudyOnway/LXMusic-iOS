import Foundation

/// Only cache usable lyrics so an explicit reopen can retry a failed request.
struct LyricLineCache {
    static let capacity = 32
    struct Entry: Equatable {
        let raw: String
        let lines: [BuiltinLyrics.LyricLine]

        init(_ raw: String) {
            self.raw = raw
            lines = BuiltinLyrics.timedLines(from: raw)
        }
    }
    private var values: [String: Entry] = [:]
    private var order: [String] = []

    subscript(id: String) -> Entry? {
        get { values[id] }
        set {
            guard let newValue, !newValue.lines.isEmpty else {
                values.removeValue(forKey: id)
                order.removeAll { $0 == id }
                return
            }
            if values[id] == nil { order.append(id) }
            values[id] = newValue
            if order.count > Self.capacity {
                values.removeValue(forKey: order.removeFirst())
            }
        }
    }
}
