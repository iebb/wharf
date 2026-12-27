import SwiftUI

/// Reserve both lines before drawing either. The waiting words are independent
/// of the highlight, including the line's width, weight, tap target and breaks.
@MainActor final class SingingMeasure {
    private struct Source: Equatable {
        let bytes: [UInt8]
        let ruby: [LyricWordText.Ruby]
        init(_ text: LyricWordText) { bytes = Array(text.source.utf8); ruby = text.ruby }
    }
    private struct Key: Equatable {
        let first, second: Source?
        let theme: Int
        let size: CGSize
        let panes: LyricMVPanes?
        let minimum: CGFloat
    }
    struct Pair {
        let current, next: SingableLine?
        let row: CGSize
    }
    private var key: Key?
    private var previous: Pair?

    func compose(_ cue: LyricMVCue, theme: Int, size: CGSize, panes: LyricMVPanes?, minimum: CGFloat) -> Pair? {
        guard cue.current != nil || cue.next != nil, size.height.isFinite, size.width.isFinite,
              size.width >= 170, size.height >= 90 else { return nil }
        let match = Key(first: cue.current.map(Source.init), second: cue.next.map(Source.init),
                        theme: theme, size: size, panes: panes, minimum: minimum)
        if match == key { return previous }
        let result = measure(cue, theme: theme, size: size, panes: panes, minimum: minimum)
        key = match
        previous = result
        return result
    }

    private func measure(_ cue: LyricMVCue, theme: Int, size: CGSize, panes: LyricMVPanes?, minimum: CGFloat) -> Pair? {
        let count: CGFloat = cue.current == nil || cue.next == nil ? 1 : 2
        let row = CGSize(width: size.width, height: floor(size.height / count))
        guard row.height >= 44 else { return nil }
        let inset = min(28, max(8, row.width * 0.043))
        let area = CGRect(origin: .zero, size: row).insetBy(dx: inset, dy: max(9, min(28, row.height * 0.16)))
        let face = MVPrintFonts.singing(theme: theme, text: [cue.current, cue.next].compactMap { $0?.source }.joined())
        let limit = max(minimum, min(91, area.height * 0.93, row.width * 0.155))
        // Use some of the existing outside margin for the marks without
        // raising the cap on the type or borrowing from the other lyric.
        let paintArea = area.insetBy(dx: 0, dy: -min(area.minY, limit * 0.11))
        func shape(_ lyric: LyricWordText?, maximum: CGFloat) -> SingableLine? {
            guard let lyric else { return nil }
            return SingableLine(lyric: lyric, font: face, maximumSize: maximum, minimumSize: minimum,
                                area: paintArea, panes: panes)
        }
        var first = shape(cue.current, maximum: limit)
        var second = shape(cue.next, maximum: limit)
        if let a = first?.pointSize, let b = second?.pointSize {
            let ceiling = max(minimum, min(a, b) * 1.08)
            if a > ceiling { first = shape(cue.current, maximum: ceiling) }
            if b > ceiling { second = shape(cue.next, maximum: ceiling) }
        }
        guard (first != nil || cue.current == nil) && (second != nil || cue.next == nil) else { return nil }
        return Pair(current: first, next: second, row: row)
    }
}

/// Time, not string equality, selects a particular occurrence. The next lyric
/// can arrive before its onset, but can never borrow the current lyric's mark.
struct SingingProgress {
    let active: NSRange?
    let played: [NSRange]
    let attack: Double?

    init(_ cue: LyricMVCue, at time: Double, next: Bool) {
        let spans = next || cue.isQuiet || !time.isFinite ? [] : cue.spans
        let live = spans.first { $0.start <= time && time < $0.end }
        active = live?.range
        attack = live?.start
        played = spans.compactMap { $0.end <= time ? $0.range : nil }
    }
}

struct WordArrival {
    let ranges: [NSRange]
    let start, end: Double

    @MainActor init?(track: TrackLyrics, current: LyricLine?, next: LyricLine?, text: LyricWordText?, layout: SingableLine?) {
        guard let next, let text, let layout, let current, let from = current.time, let to = next.time,
              let c = track.lines.firstIndex(where: { $0.id == current.id }),
              let i = track.lines.firstIndex(where: { $0.id == next.id }),
              i == c + 1, (c == 0 || track.lines[c - 1].time != from),
              (i + 1 == track.lines.count || track.lines[i + 1].time != to),
              track.timing(at: c).map({ $0.end <= to }) ?? true,
              let timing = track.timing(at: i), let first = timing.words.first,
              to - from >= 0.6, from.isFinite, to.isFinite, first.start >= to else { return nil }
        let words = timing.words.compactMap { text.validatedRange(NSRange(location: $0.location, length: $0.length)) }
        guard words.count == timing.words.count, words.count <= 96 else { return nil }
        ranges = layout.arrivalGroups(words)
        guard ranges.count > 1 else { return nil }
        start = from
        end = min(to - 0.30, from + 0.40)
    }

    func fraction(_ i: Int, at time: Double) -> CGFloat {
        let phase = (time - start) / (end - start)
        let stagger = ranges.count > 1 ? 0.72 * Double(i) / Double(ranges.count - 1) : 0
        let t = min(1, max(0, (phase - stagger) / (ranges.count > 1 ? 0.28 : 1)))
        return CGFloat(t * t * (3 - 2 * t))
    }
}

/// Only an uninterrupted crossing of a preview boundary may start an entrance.
/// A seek, replacement document or newly mounted view is already readable.
/// A renderer that can hold the partial print while paused may keep an
/// existing admission, never start one. This doesn't change the audio clock.
struct PreviewPassage: Equatable {
    let track: TrackLyrics
    let seek: UInt64
    let running: Bool
    let theme: Int
    let time: Double
    var holding = false
    var speed: Double = 1
    var speedEpoch: UInt64 = 0

    func admits(_ slot: Double, after previous: Self?, continuing: Double?) -> Bool {
        guard let previous, previous.seek == seek,
              previous.speedEpoch == speedEpoch, previous.speed == speed, speed.isFinite, speed > 0,
              previous.theme == theme, previous.track == track,
              previous.time <= time, time >= slot else { return false }
        if previous.time < slot { return previous.running && running }
        return continuing == slot && (previous.running || previous.holding) && (running || holding)
    }
}

/// This is only a paint layer. The enclosing line remains the single button
/// for speech, copying and seeking, including across the fold.
struct SingingRow: View {
    let line: SingableLine
    let frame: PosterFrame
    let panes: LyricMVPanes?
    let next, classic: Bool
    let arrival: WordArrival?
    let track: TrackLyrics
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @Environment(\.posterSideBleed) private var bleed
    @State private var previous: PreviewPassage?
    @State private var admitted: Double?

    var body: some View {
        let progress = SingingProgress(frame.cue, at: frame.time, next: next)
        let running = !reduced && phase == .active && playback.posterRunning
        let sample = PreviewPassage(track: track, seek: playback.lyricSeekEpoch, running: running,
                                    theme: classic ? 0 : frame.direction.theme, time: frame.time)
        let reveal = arrival.flatMap { slot in
            frame.time < slot.end && sample.admits(slot.start, after: previous, continuing: admitted) ? slot : nil
        }
        let until = next ? reveal?.end : progress.attack.map { $0 + 0.22 }
        SingingClock(time: frame.time, running: running, until: until) { position, animate in
            let pulse = !animate ? 0 : progress.attack.map { CGFloat(max(0, 1 - (position - $0) / 0.22)) } ?? 0
            SingingSurface(line: line, progress: progress, inks: frame.inks, picture: frame.picture,
                           next: next, classic: classic, panes: panes, bleed: classic ? 0 : bleed,
                           pulse: pulse, arrival: animate ? reveal : nil, position: position)
        }
        .onChange(of: sample, initial: true) { _, value in
            if next { previous = value; admitted = reveal?.start }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// A redraw request only, scoped to one gesture/entrance. Always sample the
/// existing player; never integrate frame deltas or advance a paused clock.
struct SingingClock<Paint: View>: View {
    let time: Double
    let running: Bool
    let until: Double?
    @ViewBuilder var paint: (Double, Bool) -> Paint
    @EnvironmentObject private var playback: PlaybackController
    @State private var finished: Double?

    var body: some View {
        let animate = running && (until ?? 0) > time && finished != until
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !animate)) { _ in
            let position = running && until != nil ? max(time, playback.posterTime) : time
            paint(position, animate)
                .onChange(of: position >= (until ?? 0), initial: true) { _, done in
                    if done, animate { finished = until }
                }
        }
        .onChange(of: until) { _, _ in finished = nil }
        .onChange(of: playback.lyricSeekEpoch) { _, _ in finished = nil }
        .onChange(of: running) { _, _ in finished = nil }
    }
}

private struct SingingSurface: UIViewRepresentable {
    let line: SingableLine
    let progress: SingingProgress
    let inks: LyricMVInks
    let picture: UIImage?
    let next, classic: Bool
    let panes: LyricMVPanes?
    let bleed, pulse: CGFloat
    let arrival: WordArrival?
    let position: Double

    func makeUIView(context: Context) -> UIView {
        let holder = Holder()
        let art = Surface()
        art.isOpaque = false
        art.backgroundColor = .clear
        art.isUserInteractionEnabled = false
        art.contentMode = .redraw
        holder.addSubview(art)
        return holder
    }
    func updateUIView(_ holder: UIView, context: Context) {
        guard let art = holder.subviews.first as? Surface else { return }
        art.content = self
        art.frame = holder.bounds.insetBy(dx: -bleed, dy: 0)
        art.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        art.setNeedsDisplay()
    }
    final class Holder: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let art = subviews.first as? Surface else { return }
            art.frame = bounds.insetBy(dx: -(art.content?.bleed ?? 0), dy: 0)
        }
    }
    final class Surface: UIView {
        var content: SingingSurface?
        override func draw(_ rect: CGRect) {
            guard let cg = UIGraphicsGetCurrentContext(), let content, !bounds.isEmpty else { return }
            cg.translateBy(x: content.bleed, y: 0)
            content.render(in: cg, bounds: bounds.offsetBy(dx: -content.bleed, dy: 0))
        }
    }

    private func render(in cg: CGContext, bounds: CGRect) {
        typealias Ink = LyricMVPalette.Swatch
        let active = progress.active.map { line.marks(for: $0) } ?? []
        let live = active.map(\.clip)
        let played = progress.played.flatMap { line.marks(for: $0) }
        if !classic {
            cg.setFillColor(inks.ground.uiColor.cgColor)
            cg.fill(bounds)
            SingingScenery.draw(in: cg, bounds: bounds, lines: line.rows, live: live, inks: inks, next: next,
                               panes: panes, picture: picture, pulse: pulse)
        }
        let base = classic ? Ink(red: 0.062, green: 0.094, blue: 0.165) : inks.ground
        let foreground = classic ? Ink.paperWhite : inks.ink.separated(from: base, by: inks.highContrast ? 7 : 5)
        let muted = foreground.mixed(with: base, amount: next ? 0.26 : 0.18).separated(from: base, by: inks.highContrast ? 7 : 4.6)
        let signal = classic ? Ink(red: 0.45, green: 0.8, blue: 1) : inks.sig.separated(from: base, by: 3)
        let punch = signal.contrastingInk.contrast(with: signal) >= (inks.highContrast ? 7 : 4.6) ? signal : base.contrastingInk
        let strong = punch.contrastingInk
        func draw(_ rects: [CGRect], color: Ink, extra: CGFloat = 0) {
            guard !rects.isEmpty else { return }
            cg.saveGState()
            cg.clip(to: rects)
            line.draw(in: cg, color: color.uiColor, stroke: extra)
            cg.restoreGState()
        }
        // Reveal the *whole* line at the ordinary paused and static state. An
        // entrance never hides part of a base, removes its guide or moves ink.
        cg.saveGState()
        if let arrival, position < arrival.end {
            let covers = arrival.ranges.map { line.rects(for: $0) }
            if covers.allSatisfy({ !$0.isEmpty }) {
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
                line.draw(in: cg, color: muted.uiColor)
                cg.setBlendMode(.destinationOut)
                for (i, parts) in covers.enumerated() {
                    cg.setFillColor(UIColor.black.withAlphaComponent(1 - arrival.fraction(i, at: position)).cgColor)
                    cg.fill(parts)
                }
                cg.endTransparencyLayer()
                cg.restoreGState()
                return
            }
        }
        cg.restoreGState()
        line.draw(in: cg, color: muted.uiColor)
        draw(played.map(\.clip), color: foreground)
        cg.setFillColor(foreground.uiColor.cgColor)
        for mark in played { cg.fill(mark.playedRule) }
        cg.setFillColor(punch.uiColor.cgColor)
        for mark in active {
            cg.fill(mark.background)
            cg.fill(mark.rule)
        }
        draw(live, color: strong, extra: min(0.9, line.pointSize * 0.014))
    }
}
