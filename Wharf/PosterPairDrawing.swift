import UIKit

@MainActor struct PosterPairDrawing {
    typealias Ink = LyricMVPalette.Swatch
    typealias Row = PosterPairLayout.Row
    typealias Word = PosterPairLayout.Word

    struct Tone {
        let ground, full, waiting, sung, rule, live, onLive, washed, onWash: Ink

        init(inks: LyricMVInks, surface: Ink, signal: Ink, route: Bool, next: Bool, plainSignal: Bool = false) {
            let high = inks.highContrast
            func ink(_ base: Ink) -> Ink {
                let a: Ink = high ? .blackPoint : inks.dark
                let b: Ink = high ? .paperWhite : inks.paper
                let stronger = a.contrast(with: base) > b.contrast(with: base) ? a : b
                return stronger.readable(on: base)
            }
            func plate(_ base: Ink, _ target: Double) -> Ink {
                base.separated(from: ink(base), by: high ? 7 : target)
            }
            func quiet(_ base: Ink, _ minimum: Double) -> Ink {
                let original = ink(base)
                if high { return original }
                var color = original
                for step in 1...31 {
                    let tint = original.mixed(with: base, amount: 0.02 * Double(step))
                    if tint.contrast(with: base) < minimum { break }
                    color = tint
                }
                return color
            }
            let bg = route ? plate(surface, next ? 4.8 : 5.6) : surface
            ground = bg
            full = ink(bg)
            waiting = quiet(bg, next ? 4.6 : 5.6)
            let accent = inks.now.readable(on: bg)
            sung = high ? full : waiting.mixed(with: accent, amount: 0.55).readable(on: bg)
            washed = route ? plate(bg.mixed(with: signal, amount: 0.3), 5.6) : bg
            onWash = quiet(washed, 5.6)
            rule = route ? quiet(washed, high ? 4.6 : 3.2) : accent
            live = plate(signal, 4.6)
            onLive = plainSignal ? full : ink(live)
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
    let picture: UIImage?
    var theme: Int { layout.style.theme }
    let page: PosterPairPage
    let inks: LyricMVInks
    let quiet, reduced: Bool
    let reveal: PosterPairPage.Arrival?
    let exit: PosterExit?
    let until: Double?
    let tones: [Tone]
    let sea: [Ink]
    let oldSea: [Ink]
    var layout: PosterPairLayout { page.layout }

    init(frame: PosterFrame, page: PosterPairPage, reduced: Bool, reveal: PosterPairPage.Arrival?) {
        self.page = page
        picture = frame.picture
        self.reduced = reduced
        quiet = frame.cue.isQuiet
        self.reveal = reduced ? nil : reveal
        exit = reduced ? nil : frame.exit
        let g = frame.inks
        inks = g
        let route = page.layout.style.route
        let water = Self.water(g)
        sea = water
        oldSea = frame.exit.map { Self.water($0.inks) } ?? []
        let theme = page.layout.style.theme
        let pair = route || theme == 14
        tones = !pair ? [] : page.layout.rows.map { row in
            let bg = water[Self.level(row, layout: page.layout) % water.count]
            let plate = g.groundRole == .paper ? g.ground : g.paper
            let col = row.next && g.groundRole != .paper ? plate.mixed(with: g.ground, amount: 0.3) : plate
            let red = g.hot.red - bg.red, green = g.hot.green - bg.green, blue = g.hot.blue - bg.blue
            let far = red * red + green * green + blue * blue > 0.186
            let signal = far ? g.hot : (g.paper.contrast(with: bg) > g.dark.contrast(with: bg) ? g.paper : g.dark)
            return Tone(inks: g, surface: route ? col : bg, signal: route ? g.sig : signal, route: route, next: row.next)
        }
        var deadline = reveal?.end ?? 0
        if let change = frame.exit?.change { deadline = max(deadline, change.start + change.duration) }
        // Clock only the tail of motion already under way. The player's
        // boundary observer wakes a new drawing at every new word. A change
        // of page or a seek discards this deadline with the old drawing.
        if !pair {
            for span in frame.cue.spans where span.start <= frame.time {
                let end: Double
                switch theme {
                case 10: end = span.end + 0.22
                case 17: end = span.end + 0.26
                case 21: end = span.end
                default: end = span.start + 1.4
                }
                deadline = max(deadline, end)
            }
        }
        for row in page.layout.rows where pair && !row.next {
            for run in Self.runs(row) where run.start <= frame.time {
                let end = route ? run.start + run.span + max(0.7, 0.44 + 0.5 * run.hold) : run.start + run.life
                deadline = max(deadline, end)
            }
        }
        until = !reduced && deadline > frame.time ? deadline : nil
    }

    struct Run {
        let origin: CGRect
        let start, span, hold: Double
        var big: Double { max(hold, min(1, span / 0.6)) }
        var life: Double { 0.5 + span + 0.6 * big }
    }

    static func runs(_ row: Row) -> [Run] {
        var result = [Run]()
        let timed = row.words.filter { $0.group.start != nil }
        var i = 0
        while i < timed.count {
            let word = timed[i]
            var j = i
            while j + 1 < timed.count, let a = timed[j].group.start, let b = timed[j + 1].group.start,
                  b <= (a + 0.27).nextUp { j += 1 }
            if let start = word.group.start, let last = timed[j].group.start, let end = timed[j].group.end {
                let hold = min(1, max(0, (end - last - 0.45) / 0.7))
                result.append(Run(origin: word.frame, start: start, span: last - start, hold: hold))
            }
            i = j + 1
        }
        return result
    }

    static func out(_ value: CGFloat) -> CGFloat {
        let v = min(1, max(0, 1 - value))
        return 1 - v * v * v
    }

    func draw(_ cg: CGContext, bounds: CGRect, at time: Double) {
        let w = exit?.change.fraction(at: time) ?? 1
        let cut = w * w * (3 - 2 * w)
        cg.setFillColor(inks.ground.uiColor.cgColor)
        cg.fill(bounds)
        if theme != 14 && theme != 23 {
            cg.saveGState()
            if let vertical = layout.vertical {
                vertical.draw(cg, bounds: bounds, drawing: self, time: time)
            } else {
                switch theme {
                case 1, 6, 7, 8, 9, 15: film(cg, bounds: bounds, time: time, cut: cut)
                case 3, 4, 5, 10, 11, 24: paperArt(cg, bounds: bounds, time: time, cut: cut)
                case 2, 12, 16, 17, 18, 22: signs(cg, bounds: bounds, time: time, cut: cut)
                case 13, 19, 20, 21: coverArt(cg, bounds: bounds, time: time, cut: cut)
                default: assertionFailure("Unexpected poster style")
                }
            }
            cg.restoreGState()
            if exit != nil { pageChange(cg, bounds: bounds, time: time, cut: cut) }
            return
        }
        if layout.style.route {
            route(cg, bounds: bounds, time: time, cut: cut)
        } else {
            tide(cg, bounds: bounds, time: time, cut: cut)
        }
        for row in layout.rows where !(row.next && exit != nil) {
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
        let plan = Tone(inks: inks, surface: ground, signal: signal ?? inks.sig,
                        route: true, next: next, plainSignal: signal == nil)
        if materials.entries.count < 48 {
            materials.entries.append(.init(ground: ground, signal: signal, next: next, tone: plan))
        }
        return plan
    }

    private func current(_ word: Word, row: Row, time: Double) -> LyricMVCue.Interval? {
        guard !row.next, !quiet else { return nil }
        return word.group.parts.first { part in
            guard let beat = part.beat else { return false }
            return beat.start <= time && time < beat.end
        }?.beat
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
        let active = lit(word, row: row, time: time)
        cg.saveGState()
        if layout.style.route {
            let wash = sung(word, row: row, time: time)
            station(cg, row: row, word: word, color: active ? color.live : (wash ? color.washed : color.ground),
                    opacity: opacity(word, row: row, time: time))
        } else {
            ride(cg, row: row, index: index, fill: active ? color.live : nil)
        }
        // Tide draws both the plate and its text on the same tangent.
        paint(cg, row: row, word: word, tone: color, time: time)
        cg.restoreGState()
    }

    func paint(_ cg: CGContext, row: Row, word: Word, tone color: Tone, time: Double, underline: Bool = true) {
        let alpha = opacity(word, row: row, time: time)
        guard alpha > 0 else { return }
        let group = word.group
        let live = current(word, row: row, time: time)
        let lineOnly = !row.next && !quiet && !layout.firstTimed
        let wash = layout.style.route && sung(word, row: row, time: time)
        cg.saveGState()
        cg.setAlpha(alpha)
        var noteIndex = 0
        for part in group.parts {
            let active = live != nil && live == part.beat
            let played = !row.next && (part.beat?.end ?? .infinity) <= time
            let foreground: Ink
            if live != nil { foreground = color.onLive }
            else if lineOnly { foreground = color.full }
            else if wash { foreground = color.onWash }
            else { foreground = played ? color.sung : color.waiting }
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
            if played && underline {
                cg.setFillColor((live == nil ? color.rule : color.onLive).uiColor.cgColor)
                cg.fill(CGRect(x: x, y: row.bottom + row.size * 0.09, width: part.width * row.size,
                               height: max(1.75, row.size * 0.034)))
            }
        }
        cg.restoreGState()
    }
}
