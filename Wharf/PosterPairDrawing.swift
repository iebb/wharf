import UIKit

@MainActor struct PosterPairDrawing {
    typealias Ink = LyricMVPalette.Swatch
    typealias Row = PosterPairLayout.Row
    typealias Word = PosterPairLayout.Word

    // Contrast is checked against the least favourable material behind the type.
    struct Tone {
        let full, waiting, sung, rule, onLive: Ink

        init(inks: LyricMVInks, surface: Ink, signal: Ink, next: Bool) {
            let body = inks.highContrast ? 7.2 : 5.6
            let minimum = next && !inks.highContrast ? 4.65 : body
            full = inks.ink.separated(from: surface, by: minimum)
            waiting = inks.muted.separated(from: surface, by: minimum)
            sung = inks.sung.separated(from: surface, by: minimum)
            rule = sung
            onLive = signal.separated(from: surface, by: body)
        }
    }

    typealias Beat = LyricMVCue.Interval

    /// One authored interval owns a gesture, even when its glyphs were
    /// shaped in several runs or share a wrapping unit with other cues.
    @MainActor private struct Motion {
        let rate: Double
        let still: Bool

        init(frame: PosterFrame, page: PosterPairPage, reduced: Bool) {
            rate = frame.rate
            var end = page.current?.time ?? 0
            let limit = page.next?.time ?? .infinity
            // Look ahead before drawing even the first frame. A collision
            // with the next line must never start a partial sweep.
            for beat in frame.cue.spans {
                guard beat.start.isFinite, beat.start >= end, beat.end.isFinite,
                      beat.end > beat.start, beat.end <= limit else {
                    still = true
                    return
                }
                end = beat.end
            }
            still = reduced || frame.dense || !frame.rate.isFinite || frame.rate <= 0
        }

        func fraction(_ beat: Beat, at time: Double) -> CGFloat? {
            guard !still, beat.start <= time, time < beat.end,
                  beat.end >= (beat.start + 0.30 * rate).nextDown else { return nil }
            return CGFloat(max(0, min(1, (time - beat.start) / (beat.end - beat.start))))
        }
    }

    /// Opaque local tint, never an ink reversal. Print each glyph just
    /// once, in the same ink on both sides of the moving edge.
    private struct Plate {
        let fill: Ink
        let tone: Tone

        init?(inks: LyricMVInks) {
            let ground = inks.ground
            let pale = ground.isPale
            // Limit the whole block's change in relative luminance, even
            // under a very long held word.
            let base = ground.luminance
            var amount = pale ? 0.09 : 0.32
            var tint = ground.mixed(with: inks.sig, amount: amount)
            while abs(tint.luminance - base) > (pale ? 0.09 : 0.065) {
                amount *= 0.85
                tint = ground.mixed(with: inks.sig, amount: amount)
            }
            // Bound every channel, including subpixel mixtures with the fixed
            // sprite or rails. Use an outline if even black/white won't work.
            let proof = [inks.t1, inks.t2, tint].reduce(ground) { a, b in
                Ink(red: pale ? min(a.red, b.red) : max(a.red, b.red),
                    green: pale ? min(a.green, b.green) : max(a.green, b.green),
                    blue: pale ? min(a.blue, b.blue) : max(a.blue, b.blue))
            }
            let strongest: Ink = pale ? .blackPoint : .paperWhite
            guard strongest.contrast(with: proof) >= (inks.highContrast ? 7.2 : 5.6) else { return nil }
            fill = tint
            tone = Tone(inks: inks, surface: proof, signal: inks.sig, next: false)
        }
    }

    // The handful of opaque materials on a page are shared across words
    // and frames. Keep the contrast search out of subsequent drawing ticks.
    private final class Materials {
        struct Entry {
            let ground: Ink
            let signal: Ink?
            let next: Bool
            let tone: Tone
        }
        var entries: [Entry] = []
    }
    private let materials = Materials()
    nonisolated private static let framed: Set<Int> = [2, 3, 4, 8, 9, 10, 11, 14, 16, 17, 21, 24]
    private static let linear: Set<Int> = [1, 6, 15, 20, 22]
    // During a burst these contours can strike the same upright edge on
    // successive lines. Decide on one stationary rule for the entire page,
    // not from the length or position of each word as it comes up.
    private static let rapidRules: Set<Int> = [2, 3, 9, 10, 11, 12, 13, 17, 18, 21]
    private let rapidRule: Bool
    private let dash: (index: Int, count: Int)?

    /// Stay within the timed advance. An isolated run uses one stationary
    /// slice per occurrence, including on the Hill's curved baseline.
    func dashRange(_ cue: Mark) -> Range<CGFloat>? {
        guard cue.beat != nil else { return nil }
        return dashRange(from: cue.left, length: cue.width)
    }

    func dashRange(from origin: CGFloat, length: CGFloat) -> Range<CGFloat>? {
        guard let dash, length > 0 else { return nil }
        let step = length / CGFloat(dash.count)
        let left = origin + CGFloat(dash.index) * step
        let inset = step * 0.16
        return (left + inset)..<(left + step - inset)
    }

    var theme: Int { layout.style.theme }
    let page: PosterPairPage
    let inks: LyricMVInks
    let picture: UIImage?
    // `outline` is the line-wide policy. Individual beats can also opt out.
    let quiet, reduced: Bool
    // Fast passages change only the mark, not the ink or the typeface.
    // Keep readings and glyphs identical through adjacent rests too.
    let steadyType: Bool
    private let motion: Motion
    private let spans: [Beat]
    private let line: LyricMVCue.Pop?
    var outline: Bool { motion.still }
    private let plate: Plate?
    let reveal: PosterPairPage.Arrival?
    let exit: PosterExit?
    let until: Double?
    let tones: [Tone]
    var layout: PosterPairLayout { page.layout }

    init(frame: PosterFrame, page: PosterPairPage, reduced: Bool, reveal: PosterPairPage.Arrival?) {
        self.page = page
        self.reduced = reduced
        let motion = Motion(frame: frame, page: page, reduced: reduced)
        self.motion = motion
        steadyType = frame.dense
        quiet = frame.cue.isQuiet
        let spans = frame.cue.isQuiet ? [] : frame.cue.spans
        self.spans = spans
        line = !page.layout.firstTimed && frame.cue.pop?.range == nil ? frame.cue.pop : nil
        self.reveal = motion.still ? nil : reveal
        exit = reduced ? nil : frame.exit
        let g = frame.inks
        inks = g
        picture = frame.picture
        let route = page.layout.style.route
        let style = page.layout.style.theme
        if frame.dense, spans.count == 1, let beat = spans.first,
           let slot = frame.intervals?.isolatedDash(lineID: page.current?.id, rate: frame.rate),
           page.layout.vertical?.columns.contains(where: { !$0.next }) == true ||
           page.layout.rows.filter({ !$0.next }).flatMap(\.words).filter({ word in
               word.group.parts.contains { $0.beat == beat }
           }).count == 1 {
            dash = slot
        } else {
            dash = nil
        }
        rapidRule = frame.dense && page.layout.vertical == nil && Self.rapidRules.contains(style)
        // Mixed manuscript pages tint beneath the stationary grid. Only
        // the separate unruled fallback uses the ordinary horizontal tint.
        let slip = style == 5 && page.layout.vertical?.grid == nil && page.layout.rows.first?.next == false
        let framed = page.layout.vertical == nil && (style == 13 || Self.framed.contains(style))
        let hasPlate = route || style == 12 || framed || style == 18 || slip
        plate = hasPlate && !motion.still && !spans.isEmpty ? Plate(inks: g) : nil
        let pair = route || style == 14
        tones = !pair ? [] : page.layout.rows.map { row in
            Tone(inks: g, surface: g.t2, signal: g.sig, next: row.next)
        }
        // For all settings (including vertical), only the current *source*
        // beat requests continuous samples. Cue boundaries wake static marks.
        var deadline = self.reveal?.end ?? 0
        if let beat = spans.first(where: { $0.start <= frame.time && frame.time < $0.end }),
           motion.fraction(beat, at: frame.time) != nil {
            deadline = max(deadline, beat.end)
        }
        until = !reduced && deadline > frame.time ? deadline : nil
    }

    func draw(_ cg: CGContext, bounds: CGRect, at time: Double) {
        cg.setFillColor(inks.ground.uiColor.cgColor)
        cg.fill(bounds)
        if theme != 14 && theme != 23 {
            cg.saveGState()
            if let vertical = layout.vertical {
                vertical.draw(cg, bounds: bounds, drawing: self, time: time)
            } else {
                switch theme {
                case 1, 6, 7, 8, 9, 15: film(cg, bounds: bounds, time: time)
                case 3, 4, 5, 10, 11, 24: paperArt(cg, bounds: bounds, time: time)
                case 2, 12, 16, 17, 18, 22: signs(cg, bounds: bounds, time: time)
                case 13, 19, 20, 21: coverArt(cg, bounds: bounds, time: time)
                default: assertionFailure("Unexpected poster style")
                }
            }
            cg.restoreGState()
            return
        }
        if layout.style.route {
            route(cg, bounds: bounds, time: time)
        } else {
            tide(cg, bounds: bounds, time: time)
        }
        for row in layout.rows where layout.style.route || !(row.next && exit != nil) {
            cg.saveGState()
            cg.clip(to: row.zone)
            for (i, word) in row.words.enumerated() {
                draw(cg, word: word, at: i, row: row, time: time)
            }
            cg.restoreGState()
        }
    }

    func tone(on ground: Ink, signal: Ink? = nil, next: Bool) -> Tone {
        if let hit = materials.entries.first(where: { $0.ground == ground && $0.signal == signal && $0.next == next }) {
            return hit.tone
        }
        let plan = Tone(inks: inks, surface: ground, signal: signal ?? inks.sig, next: next)
        if materials.entries.count < 48 {
            materials.entries.append(.init(ground: ground, signal: signal, next: next, tone: plan))
        }
        return plan
    }

    /// nil means a stationary cue (or no active interval). A zero fraction
    /// is the first *visible* moving frame, not an absent marker.
    func progress(_ beat: Beat, at time: Double) -> CGFloat? {
        guard !quiet, time < (page.next?.time ?? .infinity), spans.contains(beat) else { return nil }
        return motion.fraction(beat, at: time)
    }

    private func current(_ word: Word, row: Row, time: Double) -> Beat? {
        guard !row.next, !quiet, time.isFinite, time >= (page.current?.time ?? 0),
              time < (page.next?.time ?? .infinity),
              let beat = word.group.parts.first(where: { part in
                  guard let b = part.beat else { return false }
                  return b.range.length > 0 && b.start.isFinite && b.end.isFinite && b.start <= time && time < b.end
              })?.beat else { return nil }
        // The same first-winner rule as KaraokeCue on ambiguous overlaps.
        guard spans.first(where: { $0.start <= time && time < $0.end }) == beat else { return nil }
        return beat
    }

    struct Mark {
        let beat: Beat?
        let left, right: CGFloat
        let whole: Bool
        let progress: CGFloat?
        var width: CGFloat { right - left }
    }

    func mark(_ word: Word, row: Row, time: Double) -> Mark? {
        guard !row.next, !quiet else { return nil }
        let parts = word.group.parts
        if let beat = current(word, row: row, time: time),
           let first = parts.first(where: { $0.beat == beat }), let last = parts.last(where: { $0.beat == beat }) {
            return Mark(beat: beat, left: word.baseX + first.x * row.size,
                        right: word.baseX + (last.x + last.width) * row.size,
                        whole: parts.allSatisfy { $0.beat == beat }, progress: progress(beat, at: time))
        }
        // Line timing has a single, quiet indicator; never manufacture a
        // duration for its first word or mark an entire row as live.
        guard let line, time >= line.start, time < (line.end ?? .infinity),
              word.group.index == 0, let first = parts.first else { return nil }
        let left = word.baseX + first.x * row.size
        return Mark(beat: nil, left: left, right: left + first.width * row.size, whole: true, progress: nil)
    }

    func lit(_ word: Word, row: Row, time: Double) -> Bool {
        current(word, row: row, time: time) != nil
    }

    func sung(_ word: Word, row: Row, time: Double) -> Bool {
        !row.next && (word.group.end ?? .infinity) <= time
    }

    func opacity(_ word: Word, row: Row, time: Double) -> CGFloat {
        guard row.next else { return 1 }
        if exit != nil { return 0 }
        return reveal?.opacity(word.group.index, at: time) ?? 1
    }

    private func draw(_ cg: CGContext, word: Word, at index: Int, row: Row, time: Double) {
        let color = tones[row.index]
        cg.saveGState()
        if !layout.style.route {
            ride(cg, row: row, index: index)
            drawMatte(cg, row: row, word: word)
        }
        // The wave, its live rim and the text share the same tangent.
        paint(cg, row: row, word: word, tone: color, time: time)
        cg.restoreGState()
    }

    /// Keep a recognisable outline at onset, with enough change in *weight*
    /// to follow the travelling edge even in greyscale on pale paper.
    struct Rail {
        let resting, outline, travelled: CGFloat

        init(theme: Int, size: CGFloat) {
            let still = max(2.5, size * 0.05)
            if theme == 23 {
                resting = still
                outline = max(1.75, still * 0.6)
                travelled = still
            } else {
                outline = min(1.5, max(1, size * 0.022))
                resting = PosterPairDrawing.framed.contains(theme) ? outline : still
                // A square tile or slip has less clearance than a leaf.
                travelled = min(5, size * (theme == 18 ? 0.105 : 0.08))
            }
        }
    }

    /// Both sides of the moving cut have the same legible foreground.
    /// Clip the tint and the perimeter, never the type or individual glyphs.
    func plateMark(_ cg: CGContext, path: CGPath, box: CGRect, cue: Mark, ink: Ink, size: CGFloat) {
        cg.saveGState()
        defer { cg.restoreGState() }
        let rail = Rail(theme: theme, size: size)
        let edge = max(rail.resting, rail.travelled)
        let left = cue.whole ? box.minX : cue.left
        let width = cue.whole ? box.width : cue.width
        if let fraction = cue.progress, let plate, fraction > 0 {
            cg.saveGState()
            cg.addPath(path)
            cg.clip()
            cg.setFillColor(plate.fill.uiColor.cgColor)
            cg.fill(CGRect(x: left, y: box.minY, width: width * fraction, height: box.height))
            cg.restoreGState()
        }
        if !cue.whole {
            // A joined suffix doesn't get its own box across a neighbour's
            // letters. Follow only its share of the existing perimeter.
            cg.clip(to: CGRect(x: left, y: box.minY - edge, width: width, height: box.height + 2 * edge))
        }
        // A slip has no inter-word padding. A Pixel block has enough for
        // the square outline, not an extra-thick side beside the next tile.
        func stroke(horizontal: Bool, thickness: CGFloat) {
            cg.setLineWidth(thickness)
            if horizontal {
                cg.setLineCap(.butt)
                cg.move(to: CGPoint(x: box.minX, y: box.minY))
                cg.addLine(to: CGPoint(x: box.maxX, y: box.minY))
                cg.move(to: CGPoint(x: box.minX, y: box.maxY))
                cg.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
            } else {
                cg.addPath(path)
            }
            cg.strokePath()
        }
        cg.setStrokeColor(ink.uiColor.cgColor)
        stroke(horizontal: theme == 5, thickness: cue.progress == nil && !(steadyType && theme == 23) ? rail.resting : rail.outline)
        if let fraction = cue.progress, fraction > 0 {
            // This heavier impression overlaps the thin keyline. The cut is
            // one straight vertical edge and cannot open a seam in the rim.
            let cut = CGRect(x: left - edge, y: box.minY - edge,
                             width: width * fraction + edge, height: box.height + 2 * edge)
            if theme == 5 || theme == 12 || theme == 13 {
                cg.clip(to: cut)
                stroke(horizontal: true, thickness: rail.travelled)
            } else {
                // Rasterize the entire curved edge independently of the
                // moving cut. Stroking after a rectangular clip can round
                // already travelled curve pixels differently on each tick.
                cg.addPath(path)
                cg.setLineWidth(rail.travelled)
                cg.replacePathWithStrokedPath()
                cg.clip()
                cg.setFillColor(ink.uiColor.cgColor)
                cg.fill(cut)
            }
        }
    }

    private func block(_ cg: CGContext, row: Row, word: Word, cue: Mark, ink: Ink) {
        let s = row.size, edge = max(2.5, s * 0.05)
        let air = min(0.02 * s, max(0, row.pad - edge / 2))
        let box = word.frame.insetBy(dx: theme == 5 ? 0 : -edge / 2 - air, dy: -max(0.06 * s, edge / 2 + 0.5))
        plateMark(cg, path: CGPath(rect: box, transform: nil), box: box, cue: cue, ink: ink, size: s)
    }

    /// Use the full leaf on a normal stage. A pane edge without bleed
    /// must still contain the outside of the thickest impression.
    static func leaf(around frame: CGRect, size: CGFloat, in zone: CGRect = .infinite) -> (path: CGPath, box: CGRect) {
        let rail = Rail(theme: 18, size: size)
        let half = max(rail.resting, rail.travelled) / 2
        let side = max(0, min(0.18 * size, frame.minX - zone.minX - half, zone.maxX - frame.maxX - half))
        let head = 0.14 * size
        let box = frame.insetBy(dx: -side, dy: -head)
        // Start with a circular corner of radius 46% of the height. For
        // tall ruby, pull its controls towards the corner first, shortening
        // the reach only if even that curve would enter the type envelope.
        // At t = a/(a+b), the two cubic coordinates from the corner
        // are r*t³ + 3d*t²*(1-t) and its mirror. Bound both at this one
        // point; monotonicity keeps the entire arc outside the text box.
        let a = CGFloat(cbrt(Double(max(0, side - half - 0.4))))
        let b = CGFloat(cbrt(Double(max(0, head - half - 0.4))))
        let limit = (a + b) * (a + b) * (a + b)
        let big = min(box.height * 0.46, box.width / 2, limit)
        let d = min(0.447715 * big, (limit - big) * min(a, b) / (3 * max(a, b, 0.001)))
        let small = min(0.055 * size, box.width / 2)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: box.minX, y: box.minY + big))
        path.addCurve(to: CGPoint(x: box.minX + big, y: box.minY),
                      control1: CGPoint(x: box.minX, y: box.minY + d),
                      control2: CGPoint(x: box.minX + d, y: box.minY))
        path.addArc(tangent1End: CGPoint(x: box.maxX, y: box.minY),
                    tangent2End: CGPoint(x: box.maxX, y: box.maxY), radius: small)
        path.addLine(to: CGPoint(x: box.maxX, y: box.maxY - big))
        path.addCurve(to: CGPoint(x: box.maxX - big, y: box.maxY),
                      control1: CGPoint(x: box.maxX, y: box.maxY - d),
                      control2: CGPoint(x: box.maxX - d, y: box.maxY))
        path.addArc(tangent1End: CGPoint(x: box.minX, y: box.maxY),
                    tangent2End: CGPoint(x: box.minX, y: box.minY), radius: small)
        path.closeSubpath()
        return (path, box)
    }

    private func leaf(_ cg: CGContext, row: Row, word: Word, cue: Mark, ink: Ink) {
        let shape = Self.leaf(around: word.frame, size: row.size, in: row.zone)
        plateMark(cg, path: shape.path, box: shape.box, cue: cue, ink: ink, size: row.size)
    }

    // The faint portion must clear the actual underlying art as well as
    // the album ground. All three Hill bands are opaque. Their antialiased
    // boundaries interpolate between the same light/dark extremes.
    func sleeveLead(ink: Ink) -> Ink {
        let minimum = inks.highContrast ? 4.65 : 3.10
        for step in 8..<20 {
            let trial = inks.ground.mixed(with: ink, amount: Double(step) / 20)
            if trial.contrast(with: inks.ground) >= minimum,
               trial.contrast(with: inks.t1) >= minimum,
               trial.contrast(with: inks.t2) >= minimum { return trial }
        }
        return ink
    }

    private func sleeve(_ cg: CGContext, row: Row, cue: Mark, ink: Ink) {
        // Keep both complete rules visible. Their centre lines stay put;
        // weight, as well as colour, separates sung from unsung in grey.
        let heavy = min(4.5, max(2.5, row.size * 0.09))
        let light = min(1.75, max(1.25, row.size * 0.035))
        let offset = max(heavy / 2 + 0.8, row.size * 0.10)
        let y = max(row.zone.minY + heavy / 2, row.top - offset)
        let bottom = min(row.zone.maxY - heavy / 2, row.bottom + offset)
        func rails(_ color: Ink, thickness: CGFloat, width: CGFloat) {
            cg.setFillColor(color.uiColor.cgColor)
            for center in [y, bottom] {
                cg.fill(CGRect(x: cue.left, y: center - thickness / 2, width: width, height: thickness))
            }
        }
        if let fraction = cue.progress {
            rails(sleeveLead(ink: ink), thickness: light, width: cue.width)
            if fraction > 0 { rails(ink, thickness: heavy, width: cue.width * fraction) }
        } else {
            rails(ink, thickness: heavy, width: cue.width)
        }
    }

    /// One guide over the authored advance, not one trace per glyph. A sun
    /// or diamond is part of the line's end cap: the same cut reveals it,
    /// leaving no second moving object and no changes behind the cut.
    private func guide(_ cg: CGContext, row: Row, cue: Mark, ink: Ink) {
        let s = row.size
        let light = min(1.75, max(1.25, s * 0.035)), heavy = light * 1.8
        let y = min(row.zone.maxY - heavy / 2, row.bottom + max(heavy / 2 + 0.8, s * 0.10))
        func bar(_ color: Ink, height: CGFloat, width: CGFloat) {
            cg.setFillColor(color.uiColor.cgColor)
            cg.fill(CGRect(x: cue.left, y: y - height / 2, width: width, height: height))
            guard theme == 1 || theme == 22 else { return }
            let r = min(7, s * 0.085, cue.width * 0.08, y - row.bottom - 0.8, row.zone.maxY - y)
            guard r > heavy / 2 + 0.5, width > cue.width - 2 * r else { return }
            cg.saveGState()
            let tip = cue.right
            if theme == 1 {
                cg.addArc(center: CGPoint(x: tip - r, y: y), radius: r,
                          startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
            } else {
                cg.move(to: CGPoint(x: tip, y: y))
                cg.addLine(to: CGPoint(x: tip - r, y: y - r))
                cg.addLine(to: CGPoint(x: tip - 2 * r, y: y))
                cg.addLine(to: CGPoint(x: tip - r, y: y + r))
            }
            cg.closePath()
            cg.clip()
            cg.fill(CGRect(x: cue.left, y: y - r, width: width, height: 2 * r))
            cg.restoreGState()
        }
        guard let fraction = cue.progress else {
            bar(ink, height: light, width: cue.width)
            return
        }
        bar(sleeveLead(ink: ink), height: light, width: cue.width)
        if fraction > 0 { bar(ink, height: heavy, width: cue.width * fraction) }
    }

    /// The paper and its active contour use the same immutable outline. The
    /// path is in the word's local coordinates, including on a Tide tangent.
    func motifPlate(row: Row, word: Word) -> (path: CGPath, box: CGRect)? {
        let s = row.size, frame = word.frame
        let pad: (side: CGFloat, head: CGFloat, foot: CGFloat)
        var top = row.top
        switch theme {
        case 2:  pad = (0.14, 0.16, 0.16) // band
        case 3:  pad = (0.19, 0.19, 0.19) // tile
        case 4:  pad = (0.14, 0.15, 0.15); top = frame.minY
        case 8:  pad = (0.24, 0.20, 0.20); top = frame.minY
        case 9:
            // Differing roof heights, one shared street level.
            let rise: [CGFloat] = [0.14, 0.30, 0.21, 0.38]
            pad = (0.13, rise[word.group.index % rise.count], 0.24)
        case 10: pad = (0.19, 0.19, 0.19); top = frame.minY
        case 11: pad = (0.18, 0.38, word.group.index.isMultiple(of: 2) ? 0.36 : 0.30)
        case 14: pad = (0.18, 0.15, 0.13); top = frame.minY
        case 16: pad = (0.32, 0.16, 0.16)
        case 17: pad = (0.11, 0.13, 0.15)
        case 21: pad = (0.10, 0.14, 0.14); top = frame.minY
        case 24: pad = (0.26, 0.14, 0.14); top = frame.minY
        default: return nil
        }
        // Never borrow a neighbour's reading lane, or rely on page bleed.
        let rail = Rail(theme: theme, size: s)
        let half = max(rail.resting, rail.travelled) / 2
        let i = word.group.index - row.words[0].group.index
        var left = frame.minX - row.zone.minX - half
        var right = row.zone.maxX - frame.maxX - half
        if i > 0 { left = min(left, (frame.minX - row.words[i - 1].frame.maxX) / 2) }
        if i + 1 < row.words.count { right = min(right, (row.words[i + 1].frame.minX - frame.maxX) / 2) }
        if theme == 14 {
            // Reserve the horizontal component of the existing tangent.
            // A neighbouring wave also takes its own half of the gap.
            let shift = abs(tidePose(row, index: i).b) * (frame.height + pad.head * s)
            left -= shift
            right -= shift
        }
        let side = max(0, min(pad.side * s, left, right))
        let y = max(row.zone.minY + half, top - s * pad.head)
        let z = min(row.zone.maxY - half, row.bottom + s * pad.foot)
        let box = CGRect(x: frame.minX - side, y: y, width: frame.width + 2 * side, height: z - y)
        let x = box.minX, end = box.maxX, h = box.height, w = box.width
        let air = half + 0.4
        let spare = max(0, side - air)
        let path = CGMutablePath()
        switch theme {
        case 4: // Tape. Three teeth on each end, with only the strip tilted.
            let tooth = min(0.06 * s, spare)
            let tilt = min(0.08 * s, w * 0.026) * (row.index.isMultiple(of: 2) ? 1 : -1)
            let first = y + max(0, tilt), last = y + max(0, -tilt)
            let pitch = (h - abs(tilt)) / 6
            path.move(to: CGPoint(x: x + tooth, y: first))
            for j in 0...6 {
                let bite = j.isMultiple(of: 2) ? tooth : 0
                path.addLine(to: CGPoint(x: end - bite, y: last + CGFloat(j) * pitch))
            }
            for j in 0..<6 {
                let bite = j.isMultiple(of: 2) ? tooth : 0
                path.addLine(to: CGPoint(x: x + bite, y: first + CGFloat(6 - j) * pitch))
            }
        case 8, 16, 17:
            // A broad oval, a bead with two end caps, and a small-radius note.
            let radius = theme == 17 ? min(14, h * 0.14) : h / 2
            let reach = theme == 8 ? w / 2 : min(w / 2, radius)
            let room = max(0, min(frame.minY - y, z - frame.maxY) - air)
            return (Self.roundedMotif(box, reach: reach, radius: radius, side: spare, head: room), box)
        case 10: // Irregular scrap edges, alternating the cant, not the text.
            let dx = min(0.09 * s, spare), dy = min(0.10 * s, min(frame.minY - y, z - row.bottom) - air)
            let a: CGFloat = word.group.index.isMultiple(of: 2) ? 1 : 0, b = 1 - a
            path.move(to: CGPoint(x: x + a * dx, y: y + b * dy))
            path.addLine(to: CGPoint(x: x + 0.46 * w, y: y + dy * 0.28))
            path.addLine(to: CGPoint(x: end - b * dx, y: y + a * dy))
            path.addLine(to: CGPoint(x: end - dx * 0.14, y: y + h * 0.56))
            path.addLine(to: CGPoint(x: end - a * dx, y: z - b * dy))
            path.addLine(to: CGPoint(x: x + 0.54 * w, y: z - dy * 0.65))
            path.addLine(to: CGPoint(x: x + b * dx, y: z - a * dy))
            path.addLine(to: CGPoint(x: x + dx * 0.68, y: y + h * 0.42))
        case 11: // Horizontal Noren hangs from the same rod across the row.
            let hem = min(0.075 * s, 0.04 * w)
            path.move(to: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: end, y: y))
            path.addLine(to: CGPoint(x: end, y: z - hem))
            path.addQuadCurve(to: CGPoint(x: box.midX, y: z - hem), control: CGPoint(x: end - w / 4, y: z + hem))
            path.addQuadCurve(to: CGPoint(x: x, y: z - hem), control: CGPoint(x: x + w / 4, y: z - 3 * hem))
        case 14:
            return (waveRim(box, side: spare, size: s), box)
        case 24:
            let lean = min(0.22 * s, spare)
            let a = row.index.isMultiple(of: 2) ? lean : 0, b = lean - a
            path.move(to: CGPoint(x: x + a, y: y))
            path.addLine(to: CGPoint(x: end - b, y: y))
            path.addLine(to: CGPoint(x: end - a, y: z))
            path.addLine(to: CGPoint(x: x + b, y: z))
        default:
            return (CGPath(rect: box, transform: nil), box)
        }
        path.closeSubpath()
        return (path, box)
    }

    /// As for Leaves, pull each cubic toward its corner before shortening
    /// it. Even the thick impression has to clear the *entire* ruby box.
    private static func roundedMotif(_ box: CGRect, reach: CGFloat, radius: CGFloat,
                                     side: CGFloat, head: CGFloat) -> CGPath {
        let a = CGFloat(cbrt(Double(side / max(0.001, reach))))
        let b = CGFloat(cbrt(Double(head / max(0.001, radius))))
        let limit = (a + b) * (a + b) * (a + b)
        let scale = min(1, limit)
        let d = min(0.447715, (limit - scale) * min(a, b) / (3 * max(a, b, 0.001)))
        let x = box.minX, y = box.minY, u = box.maxX, v = box.maxY
        let rx = scale * reach, ry = scale * radius, dx = d * reach, dy = d * radius
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x, y: y + ry))
        path.addCurve(to: CGPoint(x: x + rx, y: y), control1: CGPoint(x: x, y: y + dy), control2: CGPoint(x: x + dx, y: y))
        path.addLine(to: CGPoint(x: u - rx, y: y))
        path.addCurve(to: CGPoint(x: u, y: y + ry), control1: CGPoint(x: u - dx, y: y), control2: CGPoint(x: u, y: y + dy))
        path.addLine(to: CGPoint(x: u, y: v - ry))
        path.addCurve(to: CGPoint(x: u - rx, y: v), control1: CGPoint(x: u, y: v - dy), control2: CGPoint(x: u - dx, y: v))
        path.addLine(to: CGPoint(x: x + rx, y: v))
        path.addCurve(to: CGPoint(x: x, y: v - ry), control1: CGPoint(x: x + dx, y: v), control2: CGPoint(x: x, y: v - dy))
        path.closeSubpath()
        return path
    }

    func paint(_ cg: CGContext, row: Row, word: Word, tone base: Tone, time: Double, underline: Bool = true) {
        let cue = mark(word, row: row, time: time)
        let color = cue?.progress == nil ? base : (plate?.tone ?? base)
        if layout.style.route {
            // The opaque sign is independent of its preview's text alpha.
            station(cg, row: row, word: word, cue: dash != nil || cue?.beat == nil ? nil : cue, ink: color.onLive)
        }
        let alpha = opacity(word, row: row, time: time)
        guard alpha > 0 else { return }
        cg.saveGState()
        cg.setAlpha(alpha)
        if let cue, cue.beat == nil {
            // A fixed line-start corner is not a box around the first word.
            let side = min(row.size * 0.28, cue.width), h = row.size * 0.12
            let y = row.bottom + 0.15 * row.size
            cg.setFillColor(color.onLive.uiColor.cgColor)
            cg.fill(CGRect(x: cue.left, y: y - h, width: min(h / 2, side), height: h))
            cg.fill(CGRect(x: cue.left, y: y - h / 2, width: side, height: h / 2))
        } else if let cue, rapidRule || dash != nil {
            // Use the advance of the timed part, never the whole wrap group.
            // The measured bottom includes descenders. Stay in the lower
            // margin of the word's paper; the ink is proofed on that surface.
            let height = max(2.5, row.size * 0.06)
            let top = min(row.zone.maxY - height, row.bottom + max(1, row.size * 0.03))
            cg.setFillColor(base.full.uiColor.cgColor)
            let range = dashRange(cue) ?? (cue.left..<cue.right)
            cg.fill(CGRect(x: range.lowerBound, y: top, width: range.upperBound - range.lowerBound, height: height))
        } else if let cue {
            switch theme {
            case 5, 12, 13: block(cg, row: row, word: word, cue: cue, ink: color.onLive)
            case 18: leaf(cg, row: row, word: word, cue: cue, ink: color.onLive)
            case 19: sleeve(cg, row: row, cue: cue, ink: color.onLive)
            case 23: break
            default:
                if let shape = motifPlate(row: row, word: word) {
                    let rail = Rail(theme: theme, size: row.size)
                    let half = max(rail.resting, rail.travelled) / 2
                    if word.frame.minX - shape.box.minX < half + 0.2 {
                        // A flush pane or two abutting advances leave no safe
                        // side stroke. Follow the band across the run, as on a
                        // joined suffix, without ever drawing through the type.
                        let band = CGPath(rect: shape.box.insetBy(dx: -2 * half, dy: 0), transform: nil)
                        let run = Mark(beat: cue.beat, left: cue.whole ? shape.box.minX : cue.left,
                                       right: cue.whole ? shape.box.maxX : cue.right, whole: false, progress: cue.progress)
                        plateMark(cg, path: band, box: shape.box, cue: run, ink: color.onLive, size: row.size)
                    } else {
                        plateMark(cg, path: shape.path, box: shape.box, cue: cue, ink: color.onLive, size: row.size)
                    }
                } else if Self.linear.contains(theme) {
                    guide(cg, row: row, cue: cue, ink: color.onLive)
                }
            }
        }
        var noteIndex = 0
        for part in word.group.parts {
            let active = !steadyType && cue?.beat != nil && cue?.beat == part.beat
            let played = !steadyType && !row.next && (part.beat.map {
                $0.start.isFinite && $0.end.isFinite && $0.start < $0.end && $0.end <= time
            } ?? false)
            let foreground = active ? color.onLive : (played ? color.sung : color.waiting)
            cg.setFillColor(foreground.uiColor.cgColor)
            let x = word.baseX + part.x * row.size
            (active ? part.bold : part.plain).draw(in: cg, at: x, baseline: row.baseline, size: row.size)
            if part.note != nil {
                let rect = word.notes[noteIndex]
                let note = word.readings[noteIndex]
                noteIndex += 1
                let ratio = row.ruby / PosterPairText.em
                note.draw(in: cg, at: rect.minX - note.bounds.minX * ratio,
                          baseline: rect.minY + note.bounds.maxY * ratio, size: row.ruby)
            }
            if played && underline && !Self.framed.contains(theme) && !Self.linear.contains(theme) {
                cg.setFillColor(color.rule.uiColor.cgColor)
                cg.fill(CGRect(x: x, y: row.bottom + row.size * 0.09, width: part.width * row.size,
                               height: min(1.5, max(1, row.size * 0.016))))
            }
        }
        cg.restoreGState()
    }
}
