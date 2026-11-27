import Foundation

enum PlaybackTransitionPolicy {
    static func end(duration: Double, silenceEnd: Double?) -> Double? {
        guard duration.isFinite, duration > 0 else { return nil }
        guard let silenceEnd, silenceEnd.isFinite, silenceEnd > 0 else { return duration }
        return min(duration, silenceEnd)
    }

    static func overlap(requested: Double, currentEnd: Double, nextStart: Double, nextEnd: Double) -> Double {
        guard requested.isFinite, requested > 0, currentEnd.isFinite, currentEnd > 0,
              nextStart.isFinite, nextStart >= 0, nextEnd.isFinite, nextEnd > nextStart else { return 0 }
        return min(requested, 8, currentEnd / 2, (nextEnd - nextStart) / 2)
    }

    static func gains(elapsed: Double, duration: Double) -> (outgoing: Float, incoming: Float) {
        guard elapsed.isFinite, duration.isFinite, duration > 0 else { return (1, 0) }
        let fraction = Float(min(1, max(0, elapsed / duration)))
        // Linear gains keep the sum at one even when two recordings are strongly correlated.
        return (1 - fraction, fraction)
    }
}
