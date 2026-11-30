import Foundation

/// Time from the engine play call; progress is a player-clock observation, not acoustic output.
struct AppleMusicStartupTiming {
    enum Phase: String, Hashable { case itemReady = "item_ready", firstProgress = "first_playback_progress" }
    struct Event: Equatable {
        let phase: Phase
        let milliseconds: Int
    }
    private var generation: UUID?
    private var start = 0.0
    private var initialPosition = 0.0
    private var recorded: Set<Phase> = []

    mutating func begin(generation: UUID?, at time: Double, position: Double) {
        self.generation = time.isFinite && position.isFinite ? generation : nil
        start = time
        initialPosition = position
        recorded.removeAll()
    }

    mutating func itemReady(generation: UUID, at time: Double) -> Event? {
        take(.itemReady, generation: generation, at: time)
    }

    mutating func progress(generation: UUID, at time: Double, position: Double, isPlaying: Bool) -> Event? {
        guard isPlaying, position.isFinite, position > initialPosition else { return nil }
        return take(.firstProgress, generation: generation, at: time)
    }

    private mutating func take(_ phase: Phase, generation: UUID, at time: Double) -> Event? {
        let elapsed = (time - start) * 1_000
        guard self.generation == generation, time.isFinite, elapsed.isFinite,
              elapsed >= 0, elapsed < Double(Int.max), !recorded.contains(phase) else { return nil }
        recorded.insert(phase)
        return Event(phase: phase, milliseconds: Int(elapsed))
    }
}
