#if DEBUG
/// One ten-second command, evaluated independently from the player's success callback.
public struct ReplaySeekMeasurement {
    private let target: Double
    private let paused: Bool
    private var firstHit: Double?
    public private(set) var error = Double.nan
    public static let deadline = 5.0

    public init(start: Double, delta: Double, paused: Bool) {
        self.target = start + delta
        self.paused = paused
    }

    public mutating func settled(time: Double?, elapsed: Double, paused: Bool) -> Bool {
        guard let time, time.isFinite, self.paused == paused, elapsed <= Self.deadline else {
            firstHit = nil
            return false
        }
        error = time - target - (paused ? 0 : elapsed)
        guard abs(error) <= 1 else {
            firstHit = nil
            return false
        }
        guard let firstHit else {
            self.firstHit = elapsed
            return false
        }
        return elapsed - firstHit >= 0.6
    }
}
#endif
