import Foundation

/// Only cache usable lyrics so an explicit reopen can retry a failed request.
struct LyricLineCache {
    static let capacity = 32
    private var values: [String: [BuiltinLyrics.LyricLine]] = [:]
    private var order: [String] = []

    subscript(id: String) -> [BuiltinLyrics.LyricLine]? {
        get { values[id] }
        set {
            guard let newValue, !newValue.isEmpty else {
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
