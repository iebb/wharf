import AVFoundation
import SwiftUI

/// No animation clock of our own. Detect crossings against actual player time,
/// including skips and seeks across multiple words. Most display ticks only
/// compare a pair of numbers; text and the document are not rebuilt per frame.
struct PosterChange: Equatable {
    let start, duration: Double
    let previous: LyricMVCue.QuietPage
    var previousTime: Double { start.nextDown }
    func fraction(at time: Double) -> CGFloat { CGFloat(max(0, min(1, (time - start) / duration))) }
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
    private let edges: [Double]

    init(_ track: TrackLyrics? = nil) {
        var times = track?.lines.compactMap(\.time) ?? []
        let starts = Set(times.filter(\.isFinite)).sorted()
        var releases = [Int: Double]()
        if let track {
            for index in track.lines.indices {
                guard let line = track.timing(at: index) else { continue }
                releases[track.lines[index].id] = line.words.last?.end
                times.append(line.end)
                for word in line.words {
                    times.append(word.start)
                    times.append(word.end)
                }
            }
        }
        edges = times.filter(\.isFinite).sorted()
        var visible = [Line]()
        for (i, start) in starts.enumerated() {
            // Use the same winner for ties as Karaoke. Empty rows end the
            // sung window without replacing the last picture.
            guard let line = track?.activeLine(at: start), !line.text.isEmpty else { continue }
            let next = i + 1 < starts.count ? starts[i + 1] : .infinity
            let release = min(releases[line.id] ?? next, next)
            visible.append(Line(lyric: line, start: start, release: release, lastWordEnd: releases[line.id]))
        }
        lines = visible
    }

    struct Projection {
        var quiet: LyricMVCue.QuietPage? = nil
        var change: PosterChange? = nil
    }

    private func page(_ i: Int) -> LyricMVCue.QuietPage {
        .init(current: lines[i].lyric, next: i + 1 < lines.count ? lines[i + 1].lyric : nil)
    }

    /// Resolve both pages statelessly, including a seek directly into a rest.
    /// A quiet page changes composition, never the active line or its clock.
    func projection(at time: Double, theme: Int, reduced: Bool, ended: Bool = false) -> Projection {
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
        // No guesswork for line-only songs or withheld rows: cut on the beat.
        // A blank marker can end selection but cannot shorten a saved word.
        guard lower < lines.count, let end = line.lastWordEnd, lines[lower].lastWordEnd != nil else { return resting }
        let onset = lines[lower].start
        guard onset >= (end + 0.16).nextDown else { return resting }
        // Reduce Motion switches to the same quiet page at the same boundary;
        // KaraokeView omits the outgoing picture so the cut takes one step.
        let limit = reduced || Self.usesNewStage(theme) ? 0.20 : 0.42
        let start = max(end, onset - limit)
        guard time >= start else { return resting }
        return Projection(quiet: page(lower), change: PosterChange(start: start, duration: onset - start, previous: page(i)))
    }

    func change(at time: Double, theme: Int, reduced: Bool) -> PosterChange? {
        projection(at: time, theme: theme, reduced: reduced).change
    }

    func marker(at time: Double, theme: Int, reduced: Bool) -> Int {
        let change = change(at: time, theme: theme, reduced: reduced)
        let phase = change.map { $0.holdsBand(at: time) ? 1 : 2 } ?? 0
        return slot(at: time) * 3 + phase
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
    var holdsBand: Bool { exit?.change.holdsBand(at: time) == true }
    var band: LyricMVInks { holdsBand ? (exit?.inks ?? inks) : inks }

    static func projected(track: TrackLyrics, live: KaraokeCue, at time: Double, direction: LyricMVDirection,
                          picture: UIImage?, inks: LyricMVInks, exit: PosterExit?, quiet: LyricMVCue.QuietPage?,
                          suggestions: [Int: [LyricWordText.Ruby]], itemID: UUID?) -> Self {
        func page(_ quiet: LyricMVCue.QuietPage?) -> LyricMVCue {
            LyricMVCue(track: track, cue: live, at: time, suggestions: suggestions, itemID: itemID, quietPage: quiet)
        }
        var outgoing = exit
        if let previous = exit?.change.previous { outgoing?.cue = page(previous) }
        return Self(cue: page(quiet), time: time, direction: direction, picture: picture, inks: inks, exit: outgoing)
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

    private func posterFrame(_ cue: KaraokeCue) -> PosterFrame {
        let suggested = playback.readings.suggestions(itemID: playback.itemID, lyrics: track)
        return .projected(track: track, live: cue, at: time, direction: direction, picture: picture, inks: inks,
                          exit: outgoing, quiet: quiet, suggestions: suggested, itemID: playback.itemID)
    }

    var body: some View {
        let enabled = track.isSynced
        let cue = KaraokeCue(track, at: time, ended: playback.lyricsAtEnd)
        let frame = enabled ? posterFrame(cue) : nil
        LoadedLyricsPanel(value: track, sharesPlayerScroll: false, topInset: 0, karaoke: cue, poster: frame, classicStage: !poster)
    }
}
