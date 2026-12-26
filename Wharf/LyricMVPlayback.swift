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

struct PosterIntervals {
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
        if let saved = track?.savedSync, saved.useSyncedTiming {
            for (original, event) in zip(saved.original.lines, saved.alignment.lines) {
                guard let line = event else { continue }
                releases[original.sequence] = line.words.last?.end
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
        guard theme != 1, theme != 15 || reduced, lower < lines.count,
              let end = line.lastWordEnd, lines[lower].lastWordEnd != nil else { return resting }
        let onset = lines[lower].start
        guard onset >= (end + 0.16).nextDown else { return resting }
        let limit = reduced ? 0.20 : ([6, 7, 13, 17, 22].contains(theme) ? 0.30 : 0.42)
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
        return (line, holdsBand ? line : next, !cue.isQuiet && live.current != nil)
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
    var exit: PosterExit? = nil
    var quiet: LyricMVCue.QuietPage? = nil

    private func posterFrame(_ cue: KaraokeCue) -> PosterFrame {
        let suggested = playback.readings.suggestions(itemID: playback.itemID, lyrics: track)
        return .projected(track: track, live: cue, at: time, direction: direction, picture: picture, inks: inks,
                          exit: exit, quiet: quiet, suggestions: suggested, itemID: playback.itemID)
    }

    var body: some View {
        let enabled = poster && track.isSynced
        let cue = KaraokeCue(track, at: time, ended: playback.lyricsAtEnd)
        let frame = enabled ? posterFrame(cue) : nil
        LoadedLyricsPanel(value: track, sharesPlayerScroll: false, topInset: 0, karaoke: cue, poster: frame)
    }
}

/// The active row is the only animated content. Keep a fixed layout through
/// the pulse. A reappearing view always samples the current occurrence rather
/// than starting at its first frame. A seek can go back inside that same hit.
struct LyricPosterLine: View {
    let lyric: LyricWordText
    let frame: PosterFrame
    let stage: CGSize
    var pages: LyricMVPages? = nil
    var printPanes: LyricMVPanes? = nil
    @Environment(\.posterSideBleed) private var bleed
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 39
    @ScaledMetric(relativeTo: .body) private var readingFloor: CGFloat = 12
    @State private var settled = false

    private struct Window: Equatable {
        let id: LyricMVCue.Pop.ID?
        let change: PosterChange?
        let theme: Int
        let active: Bool
    }

    var body: some View {
        let pop = frame.cue.pop
        let print = frame.direction.theme != 1
        let duration: Double = {
            guard let pop else { return 0 }
            guard print else { return pop.motionDuration }
            guard pop.range != nil, let span = pop.duration else { return 0 }
            return frame.direction.theme == 17 ? span : min(0.34, span)
        }()
        let first = pop?.range == nil || pop?.range == frame.cue.groups.first
        // A paused print samples its actual playhead. Only Reduce Motion
        // selects the static artwork; the timeline below separately stops ticks.
        let still = reduced || (!print && (phase != .active || !playback.posterRunning || !frame.direction.entryMotion || !first))
        let change = frame.exit?.change
        let animating = !still && pop.map { $0.elapsed < duration } == true
        let window = Window(id: pop?.id, change: change, theme: frame.direction.theme, active: change != nil || animating)
        let pause = !window.active || settled || phase != .active || !playback.posterRunning
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: pause)) { _ in
            let now = playback.posterTime
            let completed = (still || (pop.map { now >= $0.start + duration } ?? true)) && (change?.fraction(at: now) ?? 1) >= 1
            let factor = pop?.scale(at: now, reduceMotion: still, rate: Double(playback.rate)) ?? 1
            Group {
                if print {
                    let room = CGSize(width: printPanes?.width ?? stage.width, height: stage.height)
                    let canvas = CGSize(width: room.width + bleed * 2, height: room.height)
                    MVPrintView(lyric: lyric, frame: frame, size: canvas, panes: printPanes, bleed: bleed,
                                readingSize: max([12, 15].contains(frame.direction.theme) ? 14 : 12, min(18, readingFloor), min(22, size * 0.31)),
                                time: now, still: still, reduced: reduced, fraction: change?.fraction(at: now) ?? 1)
                        .frame(width: canvas.width, height: canvas.height)
                        .frame(width: room.width, height: room.height)
                } else if let pages {
                    LyricMVPageInk(pages: pages, frame: frame, stage: stage, scale: factor,
                                   fontSize: size, reduceMotion: reduced)
                } else if frame.direction.beat == .call,
                          let call = LyricMVCall(lyric: lyric, frame: frame, stage: stage, scale: factor,
                                                 fontSize: size, reduceMotion: reduced) {
                    call
                } else if frame.direction.beat == .far,
                          let art = LyricMVCutout(lyric: lyric, frame: frame, stage: stage, scale: factor,
                                                  fontSize: size, reduceMotion: reduced, picture: frame.picture) {
                    art
                } else {
                    LyricMVText(lyric: lyric, range: pop?.range, wholeLine: pop != nil && pop?.range == nil,
                                scale: factor, fontSize: size, reduceMotion: reduced,
                                groups: frame.cue.groups, stage: stage, direction: frame.direction, inks: frame.inks)
                }
            }
            .onChange(of: completed) { _, done in settled = done }
        }
        .onChange(of: window, initial: true) { _, value in settled = !value.active }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44)
        .transaction { $0.animation = nil }
    }
}
