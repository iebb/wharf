import ActivityKit
import Foundation
import Testing
@testable import Wharf

@MainActor
struct LyricActivityTests {
    private let now = Date(timeIntervalSinceReferenceDate: 10_000)
    private let song = TrackLyrics(contents: """
        [00:02]First
        [00:10]
        [00:12]Second
        [00:20]Third
        [00:24]
        """, source: "Fixture")

    private func frame(_ lyrics: TrackLyrics, at elapsed: Double, duration: Double? = nil,
                       rate: Double = 1, paused: Bool = false, wallTime: Double = 0) throws -> LyricActivityFrame {
        let excerpt = try #require(LyricExcerpt(lyrics: lyrics, elapsed: elapsed))
        return LyricActivityFrame.make(excerpt, at: elapsed, duration: duration, rate: rate,
                                       paused: paused, now: now.addingTimeInterval(wallTime))
    }

    @Test func staleDeadlineUsesFirstFutureBoundaryAtPlaybackRate() throws {
        // The blank marker at 10, not the next visible words at 12, ends this cue.
        let fast = try frame(song, at: 4, duration: 30, rate: 2)
        let slow = try frame(song, at: 4, duration: .infinity, rate: 0.5)
        let shortTrack = try frame(song, at: 4, duration: 5, rate: 2)
        let imminent = try frame(song, at: 9.99)
        #expect(fast.staleDate == now.addingTimeInterval(3.6))
        #expect(slow.staleDate == now.addingTimeInterval(12.6))
        #expect(shortTrack.staleDate == now.addingTimeInterval(1.1))
        #expect(imminent.staleDate == now.addingTimeInterval(0.7))
    }

    @Test func pauseResumeAndUnusableRatesHaveSafeDeadlines() throws {
        let playing = try frame(song, at: 4)
        let paused = try frame(song, at: 4, paused: true)
        #expect(paused.state.paused)
        #expect(!playing.state.paused)
        #expect(paused.staleDate == now.addingTimeInterval(90))
        #expect(paused.needsUpdate(after: playing))
        #expect(playing.needsUpdate(after: paused))
        for rate in [Double.nan, .infinity, 0, -1, 0.001] {
            let bounded = try frame(song, at: 4, rate: rate)
            #expect(bounded.staleDate == now.addingTimeInterval(90))
            #expect(paused.needsUpdate(after: bounded))
        }
    }

    @Test func longFinalCueCoalescesTicksButRenewsBeforeGoingStale() throws {
        let lyrics = TrackLyrics(contents: "[00:00]Hold", source: "Fixture")
        let knownEnd = try frame(lyrics, at: 2, duration: 8)
        #expect(knownEnd.staleDate == now.addingTimeInterval(6.6))

        var queued: LyricActivityFrame?
        var updates: [Double] = []
        for tick in 0...182 {
            let seconds = Double(tick) / 2
            let candidate = try frame(lyrics, at: seconds, wallTime: seconds)
            #expect(candidate.staleDate == now.addingTimeInterval(seconds + 90))
            guard candidate.needsUpdate(after: queued) else { continue }
            updates.append(seconds)
            queued = candidate
        }
        #expect(updates == [0, 45.5, 91])
    }

    @Test func jitterIsCoalescedButAnEarlierDeadlineReplacesTheQueuedCue() throws {
        let initial = try frame(song, at: 4)
        let tick = try frame(song, at: 4.5, wallTime: 0.5)
        let jitter = try frame(song, at: 4.8, wallTime: 0.5)
        let seek = try frame(song, at: 7, wallTime: 0.5)
        #expect(initial.needsUpdate(after: nil))
        #expect(!tick.needsUpdate(after: initial))
        #expect(!jitter.needsUpdate(after: initial))
        #expect(seek.state == initial.state)
        #expect(seek.needsUpdate(after: initial))
        #expect(!seek.needsUpdate(after: seek))
    }

    @Test func repeatedWordsStillRenewTheDeadline() throws {
        let repeated = TrackLyrics(contents: "[00:00]Hold\n[00:02]Hold\n[00:06]Hold", source: "Fixture")
        let first = try frame(repeated, at: 0)
        let second = try frame(repeated, at: 2, wallTime: 2)
        #expect(first.state == second.state)
        #expect(second.needsUpdate(after: first))
        #expect(second.staleDate == now.addingTimeInterval(6.6))
    }

    @Test func forwardAndBackwardSeeksReplaceBothLinesIncludingGaps() throws {
        let steps: [(Double, String?, String?)] = [
            (0, nil, "First"), (2, "First", nil), (20, "Third", nil),
            (24, nil, nil), (12, "Second", "Third"), (10, nil, "Second"),
            (3, "First", nil)
        ]
        var last: LyricActivityFrame?
        for (time, current, next) in steps {
            let candidate = try frame(song, at: time)
            #expect(candidate.needsUpdate(after: last))
            #expect(candidate.state.current == current)
            #expect(candidate.state.next == next)
            last = candidate
        }
    }

    @Test func privateLinesClearOutgoingWordsRatherThanReusingOrPromotingThem() throws {
        let lyrics = TrackLyrics(contents: "[00:00]Outgoing\n[00:02]/private/song\n[00:04]Incoming", source: "Fixture")
        let outgoing = try frame(lyrics, at: 0)
        let gap = try frame(lyrics, at: 2)
        #expect(outgoing.state.current == "Outgoing")
        #expect(outgoing.state.next == nil)
        #expect(gap.needsUpdate(after: outgoing))
        #expect(gap.state.current == nil)
        #expect(gap.state.next == "Incoming")
        let data = try JSONEncoder().encode(gap.state)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(fields.keys.sorted() == ["next", "paused"])
    }

    @Test func encodedActivityFitsBudgetAndContainsOnlyDisplayFieldsAndSessionID() throws {
        let escaped = String(repeating: "\"/\\", count: 1_000)
        let emoji = String(repeating: "👩🏽‍🎤", count: 1_000)
        let lyrics = TrackLyrics(contents: "[00:00]\(escaped)\n[00:05]\(emoji)", source: "/private/song.lrc")
        let value = try frame(lyrics, at: 1)
        let current = try #require(value.state.current)
        let next = try #require(value.state.next)
        #expect(current.hasSuffix("…"))
        #expect(next.hasSuffix("…"))

        let encoder = JSONEncoder()
        let attributes = try encoder.encode(WharfLyricsAttributes(sessionID: UUID()))
        let content = try encoder.encode(value.state)
        #expect(attributes.count + content.count < 4_096)
        let staticFields = try #require(JSONSerialization.jsonObject(with: attributes) as? [String: Any])
        let dynamicFields = try #require(JSONSerialization.jsonObject(with: content) as? [String: Any])
        #expect(staticFields.keys.sorted() == ["sessionID"])
        #expect(dynamicFields.keys.sorted() == ["current", "next", "paused"])
    }

    @Test func mapsActivityAuthorizationFailuresWithoutRequestingAnActivity() {
        #expect(LyricActivity.recovery(for: ActivityAuthorizationError.denied) == .off)
        #expect(LyricActivity.recovery(for: ActivityAuthorizationError.unsupported) == .unsupported)
        #expect(LyricActivity.recovery(for: ActivityAuthorizationError.globalMaximumExceeded) == .limit)
        #expect(LyricActivity.recovery(for: ActivityAuthorizationError.targetMaximumExceeded) == .limit)
        #expect(LyricActivity.recovery(for: CancellationError()) == .startFailed)
    }
}
