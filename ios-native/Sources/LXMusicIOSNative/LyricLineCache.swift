import Foundation

/// Keep recent parsed lyrics, including failures, without retaining a whole listening history.
struct LyricLineCache {
    static let capacity = 32
    private var values: [String: Result<[BuiltinLyrics.LyricLine], Error>] = [:]
    private var order: [String] = []

    subscript(id: String) -> Result<[BuiltinLyrics.LyricLine], Error>? {
        get { values[id] }
        set {
            guard let newValue else {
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
