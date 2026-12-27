import AVFoundation
import SwiftUI

@MainActor struct PosterPairPage {
    let current, next: LyricLine?
    let layout: PosterPairLayout
    let arrival: Arrival?

    struct Arrival {
        let start, end: Double
        let count: Int
        let rate: Double

        /// Schedule in listening seconds, then put the bounds back on the
        /// media clock. Never squeeze the last fade or steal the reading lead.
        static func plan(from start: Double, cue: Double, move: Double?, count: Int, rate: Double) -> Self? {
            guard rate.isFinite, rate > 0, count > 1, start.isFinite, cue.isFinite else { return nil }
            let steps = Double(count - 1)
            let deadline = min(move ?? .infinity, cue - 0.30 * rate)
            guard deadline >= (start + (steps * 0.10 + 0.16) * rate).nextDown else { return nil }
            let duration = max(0.40, steps * 0.12 + 0.16)
            return Self(start: start, end: min(deadline, start + duration * rate), count: count, rate: rate)
        }

        func opacity(_ index: Int, at time: Double) -> CGFloat {
            // Stagger whole groups; give even the last one the full 160 ms.
            guard time < end.nextDown else { return 1 }
            let fade = 0.16 * rate
            let delay = (end - start - fade) * Double(index) / Double(count - 1)
            let t = min(1, max(0, (time - start - delay) / fade))
            return CGFloat(t * t * (3 - 2 * t))
        }
    }

    func reveal(for sample: PreviewPassage, after previous: PreviewPassage?, continuing: Double?) -> Arrival? {
        guard let arrival, sample.speed == arrival.rate, sample.time < arrival.end.nextDown,
              sample.admits(arrival.start, after: previous, continuing: continuing) else { return nil }
        return arrival
    }
}

/// A bounded window of measured pages. No future page is visible, tappable
/// or eligible for a live mark until the playback clock actually reaches it.
@MainActor final class PosterPairMeasure {
    private struct Source: Equatable {
        let bytes: [UInt8]
        let ruby: [LyricWordText.Ruby]
        init(_ value: LyricWordText) { bytes = Array(value.source.utf8); ruby = value.ruby }
    }
    private struct Key: Equatable {
        let first, second: Source?
        let spans, preview: [LyricMVCue.Interval]
        let phase, theme: Int
        let size, viewport: CGSize
        let bleed, scale: CGFloat
        let panes: LyricMVPanes?
    }
    private var recent = [(Key, PosterPairLayout?)]()
    private var document: TrackLyrics?
    private var timeline: PosterIntervals?
    private var latin = false
    private var japanese = false
    private var manuscript: PosterVertical.Manuscript?

    private func manuscriptGrid(theme: Int, track: TrackLyrics, size: CGSize, viewport: CGSize,
                                panes: LyricMVPanes?) -> PosterVertical.Grid? {
        guard theme == 5, japanese, panes == nil else { return nil }
        if manuscript == nil { manuscript = PosterVertical.Manuscript(track: track) }
        return manuscript?.grid(size: size, viewport: viewport == .zero ? size : viewport)
    }

    struct Canvas: Equatable {
        let theme: Int
        let size, viewport: CGSize
        let bleed, scale: CGFloat
        let panes: LyricMVPanes?
    }

    struct Preparation: Equatable {
        let canvas: Canvas
        let next: Int
        let track: TrackLyrics
        let readings: [Int: [LyricWordText.Ruby]]
    }

    // Shape just ahead of playback. Start after the current view update and
    // yield between pages, never on the word-change callback. Cancellation
    // drops speculative work when the song, scale, page or style changes.
    func prepare(_ work: Preparation) async {
        guard let timeline, document == work.track else { return }
        for page in timeline.upcoming(from: work.next, limit: 6) {
            await Task.yield()
            guard !Task.isCancelled, document == work.track, let start = page.current.time else { return }
            let live = KaraokeCue(work.track, at: start, ended: false)
            let cue = LyricMVCue(track: work.track, cue: live, at: start, suggestions: work.readings, quietPage: page)
            let beats = preview(cue, line: page.next, track: work.track)
            _ = layout(cue, upcoming: beats, track: work.track, canvas: work.canvas)
        }
    }

    private func preview(_ cue: LyricMVCue, line: LyricLine?, track: TrackLyrics) -> [LyricMVCue.Interval] {
        guard let line, let text = cue.next, let i = track.lines.firstIndex(where: { $0.id == line.id }),
              let timing = track.timing(at: i), timing.words.count <= 96 else { return [] }
        let valid = timing.words.compactMap { w -> LyricMVCue.Interval? in
            guard let range = text.validatedRange(NSRange(location: w.location, length: w.length)) else { return nil }
            return LyricMVCue.Interval(range: range, start: w.start, end: w.end)
        }
        return valid.count == timing.words.count ? valid : []
    }
    private func layout(_ cue: LyricMVCue, upcoming: [LyricMVCue.Interval], track: TrackLyrics,
                        canvas: Canvas) -> PosterPairLayout? {
        let theme = canvas.theme, size = canvas.size, viewport = canvas.viewport
        let bleed = canvas.bleed, scale = canvas.scale, panes = canvas.panes
        let key = Key(first: cue.current.map(Source.init), second: cue.next.map(Source.init), spans: cue.spans,
                      preview: upcoming, phase: cue.lineIndex, theme: theme,
                      size: size, viewport: viewport, bleed: bleed, scale: scale, panes: panes)
        if let found = recent.first(where: { $0.0 == key }) { return found.1 }
        let grid = manuscriptGrid(theme: theme, track: track, size: size, viewport: viewport, panes: panes)
        let songUsesLatin = (theme != 5 || panes != nil) && latin
        let japanesePage = !songUsesLatin && japanese
        let a = cue.current.flatMap {
            PosterPairText($0, beats: cue.spans, theme: theme, latin: songUsesLatin, japaneseSong: japanesePage)
        }
        if cue.current != nil && a == nil { return nil }
        let b = cue.next.flatMap {
            PosterPairText($0, beats: upcoming, theme: grid == nil ? theme : 1,
                           latin: songUsesLatin, japaneseSong: japanesePage)
        }
        func fit(_ following: PosterPairText?) -> PosterPairLayout? {
            PosterPairLayout(first: a, next: following, phase: cue.lineIndex, theme: theme, size: size,
                             viewport: viewport, panes: panes, bleed: bleed, scale: scale, grid: grid)
        }
        let result = fit(b) ?? (a != nil && b != nil ? fit(nil) : nil)
        if recent.count == 14 { recent.removeFirst() }
        recent.append((key, result))
        return result
    }

    func compose(_ frame: PosterFrame, live: KaraokeCue, track: TrackLyrics, size: CGSize, panes: LyricMVPanes?,
                 viewport: CGSize, bleed: CGFloat, scale: CGFloat) -> PosterPairPage? {
        if document != track {
            document = track
            manuscript = nil
            timeline = nil
            recent.removeAll(keepingCapacity: true)
            // Other styles keep song-wide spacing. Manuscript uses only the
            // local text to decide direction, so a digit elsewhere in the
            // song can't turn a Japanese page sideways.
            latin = track.lines.contains { $0.text.contains(#/\p{sc=Latin}|[0-9]/#) }
            japanese = track.lines.contains { $0.text.contains(#/[\p{sc=Hiragana}\p{sc=Katakana}]/#) }
        }
        // The player already compiled this index. Standalone renderers may
        // omit it, so keep a single fallback for the same document.
        let intervals = frame.intervals ?? timeline ?? PosterIntervals(track)
        timeline = intervals
        let theme = frame.direction.theme
        let current = frame.cue.quietPage?.current ?? live.current
        let next = frame.cue.isQuiet ? frame.cue.quietPage?.next : live.next
        let canvas = Canvas(theme: theme, size: size, viewport: viewport, bleed: bleed, scale: scale, panes: panes)
        let upcoming = preview(frame.cue, line: next, track: track)
        guard let pair = layout(frame.cue, upcoming: upcoming, track: track, canvas: canvas) else { return nil }
        func arrival() -> PosterPairPage.Arrival? {
            let rate = frame.rate
            guard !frame.dense, pair.firstTimed, let current, let next,
                  !intervals.still(lineID: current.id, rate: rate), !intervals.still(lineID: next.id, rate: rate),
                  let from = current.time, let to = next.time, pair.nextCount > 1, upcoming.count >= pair.nextCount,
                  let first = upcoming.first, first.start >= to, from.isFinite, to.isFinite,
                  upcoming.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start < $0.end }),
                  zip(upcoming, upcoming.dropFirst()).allSatisfy({ $0.end <= $1.start }),
                  let c = track.lines.firstIndex(where: { $0.id == current.id }),
                  let i = track.lines.firstIndex(where: { $0.id == next.id }), i > c,
                  // A blank LRC release marker isn't another preview. The
                  // projection and tap targets also skip it during a rest.
                  track.lines[(c + 1)..<i].allSatisfy({ line in
                      guard line.text.isEmpty, let time = line.time else { return false }
                      return from < time && time < to
                  }),
                  c == 0 || track.lines[c - 1].time != from,
                  i + 1 == track.lines.count || track.lines[i + 1].time != to,
                  track.timing(at: c).map({ $0.end <= to }) ?? true else { return nil }
            // The following preview waits out the quiet interval. It may start
            // in a long rest, but should not restart on vocal onset.
            let start = intervals.handover(to: current.id, rate: rate)?.end ?? from
            let move = intervals.handover(to: next.id, rate: rate)?.start
            return .plan(from: start, cue: to, move: move, count: pair.nextCount, rate: rate)
        }
        // Promote one complete setting at release. Even a short slide moves
        // narrow dark strokes repeatedly over the same light pixels. The
        // exit interval only holds back the following preview, never this row.
        return PosterPairPage(current: current, next: next, layout: pair, arrival: arrival())
    }
}

struct PosterPairView: View {
    let frame: PosterFrame
    let page: PosterPairPage
    let track: TrackLyrics
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.posterReducedMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @Environment(\.posterSideBleed) private var bleed
    @Environment(\.dynamicTypeSize) private var typeSize
    private struct Observation: Equatable {
        let sample: PreviewPassage
        let size, viewport: CGSize
        let typeSize: DynamicTypeSize
    }
    // Admission is consumed only by a subsequent playback edge. Recording it
    // need not invalidate and paint a second copy of the current edge.
    private final class History {
        var previous: Observation?
        var admitted: Double?
    }
    @State private var history = History()

    var body: some View {
        // A static pre-onset page has already shown the entire preview.
        // Its next boundary is a word highlight, not another entrance.
        let alreadyVisible = frame.exit == nil && (frame.cue.quietPage?.current.time ?? frame.time) > frame.time &&
            (page.arrival?.start ?? .infinity) > frame.time
        let active = !reduced && !alreadyVisible && phase == .active
        let running = active && playback.posterRunning
        // A paused or buffering player has a frozen lyricPosition. A pending
        // seek also stops the clock, but its destination must be fully legible.
        let holding = active && !running && playback.posterCanSample && playback.phase == .ready && !playback.lyricsAtEnd
        let sample = PreviewPassage(track: track, seek: playback.lyricSeekEpoch, running: running,
                                    theme: frame.direction.theme, time: frame.time, holding: holding,
                                    speed: frame.rate, speedEpoch: playback.posterRateEpoch)
        let size = page.layout.size
        let observation = Observation(sample: sample, size: size, viewport: page.layout.viewport, typeSize: typeSize)
        let previous = history.previous
        let sameCanvas = previous?.size == size && previous?.viewport == page.layout.viewport && previous?.typeSize == typeSize
        let reveal = page.reveal(for: sample, after: sameCanvas ? previous?.sample : nil, continuing: history.admitted)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: reduced, reveal: reveal)
        let epoch = PosterPaintEpoch.current(playback)
        let wordEnd = frame.cue.pop?.range != nil ? frame.cue.pop?.end : nil
        SingingClock(time: frame.time, running: running, until: drawing.until) { time, animate in
            PosterPairSurface(drawing: drawing, time: time, bleed: bleed, epoch: epoch,
                              spans: frame.cue.spans, wordEnd: animate && time < (wordEnd ?? 0) ? wordEnd : nil,
                              playback: running ? playback : nil)
                .frame(width: size.width + 2 * bleed, height: size.height)
                .frame(width: size.width, height: size.height)
        }
        // Never retain a NaN speed: it would look like a new sample on every redraw.
        .onChange(of: frame.rate.isFinite ? observation : nil, initial: true) { _, value in
            history.previous = value
            history.admitted = reveal?.start
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A deferred UIKit draw may outlive the sample that requested it. Only a
/// playing word on the same page and transport may take a later AV sample.
struct PosterPaintEpoch: Equatable {
    let listen: UUID
    let seek, speed: UInt64

    @MainActor static func current(_ playback: PlaybackController) -> Self {
        Self(listen: playback.posterListenID, seek: playback.lyricSeekEpoch, speed: playback.posterRateEpoch)
    }

    @MainActor func time(_ queued: Double, drawing: PosterPairDrawing, current: Self,
                         playing: Bool, media: @autoclosure () -> Double) -> Double {
        guard playing, self == current, !drawing.quiet, drawing.exit == nil,
              drawing.layout.firstTimed, let until = drawing.until, queued.isFinite, queued < until,
              let start = drawing.page.current?.time, start.isFinite, queued >= start else { return queued }
        let now = media()
        // Don't clamp to the departing word. At release the same layout
        // resolves an unmarked rest or the next occurrence, including Grid.
        guard now.isFinite, now > queued, now < (drawing.page.next?.time ?? .infinity) else { return queued }
        return now
    }
}

/// Track the last actual paint, not a SwiftUI update that UIKit may coalesce.
struct PosterPaintedWord {
    let epoch: PosterPaintEpoch
    let theme, line: Int
    let end, painted: Double

    @MainActor init?(drawing: PosterPairDrawing, epoch: PosterPaintEpoch, end: Double?, painted: Double) {
        guard let end, painted.isFinite, painted < end, let line = drawing.page.current?.id else { return nil }
        self.epoch = epoch
        self.painted = painted
        theme = drawing.theme
        self.line = line
        self.end = end
    }

    @MainActor func needsDisplay(_ time: Double, drawing: PosterPairDrawing, epoch: PosterPaintEpoch,
                                 wordEnd: Double?, spans: [LyricMVCue.Interval], media: @autoclosure () -> Double) -> Bool {
        // While still lit, only the first changed speed on this word qualifies.
        // Release can be either a gap inside the phrase or a quiet held page.
        guard time >= painted, time >= end || (epoch.speed != self.epoch.speed && wordEnd == end),
              epoch.listen == self.epoch.listen, epoch.seek == self.epoch.seek,
              drawing.theme == theme, drawing.page.current?.id == line, drawing.layout.firstTimed,
              drawing.exit == nil,
              let i = spans.firstIndex(where: { $0.end == end }) else { return false }
        let next = min(spans.dropFirst(i + 1).first?.start ?? .infinity, drawing.page.next?.time ?? .infinity)
        guard time < next else { return false }
        let now = media()
        return now >= time && now < next
    }
}

private struct PosterPairSurface: UIViewRepresentable {
    let drawing: PosterPairDrawing
    var time: Double
    let bleed: CGFloat
    let epoch: PosterPaintEpoch
    let spans: [LyricMVCue.Interval]
    let wordEnd: Double?
    weak var playback: PlaybackController?

    final class Surface: UIView {
        var content: PosterPairSurface?
        var painted: PosterPaintedWord?
        var painting = false
        override func draw(_ rect: CGRect) {
            guard !painting, var content, let cg = UIGraphicsGetCurrentContext(), !bounds.isEmpty else { return }
            painting = true
            defer { painting = false }
            if content.wordEnd != nil, let playback = content.playback {
                content.time = content.epoch.time(content.time, drawing: content.drawing, current: .current(playback),
                                                  playing: playback.posterRunning && playback.player.timeControlStatus == .playing,
                                                  media: playback.player.currentTime().seconds)
            }
            cg.translateBy(x: content.bleed, y: 0)
            content.drawing.draw(cg, bounds: bounds.offsetBy(dx: -content.bleed, dy: 0), at: content.time)
            painted = PosterPaintedWord(drawing: content.drawing, epoch: content.epoch,
                                        end: content.wordEnd, painted: content.time)
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        let changedSpeed = view.content?.epoch.speed != epoch.speed
        view.content = self
        view.setNeedsDisplay()
        // Don't coalesce the first new-rate sample or a short rest away.
        guard let word = view.painted, time >= word.end || changedSpeed, !view.painting,
              view.window?.isKeyWindow == true, !view.isHidden, view.alpha > 0, !view.bounds.isEmpty,
              let playback, epoch == .current(playback), playback.posterRunning,
              playback.player.timeControlStatus == .playing,
              word.needsDisplay(time, drawing: drawing, epoch: epoch, wordEnd: wordEnd, spans: spans,
                                media: playback.player.currentTime().seconds) else { return }
        if time >= word.end { view.painted = nil }
        view.layer.displayIfNeeded()
    }
}
