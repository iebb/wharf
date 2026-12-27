import SwiftUI

@MainActor struct PosterPairPage {
    let current, next: LyricLine?
    let layout: PosterPairLayout
    let previous: PosterPairLayout?
    let arrival: Arrival?

    struct Arrival {
        let start, end: Double
        let count: Int
        func opacity(_ index: Int, at time: Double) -> CGFloat {
            // Stagger whole groups; give even the last one the full 160 ms.
            guard time < end.nextDown else { return 1 }
            let delay = (end - start - 0.16) * Double(index) / Double(count - 1)
            let t = min(1, max(0, (time - start - delay) / 0.16))
            return CGFloat(t * t * (3 - 2 * t))
        }
    }

    func reveal(for sample: PreviewPassage, after previous: PreviewPassage?, continuing: Double?) -> Arrival? {
        guard let arrival, sample.time < arrival.end.nextDown,
              sample.admits(arrival.start, after: previous, continuing: continuing) else { return nil }
        return arrival
    }
}

/// Two cached pages suffice for either direction through a cut. A cue, seek,
/// pause or change of ink never reshapes the same lyric.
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
    private var latin = false
    private var japanese = false

    func compose(_ frame: PosterFrame, live: KaraokeCue, track: TrackLyrics, size: CGSize, panes: LyricMVPanes?,
                 viewport: CGSize, bleed: CGFloat, scale: CGFloat) -> PosterPairPage? {
        if document != track {
            document = track
            recent.removeAll(keepingCapacity: true)
            // Orientation and ordinary word spaces belong to the entire song,
            // not just the two visible lines. Kanji-only lines inherit kana
            // from elsewhere in a Japanese song.
            latin = track.lines.contains { $0.text.contains(#/\p{sc=Latin}|[0-9]/#) }
            japanese = !latin && track.lines.contains { $0.text.contains(#/[\p{sc=Hiragana}\p{sc=Katakana}]/#) }
        }
        let theme = frame.direction.theme
        let current = frame.cue.quietPage?.current ?? live.current
        let next = frame.cue.isQuiet ? frame.cue.quietPage?.next : live.next
        func preview(_ cue: LyricMVCue, line: LyricLine?) -> [LyricMVCue.Interval] {
            guard let line, let text = cue.next, let i = track.lines.firstIndex(where: { $0.id == line.id }),
                  let timing = track.timing(at: i), timing.words.count <= 96 else { return [] }
            let valid = timing.words.compactMap { w -> LyricMVCue.Interval? in
                guard let range = text.validatedRange(NSRange(location: w.location, length: w.length)) else { return nil }
                return LyricMVCue.Interval(range: range, start: w.start, end: w.end)
            }
            return valid.count == timing.words.count ? valid : []
        }
        func layout(_ cue: LyricMVCue, upcoming: [LyricMVCue.Interval]) -> PosterPairLayout? {
            let key = Key(first: cue.current.map(Source.init), second: cue.next.map(Source.init), spans: cue.spans,
                          preview: upcoming, phase: cue.lineIndex, theme: theme,
                          size: size, viewport: viewport, bleed: bleed, scale: scale, panes: panes)
            if let found = recent.first(where: { $0.0 == key }) { return found.1 }
            let a = cue.current.flatMap {
                PosterPairText($0, beats: cue.spans, theme: theme, latin: latin, japaneseSong: japanese)
            }
            if cue.current != nil && a == nil { return nil }
            let b = cue.next.flatMap {
                PosterPairText($0, beats: upcoming, theme: theme, latin: latin, japaneseSong: japanese)
            }
            func fit(_ following: PosterPairText?) -> PosterPairLayout? {
                PosterPairLayout(first: a, next: following, phase: cue.lineIndex, theme: theme, size: size,
                                 viewport: viewport, panes: panes, bleed: bleed, scale: scale)
            }
            let result = fit(b) ?? (a != nil && b != nil ? fit(nil) : nil)
            if recent.count == 2 { recent.removeFirst() }
            recent.append((key, result))
            return result
        }
        let upcoming = preview(frame.cue, line: next)
        guard let pair = layout(frame.cue, upcoming: upcoming) else { return nil }
        let prior = frame.exit?.cue.flatMap { old in layout(old, upcoming: preview(old, line: old.quietPage?.next)) }
        func arrival() -> PosterPairPage.Arrival? {
            guard pair.firstTimed, let current, let next, let from = current.time, let to = next.time, pair.nextCount > 1,
                  let first = upcoming.first, first.start >= to, from.isFinite, to.isFinite,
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
            let end = min(from + 0.4, to - 0.3)
            guard end >= (from + 0.24).nextDown else { return nil }
            return .init(start: from, end: end, count: pair.nextCount)
        }
        return PosterPairPage(current: current, next: next, layout: pair, previous: prior, arrival: arrival())
    }
}

struct PosterPairView: View {
    let frame: PosterFrame
    let page: PosterPairPage
    let track: TrackLyrics
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @Environment(\.posterSideBleed) private var bleed
    @State private var previous: PreviewPassage?
    @State private var admitted: Double?

    var body: some View {
        let active = !reduced && phase == .active
        let running = active && playback.posterRunning
        // A paused or buffering player has a frozen lyricPosition. A pending
        // seek also stops the clock, but its destination must be fully legible.
        let holding = active && !running && playback.posterCanSample && playback.phase == .ready && !playback.lyricsAtEnd
        let sample = PreviewPassage(track: track, seek: playback.lyricSeekEpoch, running: running,
                                    theme: frame.direction.theme, time: frame.time, holding: holding)
        let reveal = page.reveal(for: sample, after: previous, continuing: admitted)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: reduced, reveal: reveal)
        let size = page.layout.size
        SingingClock(time: frame.time, running: running, until: drawing.until) { time, _ in
            PosterPairSurface(drawing: drawing, time: time, bleed: bleed)
                .frame(width: size.width + 2 * bleed, height: size.height)
                .frame(width: size.width, height: size.height)
        }
        .onChange(of: sample, initial: true) { _, value in
            previous = value
            admitted = reveal?.start
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PosterPairSurface: UIViewRepresentable {
    let drawing: PosterPairDrawing
    let time: Double
    let bleed: CGFloat

    final class Surface: UIView {
        var content: PosterPairSurface?
        override func draw(_ rect: CGRect) {
            guard let content, let cg = UIGraphicsGetCurrentContext(), !bounds.isEmpty else { return }
            cg.translateBy(x: content.bleed, y: 0)
            content.drawing.draw(cg, bounds: bounds.offsetBy(dx: -content.bleed, dy: 0), at: content.time)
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
        view.content = self
        view.setNeedsDisplay()
    }
}
