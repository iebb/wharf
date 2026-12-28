import UIKit

/// A vertical page is composed once, independently of the playhead. The source
/// groups still own the timings; neither a line break nor a reading creates a beat.
@MainActor struct PosterVertical {
    enum Style: Int {
        case manuscript = 5, noren = 11, front = 13
        var cap: CGFloat {
            switch self {
            case .manuscript: 0.20
            case .noren: 0.22
            case .front: 0.24
            }
        }
        var pitch: CGFloat {
            switch self {
            case .manuscript: 1.12
            case .noren: 1.03
            case .front: 1.04
            }
        }
        var air: CGFloat { self == .noren ? 0.06 : 0.13 }
    }

    struct Column {
        let box: CGRect
        let frame: CGRect  // base type; the reading rail is always on the right
        let next: Bool
        let words: [Word]
        let cloth: CGRect?
        var size: CGFloat { frame.width }
        var right: CGFloat { frame.maxX + (words.map(\.rail).max() ?? 0) }
    }

    struct Word {
        let group: PosterPairText.Word
        let frame: CGRect
        let rail: CGFloat
        let parts: [Part]
        var occupied: CGRect { CGRect(x: frame.minX, y: frame.minY, width: frame.width + rail, height: frame.height) }

        func live(at time: Double) -> PosterPairText.Beat? {
            parts.first { part in
                guard let beat = part.beat else { return false }
                return beat.start <= time && time < beat.end
            }?.beat
        }
    }

    struct Part {
        let beat: PosterPairText.Beat?
        let frame: CGRect
        let letters, notes: [Letter]
    }

    struct Letter {
        let plain, bold: PosterPairText.Glyphs
        private(set) var frame: CGRect
        let turn: Bool
        let offset: CGPoint
        let size: CGFloat

        func shifted(x: CGFloat, y: CGFloat) -> Self {
            var copy = self
            copy.frame = frame.offsetBy(dx: x, dy: y)
            return copy
        }

        /// Use the same nominal centre for both cuts. A small kana sits high
        /// and to the right; a stop goes in the upper right of its square.
        @MainActor init(_ ch: Character, plain: PosterPairText.Glyphs, bold: PosterPairText.Glyphs,
                        frame: CGRect) {
            func isolated(_ run: PosterPairText.Glyphs) -> PosterPairText.Glyphs {
                run.text.count == 1 ? run : .init(String(ch), run.face)
            }
            let a = isolated(plain), b = plain.face == bold.face ? a : isolated(bold)
            self.plain = a
            self.bold = b
            self.frame = frame
            turn = "ーｰ（）()「」『』【】〈〉《》…‥—―〜～“”〔〕［］｛｝".contains(ch)
            let shift: CGFloat = "、。，．".contains(ch) ? 0.6 :
                ("ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶ".contains(ch) ? 0.09 : 0)
            let ink = a.bounds.union(b.bounds)
            let em = PosterPairText.em
            let ratio = frame.width / max(em, ink.width, ink.height)
            size = em * ratio
            let half = frame.width * 0.5
            let x = (-max(a.advance, b.advance) / 2 + shift * em) * ratio
            let y = (0.36 - shift) * em * ratio
            offset = CGPoint(x: max(-half - ink.minX * ratio, min(x, half - ink.maxX * ratio)),
                             y: max(-half + ink.maxY * ratio, min(y, half + ink.minY * ratio)))
        }
    }

    let style: Style
    let columns: [Column]
    let firstBox, nextBox: CGRect
    let book: Bool
    let firstTarget, nextTarget: CGRect?
    let nextCount: Int
    let firstTimed: Bool
    let gridShift: CGFloat
    let grid: Grid?

    /// Measures below use the em of their own line. Refit if the absolute
    /// minimum for readings becomes binding as the type gets smaller.
    struct Line {
        let text: PosterPairText
        let box: CGRect
        let next: Bool
    }

    @MainActor struct Measure {
        struct Segment {
            let part: PosterPairText.Part
            let top, height, ruby, step, depth: CGFloat
        }
        struct Group {
            let word: PosterPairText.Word
            let segments: [Segment]
            let height, rail, gap: CGFloat
        }
        let line: Line
        let style: Style
        let groups: [Group]
        let pitch: CGFloat
        var tallest: CGFloat { groups.map(\.height).max() ?? 0 }
        var rail: CGFloat { groups.map(\.rail).max() ?? 0 }

        init(_ line: Line, style: Style, rubyMin: CGFloat, grid: Grid? = nil) {
            self.line = line
            self.style = style
            let pitch = grid.map { $0.square / $0.typeSize } ?? style.pitch
            self.pitch = pitch
            // On ruled paper a separator leaves whole empty squares. On an
            // unruled column keep the exact source gap, including half spaces.
            func gap(_ value: CGFloat) -> CGFloat {
                style == .manuscript ? ceil(value - 0.001) * pitch : value
            }
            groups = line.text.words.map { word in
                var y: CGFloat = 0, previous: CGFloat = 0, rail: CGFloat = 0, depth: CGFloat = 0
                var segments = [Segment]()
                for part in word.parts {
                    if !segments.isEmpty { y += gap(max(0, part.x - previous)) }
                    previous = part.x + part.width
                    let height = CGFloat(part.plain.text.count) * pitch
                    let n = CGFloat(part.note?.text.count ?? 0)
                    let ruby = n > 0 ? max(rubyMin, min(0.4, height * 1.3 / n)) : 0
                    let step = n > 0 ? max(1.02 * ruby, min(1.6 * ruby, height * 0.8 / n)) : 0
                    let length = max(0, n - 1) * step + ruby
                    if n > 0 {
                        rail = max(rail, style.air + ruby)
                        depth += length
                    }
                    segments.append(Segment(part: part, top: y, height: height, ruby: ruby, step: step, depth: length))
                    y += height
                }
                var height = max(y, depth)
                if style == .manuscript && depth > y { height = ceil(depth / pitch) * pitch }
                return Group(word: word, segments: segments, height: height, rail: rail, gap: gap(word.gap))
            }
        }

        func place(_ group: Group, x: CGFloat, y: CGFloat, size: CGFloat) -> Word {
            let body = CGRect(x: x, y: y, width: size, height: size * group.height)
            var remaining = group.segments.reduce(CGFloat.zero) { $0 + $1.depth }
            var edge: CGFloat = 0
            let parts = group.segments.map { segment in
                let p = segment.part
                let base = CGRect(x: x, y: y + segment.top * size, width: size, height: segment.height * size)
                let pitch = self.pitch * size
                let letters = p.plain.text.enumerated().map { i, ch in
                    let rect = CGRect(x: x, y: base.minY + CGFloat(i) * pitch, width: size, height: pitch)
                    return Letter(ch, plain: p.plain, bold: p.bold, frame: rect)
                }
                var notes = [Letter]()
                if let note = p.reading {
                    // Centre on the annotated stem only. Borrow room from the
                    // suffix if necessary, never from an adjacent word.
                    let ideal = segment.top + (segment.height - segment.depth) / 2
                    let start = max(edge, min(ideal, group.height - remaining))
                    let side = segment.ruby * size
                    for (i, ch) in note.plain.text.enumerated() {
                        let top = y + (start + CGFloat(i) * segment.step) * size
                        let rect = CGRect(x: base.maxX + style.air * size, y: top, width: side, height: side)
                        notes.append(Letter(ch, plain: note.plain, bold: note.bold, frame: rect))
                    }
                    edge = start + segment.depth
                    remaining -= segment.depth
                }
                return Part(beat: p.beat, frame: base, letters: letters, notes: notes)
            }
            return Word(group: group.word, frame: body, rail: group.rail * size, parts: parts)
        }
    }

    @MainActor struct Fit {
        let a: Measure
        let b: Measure?
        let size, ratio: CGFloat
        let plans: [Plan]
        let stacked: Bool
        let score: CGFloat
    }

    init(grid: Grid, columns: [Column], first: PosterPairText?, next: PosterPairText?) {
        style = .manuscript
        self.grid = grid
        self.columns = columns
        gridShift = 0
        book = false
        firstBox = grid.box
        nextBox = grid.footer
        firstTimed = first?.timed == true
        nextCount = next?.words.count ?? 0
        firstTarget = first == nil ? nil : grid.box
        nextTarget = next == nil ? nil : grid.footer
    }

    init?(first: PosterPairText?, next: PosterPairText?, theme: Int, firstBox: CGRect, nextBox: CGRect?,
          viewport: CGSize, scale: CGFloat, sideways: Bool) {
        guard let main = first ?? next, let style = Style(rawValue: theme), !firstBox.isEmpty,
              !firstBox.isInfinite, !main.words.isEmpty, !main.latin, next?.latin != true,
              main.japanese || next?.japanese == true else { return nil }
        let preview = first == nil ? nil : next
        let a = Line(text: main, box: firstBox, next: first == nil)
        let b = preview.map { Line(text: $0, box: nextBox ?? firstBox, next: true) }
        let factor = min(1.5, max(1, scale))
        let cap = min(viewport.width, viewport.height) * style.cap * factor
        let lowNext = (sideways ? CGFloat(22) : 17) * factor
        let low = first == nil ? lowNext : (sideways ? CGFloat(30) : 22) * factor
        let split = nextBox != nil
        guard cap.isFinite, cap >= low, b?.box.isEmpty != true else { return nil }
        // Manuscript is a single shared ruling, so both lines use the same
        // square. In the other two styles try 75% before the compact preview.
        let ratios: [CGFloat] = style == .manuscript ? [1] : b == nil ? [0.75] : [0.75, 0.68]
        var best: Fit?
        for ratio in ratios {
            let minimum = b == nil ? low : max(low, lowNext / ratio)
            var ceiling = cap
            for pass in 0...6 {
                let ruby = 11 * factor / (pass == 6 ? minimum : ceiling)
                let current = Measure(a, style: style, rubyMin: ruby)
                let following = b.map { Measure($0, style: style, rubyMin: ruby / ratio) }
                let fit = style == .noren
                    ? Self.clothFit(current, following, book: split, cap: ceiling, ratio: ratio)
                    : Self.paperFit(current, following, book: split, cap: ceiling, ratio: ratio)
                guard let fit, fit.size >= minimum else { break }
                let needsRefit = current.rail > 0 || (following?.rail ?? 0) > 0
                if pass < 6, needsRefit, fit.size < ceiling - 0.001 {
                    ceiling = fit.size
                    continue
                }
                if fit.score > (best?.score ?? 0) { best = fit }
                break
            }
        }
        guard let fit = best else { return nil }
        let columns = style == .noren ? Self.hang(fit, book: split) : Self.printColumns(fit, book: split)
        guard !columns.isEmpty else { return nil }
        self.style = style
        grid = nil
        self.columns = columns
        self.firstBox = firstBox
        self.nextBox = nextBox ?? firstBox
        book = split
        firstTimed = first?.timed == true
        nextCount = next?.words.count ?? 0
        // A normal reading ends at +0.53 em, while a centred neighbour's
        // square starts at +0.50. Offset the ruling, not either glyph rail.
        let rail = max(fit.a.rail, fit.b?.rail ?? 0)
        gridShift = min(0.03, max(0, rail - 0.5)) * fit.size
        if b == nil {
            firstTarget = first == nil ? nil : firstBox
            nextTarget = first == nil ? firstBox : nil
        } else if let nextBox {
            firstTarget = firstBox
            nextTarget = nextBox
        } else if fit.stacked, let rod = columns.first(where: { $0.next })?.cloth?.minY {
            let pair = firstBox.divided(atDistance: rod - firstBox.minY, from: .minYEdge)
            firstTarget = pair.slice
            nextTarget = pair.remainder
        } else {
            guard let current = columns.last(where: { !$0.next }), let following = columns.first(where: { $0.next })
            else { return nil }
            let x = ((current.cloth?.minX ?? current.frame.minX) + (following.cloth?.maxX ?? following.right)) / 2
            let pair = firstBox.divided(atDistance: firstBox.maxX - x, from: .maxXEdge)
            firstTarget = pair.slice
            nextTarget = pair.remainder
        }
    }
}
