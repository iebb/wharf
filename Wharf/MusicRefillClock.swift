import Foundation
import Synchronization

/// KVO runs before the main actor may have caught up with AVPlayer. A brief
/// wait followed by recovery must still invalidate previously observed play.
final class MusicPlaybackEpoch: Sendable {
    private let token = Mutex(UUID())
    var current: UUID { token.withLock { $0 } }
    func interrupt() { token.withLock { $0 = UUID() } }
}

/// A media position (which can jump on a seek) is not a stopwatch. Only
/// accumulate uninterrupted wall time while the same live item advances at
/// its playback rate. The controller also resets directly on transport events.
struct MusicRefillClock {
    private struct Sample {
        let uptime: Double
        let position: Double
        let rate: Double
    }
    private var start: Sample?
    private var previous: Sample?
    private var leastOffset = 0.0
    private var greatestOffset = 0.0
    private(set) var creditedSeconds = 0.0
    private(set) var mediaSeconds = 0.0
    private(set) var lastReset: String?

    mutating func reset() { self = Self() }

    private mutating func restart(at sample: Sample?, reason: String?) -> Bool {
        reset()
        start = sample
        previous = sample
        lastReset = reason
        return false
    }

    mutating func sample(uptime: Double, elapsed: Double, rate: Double) -> Bool {
        guard uptime.isFinite, uptime >= 0, elapsed.isFinite, elapsed >= 0,
              rate.isFinite, rate > 0 else { return restart(at: nil, reason: "invalid") }
        let now = Sample(uptime: uptime, position: elapsed, rate: rate)
        guard let first = start, let last = previous else { return restart(at: now, reason: nil) }
        let interval = uptime - last.uptime
        // An out-of-order reading is not a valid start for the next span.
        guard interval > 0 else { return restart(at: nil, reason: "gap") }
        guard interval <= 1 else { return restart(at: now, reason: "gap") }
        guard rate == last.rate else { return restart(at: now, reason: "rate") }
        let movement = (elapsed - last.position) / rate
        guard movement > 0 else { return restart(at: now, reason: "stall") }
        guard movement.isFinite, abs(movement - interval) <= interval * 0.5 else {
            return restart(at: now, reason: "jump")
        }

        // A late position reading can be made up on the next poll. Bound the
        // spread in the offset between the two clocks over the *entire* span,
        // not a fresh allowance at every poll. Repeated small errors accumulate.
        let wall = uptime - first.uptime
        let media = (elapsed - first.position) / rate
        let offset = media - wall
        leastOffset = min(leastOffset, offset)
        greatestOffset = max(greatestOffset, offset)
        guard media.isFinite, greatestOffset - leastOffset <= 0.100 else {
            return restart(at: now, reason: "drift")
        }
        previous = now
        lastReset = nil
        creditedSeconds = wall
        mediaSeconds = media
        // Neither faster playback nor a slow playhead earns early eligibility.
        return wall >= 3 && media >= 3
    }
}
