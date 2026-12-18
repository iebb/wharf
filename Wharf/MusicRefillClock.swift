/// A media position (which can jump on a seek) is not a stopwatch. Only
/// accumulate uninterrupted wall time while the same live item advances at
/// its playback rate. The controller also resets directly on transport events.
struct MusicRefillClock {
    private var start: Double?
    private var previous: (uptime: Double, elapsed: Double, rate: Double)?

    mutating func reset() {
        start = nil
        previous = nil
    }

    mutating func sample(uptime: Double, elapsed: Double, rate: Double) -> Bool {
        guard uptime.isFinite, uptime >= 0, elapsed.isFinite, elapsed >= 0,
              rate.isFinite, rate > 0 else { reset(); return false }
        let last = previous
        previous = (uptime, elapsed, rate)
        guard let last, let start else { self.start = uptime; return false }
        let interval = uptime - last.uptime
        let movement = elapsed - last.elapsed
        guard interval > 0, interval <= 1, last.rate == rate, movement > 0,
              abs(movement - interval * rate) <= max(0.04, interval * rate * 0.15) else {
            self.start = uptime
            return false
        }
        return uptime - start >= 3
    }
}
