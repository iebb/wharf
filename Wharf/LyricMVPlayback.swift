import AVFoundation
import SwiftUI

/// No animation clock of our own. Detect crossings against actual player time,
/// including skips and seeks across multiple words. Most display ticks only
/// compare a pair of numbers; text and the document are not rebuilt per frame.
struct PosterChange: Equatable {
    let start, duration: Double
    let previous: LyricMVCue.QuietPage
    var previousTime: Double { start.nextDown }
    var end: Double { min(previous.next?.time ?? .infinity, start + duration) }
    func fraction(at time: Double) -> CGFloat { CGFloat(max(0, min(1, (time - start) / duration))) }
    func eased(at time: Double) -> CGFloat {
        let t = fraction(at: time)
        return t * t * (3 - 2 * t)
    }
    func holdsBand(at time: Double) -> Bool { time < start + duration / 2 }
}

extension EnvironmentValues {
    @Entry var posterPairViewport: CGSize = .zero
}

struct PosterIntervals {
    static func usesNewStage(_ theme: Int) -> Bool { (1...24).contains(theme) }

    private struct Line {
        let lyric: LyricLine
        let start, release: Double
        let lastWordEnd: Double?
    }
    private let lines: [Line]
    private let index: [Int: Int]
    private let edges: [Double]
    // Shortest run of five *onsets* touching each display line, measured
    // once per document, across row/verse boundaries and silent markers.
    // No per-tick rescanning, and no wait for the fifth word to be sung.
    private let fiveWordSpan: [Int: Double]

    // Assign each isolated onset its place in the score, never by counting
    // draws. A jump into the middle therefore selects the same dash as play.
    private typealias Slot = (index: Int, count: Int)
    private let dashes: [Double: [Int: Slot]]

    func isolatedDash(lineID: Int?, rate: Double) -> (index: Int, count: Int)? {
        guard let lineID, rate.isFinite, rate > 0 else { return nil }
        return dashes[rate]?[lineID]
    }

    private static func positions(_ lines: [Line], onsets: [Int: Double]) -> [Double: [Int: Slot]] {
        guard onsets.count >= 4 else { return [:] }
        var result: [Double: [Int: Slot]] = [:]
        // Only the six selectable transport speeds. Merge overlapping qualifying
        // windows before assigning positions so a fifth word never moves #2.
        for rate in [0.5, 0.75, 1, 1.25, 1.5, 2] {
            var first = 0, begin = 0, stop = 0, peak = 0
            var slots: [Int: Slot] = [:]
            func finish() {
                guard stop > begin else { return }
                // Keep dashes readable in a long chant. Only reuse a position
                // after the previous occurrence has left the one-second window.
                let count = max(peak, min(8, stop - begin))
                for i in begin..<stop { slots[lines[i].lyric.id] = ((i - begin) % count, count) }
            }
            for (i, line) in lines.enumerated() {
                guard let onset = onsets[line.lyric.id], onset >= line.start,
                      let end = line.lastWordEnd, end.isFinite, onset < end, end == line.release else {
                    first = i + 1
                    continue
                }
                if i > 0 && lines[i - 1].release >= onset { first = i }
                while first < i, let start = onsets[lines[first].lyric.id], onset - start > rate + 0.000_001 {
                    first += 1
                }
                let width = i + 1 - first
                guard width >= 4 else { continue }
                if first >= stop {
                    finish()
                    begin = first
                    peak = 0
                }
                stop = i + 1
                peak = max(peak, width)
            }
            finish()
            if !slots.isEmpty { result[rate] = slots }
        }
        return result
    }

    func dense(lineID: Int?, rate: Double) -> Bool {
        guard rate.isFinite, rate > 0 else { return true }
        guard let lineID, let span = fiveWordSpan[lineID] else { return false }
        // A second of listening occupies `rate` seconds on the lyric clock.
        return span <= rate + 0.000_001
    }

    // Start spacing is independent of word density. Look both ways so the
    // first and last lines of a burst are protected, even with sparse timing.
    func rapid(lineID: Int?, rate: Double) -> Bool {
        guard rate.isFinite, rate > 0 else { return true }
        guard let lineID, let i = index[lineID] else { return false }
        let limit = 1.5 * rate
        return (i > 0 && lines[i].start < (lines[i - 1].start + limit).nextDown) ||
            (i + 1 < lines.count && lines[i + 1].start < (lines[i].start + limit).nextDown)
    }

    func still(lineID: Int?, rate: Double) -> Bool {
        dense(lineID: lineID, rate: rate) || rapid(lineID: lineID, rate: rate)
    }

    init(_ track: TrackLyrics? = nil) {
        var times = track?.lines.compactMap(\.time) ?? []
        var unique = Set<Double>(), ties = Set<Double>()
        for time in times where time.isFinite {
            if !unique.insert(time).inserted { ties.insert(time) }
        }
        let starts = unique.sorted()
        var releases = [Int: Double](), single = [Int: Double]()
        var onsets = [(time: Double, id: Int)]()
        if let track {
            for index in track.lines.indices {
                guard let line = track.timing(at: index) else { continue }
                releases[track.lines[index].id] = line.words.last?.end
                if line.words.count == 1, let beat = line.words.first, beat.start.isFinite {
                    single[track.lines[index].id] = beat.start
                }
                times.append(line.end)
                for word in line.words {
                    times.append(word.start)
                    times.append(word.end)
                    if word.start.isFinite, word.end > word.start {
                        onsets.append((word.start, track.lines[index].id))
                    }
                }
            }
        }
        onsets.sort { $0.time < $1.time }
        var spans: [Int: Double] = [:]
        for i in onsets.indices.dropFirst(4) {
            let length = onsets[i].time - onsets[i - 4].time
            for j in (i - 4)...i {
                let id = onsets[j].id
                spans[id] = min(spans[id] ?? .infinity, length)
            }
        }
        fiveWordSpan = spans
        edges = times.filter(\.isFinite).sorted()
        var visible = [Line]()
        for (i, start) in starts.enumerated() {
            // Use the same winner for ties as Karaoke. Empty rows end the
            // sung window without replacing the last picture.
            guard let line = track?.activeLine(at: start), !line.text.isEmpty else { continue }
            let next = i + 1 < starts.count ? starts[i + 1] : .infinity
            let release = min(releases[line.id] ?? next, next)
            visible.append(Line(lyric: line, start: start, release: release,
                                lastWordEnd: ties.contains(start) ? nil : releases[line.id]))
        }
        dashes = Self.positions(visible, onsets: single)
        lines = visible
        index = Dictionary(uniqueKeysWithValues: visible.indices.map { (visible[$0].lyric.id, $0) })
    }

    struct Projection {
        var quiet: LyricMVCue.QuietPage? = nil
        var change: PosterChange? = nil
    }

    private func page(_ i: Int) -> LyricMVCue.QuietPage {
        .init(current: lines[i].lyric, next: i + 1 < lines.count ? lines[i + 1].lyric : nil)
    }

    /// Preview pagination is identical to live playback, including tied starts,
    /// blank release markers and rows retimed out of source order.
    func upcoming(from lineID: Int, limit: Int) -> [LyricMVCue.QuietPage] {
        guard let i = index[lineID], limit > 0 else { return [] }
        return lines.indices[i...].prefix(limit).map { page($0) }
    }

    /// The first frame of the move is the last word's release, not a late
    /// rush towards the next attack. The same plan sets the preview deadline.
    func handover(to lineID: Int, rate: Double) -> PosterChange? {
        guard let i = index[lineID], i > 0, lines[i].lastWordEnd != nil,
              let end = lines[i - 1].lastWordEnd, end.isFinite,
              lines[i].start >= (end + 0.30 * rate).nextDown,
              !still(lineID: lines[i - 1].lyric.id, rate: rate),
              !still(lineID: lineID, rate: rate) else { return nil }
        return PosterChange(start: end, duration: min(0.55 * rate, lines[i].start - end), previous: page(i - 1))
    }

    /// A quiet page changes composition, never the active line or its clock.
    /// Resolve it statelessly, including a seek directly into a rest. If the
    /// handover can't fit, both lines stay legible in place until the cue.
    func projection(at time: Double, theme: Int, reduced: Bool, ended: Bool = false, rate: Double = 1) -> Projection {
        guard !ended, time.isFinite else { return Projection() }
        var lower = 0, upper = lines.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if lines[mid].start <= time { lower = mid + 1 } else { upper = mid }
        }
        guard lower > 0 else { return Projection() }
        let i = lower - 1
        let line = lines[i]
        let resting = Projection(quiet: time >= line.release ? page(i) : nil)
        guard time >= line.release, lower < lines.count, Self.usesNewStage(theme),
              let move = handover(to: lines[lower].lyric.id, rate: rate), time >= move.start else { return resting }
        // A still preference keeps the same occurrence and its tap targets,
        // but shows the final pair immediately, with no intermediate picture.
        // Route swaps a complete, unlit setting only once. Moving each
        // station over an old track creates repeated local reversals.
        return Projection(quiet: page(lower), change: !reduced && theme != 23 && time < move.end ? move : nil)
    }

    func change(at time: Double, theme: Int, reduced: Bool, rate: Double = 1) -> PosterChange? {
        projection(at: time, theme: theme, reduced: reduced, rate: rate).change
    }

    func marker(at time: Double, theme: Int, reduced: Bool, rate: Double = 1) -> Int {
        let moving = change(at: time, theme: theme, reduced: reduced, rate: rate) != nil
        // Release and attack are already slot edges. Wake once more at the
        // end of a move in a long rest, not on every animation tick.
        return slot(at: time) * 2 + (moving ? 1 : 0)
    }

    // AVPlayer can wake the stage at the actual boundary even if a display
    // callback is coalesced. Keep the display sampler for seek, rate, motion
    // transitions and any callback the player skips. Never schedule a guessed
    // timestamp or let an unusually large document overload the transport.
    var playerBoundaries: [NSValue] {
        guard edges.count <= 16_384 else { return [] }
        var result = [NSValue]()
        var previous: Int64?
        for edge in edges where edge > 0 && edge < 86_400 * 7 {
            let mark = CMTime(seconds: edge, preferredTimescale: 1_000_000)
            guard mark.value > 0, mark.value != previous else { continue }
            result.append(NSValue(time: mark))
            previous = mark.value
        }
        return result
    }

    func slot(at seconds: Double) -> Int {
        var lower = 0, upper = edges.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if edges[mid] <= seconds { lower = mid + 1 } else { upper = mid }
        }
        return lower
    }
}

@MainActor extension PlaybackController {
    var posterRunning: Bool {
        isPlaying && !isBuffering && !lyricsAtEnd && phase == .ready && posterCanSample
    }

    var posterTime: Double {
        guard posterRunning else { return lyricPosition }
        let sample = player.currentTime()
        return sample.isNumeric && sample.seconds >= 0 ? sample.seconds : lyricPosition
    }
}

struct PosterExit {
    let change: PosterChange
    let direction: LyricMVDirection
    let inks: LyricMVInks
    var cue: LyricMVCue?
}

struct PosterFrame {
    let cue: LyricMVCue
    let time: Double
    let direction: LyricMVDirection
    let picture: UIImage?
    let inks: LyricMVInks
    var exit: PosterExit? = nil
    var rate: Double = 1
    var dense = false
    var intervals: PosterIntervals? = nil
    var suggestions: [Int: [LyricWordText.Ruby]] = [:]
    var holdsBand: Bool { exit?.change.holdsBand(at: time) == true }
    var band: LyricMVInks { inks }

    static func projected(track: TrackLyrics, live: KaraokeCue, at time: Double, direction: LyricMVDirection,
                          picture: UIImage?, inks: LyricMVInks, exit: PosterExit?, quiet: LyricMVCue.QuietPage?,
                          suggestions: [Int: [LyricWordText.Ruby]], itemID: UUID?) -> Self {
        func page(_ quiet: LyricMVCue.QuietPage?) -> LyricMVCue {
            LyricMVCue(track: track, cue: live, at: time, suggestions: suggestions, itemID: itemID, quietPage: quiet)
        }
        var outgoing = exit
        if let previous = exit?.change.previous { outgoing?.cue = page(previous) }
        return Self(cue: page(quiet), time: time, direction: direction, picture: picture, inks: inks, exit: outgoing,
                    suggestions: suggestions)
    }

    /// Keep the painted lines and original tap targets together, without
    /// making a held or upcoming page the reader's selection.
    func stage(for live: KaraokeCue) -> (line: LyricLine?, band: LyricLine?, selected: Bool) {
        let line = cue.quietPage?.current ?? live.current
        let next = cue.isQuiet ? cue.quietPage?.next : live.next
        // Keep the preview in the layout, but not in the actions until it is visible.
        let hideFollowing = exit != nil && PosterIntervals.usesNewStage(direction.theme)
        return (line, hideFollowing ? nil : (holdsBand ? line : next), !cue.isQuiet && live.current != nil)
    }
}

/// Switching treatments leaves the same ScrollView, manual position, focus,
/// Back to Now action and player mounted. The display link itself is scoped to
/// this presentation; it never schedules a seek or queues an effect.
struct KaraokeWords: View {
    let track: TrackLyrics
    let poster: Bool
    let inks: LyricMVInks
    @EnvironmentObject private var playback: PlaybackController
    let time: Double
    let direction: LyricMVDirection
    let picture: UIImage?
    let quiet: LyricMVCue.QuietPage?
    let outgoing: PosterExit?
    let intervals: PosterIntervals
    // If a preference or speed changes in the gap, finish this promotion once.
    // Never bring the outgoing words back, or re-hide an exposed following row.
    private struct Lead: Equatable {
        let listen: UUID
        let track: TrackLyrics
        let seek, speed: UInt64
        let page: LyricMVCue.QuietPage?
        let moving: Bool
    }
    @State private var previous: Lead?

    private func lead(_ frame: PosterFrame?) -> Lead? {
        // During a pending seek the player deliberately holds its old sample.
        // Never record that page against the destination's new seek epoch.
        guard poster, playback.posterCanSample, let frame else { return nil }
        let page = frame.cue.quietPage
        return Lead(listen: playback.posterListenID, track: track,
                    seek: playback.lyricSeekEpoch, speed: playback.posterRateEpoch,
                    page: (page?.current.time ?? time) > time ? page : nil, moving: frame.exit != nil)
    }

    private func posterFrame(_ cue: KaraokeCue) -> PosterFrame {
        let suggested = playback.readings.suggestions(itemID: playback.itemID, lyrics: track)
        var page = quiet, exit = outgoing
        if poster, let previous, previous.listen == playback.posterListenID, previous.track == track,
           previous.seek == playback.lyricSeekEpoch, !playback.lyricsAtEnd {
            let changed = previous.speed != playback.posterRateEpoch
            if changed { exit = nil }
            if let held = previous.page, quiet != nil, held.current.id == cue.next?.id,
               (held.current.time ?? time) > time, changed || !previous.moving {
                page = held
                exit = nil
            }
        }
        var frame = PosterFrame.projected(track: track, live: cue, at: time, direction: direction, picture: picture, inks: inks,
                                          exit: exit, quiet: page, suggestions: suggested, itemID: playback.itemID)
        if poster {
            frame.rate = Double(playback.rate)
            frame.intervals = intervals
            frame.dense = intervals.still(lineID: page?.current.id ?? cue.current?.id, rate: frame.rate)
            if frame.dense { frame.exit = nil }
        }
        return frame
    }

    var body: some View {
        let enabled = track.isSynced
        let cue = KaraokeCue(track, at: time, ended: playback.lyricsAtEnd)
        let frame = enabled ? posterFrame(cue) : nil
        LoadedLyricsPanel(value: track, sharesPlayerScroll: false, topInset: 0, karaoke: cue, poster: frame, classicStage: !poster)
            .onChange(of: lead(frame), initial: true) { _, value in previous = value }
    }
}
