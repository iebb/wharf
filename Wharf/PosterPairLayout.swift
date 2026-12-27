import SwiftUI

/// A measured, immutable two-line print. The scene, the words and the two
/// original seek actions all consume this same coordinate space.
@MainActor struct PosterPairLayout {
    struct Word {
        let group: PosterPairText.Word
        let frame: CGRect
        let notes: [CGRect]
        let readings: [PosterPairText.Glyphs]
        let baseX: CGFloat
    }
    struct Row {
        let next: Bool
        let index: Int
        let size, ruby: CGFloat
        let top, baseline, inkTop, bottom: CGFloat
        let zone: CGRect
        let box: CGRect
        let words: [Word]
        let pad: CGFloat
        let hillRadius: CGFloat?
        var mid: CGFloat { (top + bottom) / 2 }
        var first: CGFloat { words[0].frame.minX - pad }
        var last: CGFloat { words[words.count - 1].frame.maxX + pad }
    }

    let style: Style
    let size, viewport: CGSize
    let rows: [Row]
    let vertical: PosterVertical?
    let pictureRect: CGRect?
    let matchboxFrames: [CGRect]
    let firstTarget, nextTarget: CGRect?
    let firstTimed: Bool
    let nextCount: Int
    let book: Bool
    let phase: Int

    private struct Plan {
        let pieces: [Range<Int>]
        let ceiling, balance: CGFloat
        var merit: CGFloat { (1 - 0.03 * CGFloat(pieces.count - 1)) * balance }
    }

    /// Work in em except for minimum-sized readings. For a given word the
    /// required width is max(em width × point size, minimum reading width).
    @MainActor private struct Measure {
        let text: PosterPairText
        let style: Style
        let panel: Panel
        let minimumRuby: CGFloat
        let plans: [[Plan]]

        init(_ text: PosterPairText, style: Style, panel: Panel, minimumRuby: CGFloat) {
            self.text = text
            self.style = style
            self.panel = panel
            self.minimumRuby = minimumRuby
            let widths = text.words.map { $0.measure(size: 1, ruby: 0.4).width }
            let minima = text.words.map { $0.measure(size: 0, ruby: minimumRuby).width }
            let readings = widths.indices.filter { minima[$0] > 0 }.sorted {
                minima[$0] * widths[$1] > minima[$1] * widths[$0]
            }
            var prefix: [CGFloat] = [0]
            for (i, word) in text.words.enumerated() {
                let step = widths[i] + 2 * style.pad + style.gap + word.gap
                prefix.append(prefix[i] + step)
            }
            let count = widths.count
            func width(_ piece: Range<Int>) -> CGFloat {
                let start = piece.lowerBound, end = piece.upperBound
                // A wrap replaces the separator between those two words. A
                // literal space at the very start or end remains in the line.
                let gap = start == 0 ? 0 : text.words[start].gap
                let tail = end == count ? text.trailing : 0
                return prefix[end] - prefix[start] - style.gap - gap + tail
            }
            func limit(_ piece: Range<Int>, width: CGFloat) -> CGFloat {
                // Once a reading hits the floor its width is fixed. Subtract
                // those fixed widths largest breakpoint first. This avoids an
                // iterative refit which can drop a perfectly legible preview.
                var available = panel.box.width, slope = width
                for i in readings where piece.contains(i) {
                    if available * widths[i] >= slope * minima[i] { break }
                    available -= minima[i]
                    if available < 0 { return 0 }
                    slope -= widths[i]
                }
                return slope > 0 ? available / slope : .greatestFiniteMagnitude
            }
            var plans = [[Plan]](repeating: [], count: 3)
            func consider(_ pieces: [Range<Int>]) {
                var low = CGFloat.greatestFiniteMagnitude, high: CGFloat = 0
                var ceiling = CGFloat.greatestFiniteMagnitude
                for piece in pieces {
                    let w = width(piece)
                    low = min(low, w)
                    high = max(high, w)
                    ceiling = min(ceiling, limit(piece, width: w))
                }
                guard high > 0, ceiling > 0 else { return }
                let balance = 0.93 + 0.07 * low / high
                plans[pieces.count - 1].append(Plan(pieces: pieces, ceiling: ceiling, balance: balance))
            }
            consider([0..<count])
            let words = Array(1..<count)
            let phrases = words.filter { text.words[$0].phrase }
            let cuts = phrases.count >= 2 ? phrases : words
            for (i, a) in cuts.enumerated() {
                consider([0..<a, a..<count])
                for b in cuts.dropFirst(i + 1) { consider([0..<a, a..<b, b..<count]) }
            }
            self.plans = plans.filter { !$0.isEmpty }
        }

        func ruby(_ size: CGFloat) -> CGFloat { max(0.4 * size, minimumRuby) }

        func head(_ size: CGFloat) -> CGFloat {
            guard text.rubyAscent > 0 else { return 0 }
            return max(1, text.rubyAscent + text.rubyDescent) * ruby(size) + 0.06 * size
        }

        func block(_ count: Int, at size: CGFloat) -> CGFloat {
            let height = head(size) + (text.ascent + text.descent) * size
            return CGFloat(count) * height + CGFloat(count - 1) * style.lead * size
        }

        /// Reserve the mark only where it would leave the artwork zone. In
        /// particular, an inset or a cover gutter is not added a second time.
        func edges(_ size: CGFloat, last: CGFloat?) -> (top: CGFloat, bottom: CGFloat) {
            let top = max(panel.box.minY, panel.zone.minY + style.top * size)
            let foot = style.theme == 1 && last != nil ? 0.16 : style.bottom
            let end = panel.hillRadius == nil ? panel.zone.maxY : panel.box.maxY
            let edge = end - foot * (last ?? size)
            return (top, min(panel.box.maxY, edge))
        }

        func put(_ plan: Plan, size: CGFloat, y: CGFloat, next: Bool, offset: Int, total: Int) -> [Row] {
            let head = self.head(size), small = ruby(size), box = panel.box
            let step = head + (text.ascent + text.descent + style.lead) * size
            var result = [Row]()
            for (i, piece) in plan.pieces.enumerated() {
                let n = i + offset
                let top = y + CGFloat(i) * step
                let inkTop = top + head
                let base = inkTop + text.ascent * size
                let bottom = base + text.descent * size
                let noteBase = inkTop - 0.06 * size - text.rubyDescent * small
                let measured = piece.map { text.words[$0].measure(size: size, ruby: small, spread: true) }
                func gap(_ j: Int) -> CGFloat {
                    j == piece.lowerBound && j != 0 ? 0 : text.words[j].gap
                }
                var width = piece.upperBound == text.words.count ? text.trailing * size : 0
                for (j, value) in zip(piece, measured) {
                    let between = j == piece.lowerBound ? 0 : style.gap
                    width += value.width + (2 * style.pad + between + gap(j)) * size
                }
                var x = box.minX + max(0, box.width - width) * style.alignment(n, of: total)
                var words = [Word]()
                for (j, measure) in zip(piece, measured) {
                    let group = text.words[j]
                    x += (gap(j) + style.pad) * size
                    let wordTop = measure.notes.isEmpty ? inkTop : top
                    let frame = CGRect(x: x, y: wordTop, width: measure.width, height: bottom - wordTop)
                    let notes = zip(measure.notes, measure.glyphs).map { place, glyphs in
                        let ratio = small / PosterPairText.em
                        return CGRect(x: x + place.midX - glyphs.bounds.width * ratio / 2,
                                      y: noteBase - glyphs.bounds.maxY * ratio,
                                      width: glyphs.bounds.width * ratio, height: glyphs.bounds.height * ratio)
                    }
                    words.append(Word(group: group, frame: frame, notes: notes, readings: measure.glyphs,
                                      baseX: x + (measure.width - group.width * size) / 2))
                    x += measure.width + (style.gap + style.pad) * size
                }
                result.append(Row(next: next, index: n, size: size, ruby: small, top: top, baseline: base,
                                  inkTop: inkTop, bottom: bottom, zone: panel.zone, box: box, words: words,
                                  pad: style.pad * size, hillRadius: panel.hillRadius))
            }
            return result
        }
    }

    private struct Fit {
        let a: Plan, b: Plan?
        let size, preview, score: CGFloat
    }

    /// All partitions with the same row count have the same height. Find the
    /// height cap just once for each count, including any minimum-size ruby.
    private static func fit(_ a: Measure, _ b: Measure?, cap: CGFloat, floor: CGFloat, nextFloor: CGFloat) -> Fit? {
        var best: Fit?
        // In a stack only the width and number of rows of the preview affect
        // the score. Never take a quadratic product of both lines' splits.
        let choices: [Plan?] = b?.plans.map { group in
            group.max { lhs, rhs in
                lhs.ceiling == rhs.ceiling ? lhs.balance < rhs.balance : lhs.ceiling < rhs.ceiling
            }
        } ?? [nil]
        let ratios: [CGFloat] = b == nil ? [0.75] : [0.75, 0.68]
        for ratio in ratios {
            let minimum = b == nil ? floor : max(floor, nextFloor / ratio)
            for group in a.plans {
                guard let rows = group.first?.pieces.count else { continue }
                for q in choices {
                    func fits(_ size: CGFloat) -> Bool {
                        var h = a.block(rows, at: size)
                        if let b, let q { h += a.style.mid * size + b.block(q.pieces.count, at: size * ratio) }
                        let edges = a.edges(size, last: q == nil ? nil : size * ratio)
                        return h <= edges.bottom - edges.top
                    }
                    var limit = cap
                    if let q { limit = min(limit, q.ceiling / ratio) }
                    guard limit >= minimum, fits(minimum) else { continue }
                    if !fits(limit) {
                        var low = minimum, high = limit
                        for _ in 0..<22 {
                            let mid = (low + high) / 2
                            if fits(mid) { low = mid } else { high = mid }
                        }
                        limit = low
                    }
                    let preview = 0.98 + 0.02 / CGFloat(q?.pieces.count ?? 1)
                    let fine: CGFloat = ratio == 0.75 ? 1 : 0.95
                    for p in group {
                        let size = min(limit, p.ceiling)
                        guard size >= minimum else { continue }
                        let score = size * p.merit * preview * fine
                        if score > (best?.score ?? 0) {
                            best = Fit(a: p, b: q, size: size, preview: size * ratio, score: score)
                        }
                    }
                }
            }
        }
        return best
    }

    init?(first: PosterPairText?, next: PosterPairText?, phase: Int, route: Bool, size: CGSize,
          viewport: CGSize, panes: LyricMVPanes?, bleed: CGFloat, scale: CGFloat) {
        self.init(first: first, next: next, phase: phase, theme: route ? 23 : 14, size: size,
                  viewport: viewport, panes: panes, bleed: bleed, scale: scale)
    }

    init?(first: PosterPairText?, next: PosterPairText?, phase: Int, theme: Int, size: CGSize,
          viewport: CGSize, panes: LyricMVPanes?, bleed: CGFloat, scale: CGFloat) {
        guard let main = first ?? next, size.width >= 170, size.height >= 88,
              size.width.isFinite, size.height.isFinite, (1...24).contains(theme) else { return nil }
        let second = first == nil ? nil : next
        let style = Style(theme: theme)
        let view = viewport == .zero ? size : viewport
        let short = min(view.width, view.height)
        guard short.isFinite, short > 0 else { return nil }
        // A compact sideways stage (including a tent or tabletop) is viewed
        // from farther away. A wide, fully open sheet isn't a sideways phone.
        let sideways = panes == nil && view.width > view.height * 1.2 && view.height < 480
        let factor = min(1.5, max(1, scale))
        self.size = size
        self.viewport = view
        self.style = style
        self.phase = phase
        if [5, 11, 13].contains(theme), !main.latin, second?.latin != true,
           main.japanese || second?.japanese == true {
            let page = Ground(size: size, panes: panes, bleed: bleed, style: style, phase: phase, short: short, vertical: true)
            if let print = PosterVertical(first: first, next: next, theme: theme, firstBox: page.main.box,
                                          nextBox: page.other?.box, viewport: view, scale: factor, sideways: sideways) {
                vertical = print
                firstTarget = print.firstTarget
                nextTarget = print.nextTarget
                firstTimed = print.firstTimed
                nextCount = print.nextCount
                rows = []
                book = page.other != nil
                pictureRect = page.picture
                matchboxFrames = []
                return
            }
        }
        // An unsuccessful vertical setting falls back to a fresh left-to-right
        // page (including the correct first pane and cover on Front Page).
        vertical = nil
        let page = Ground(size: size, panes: panes, bleed: bleed, style: style, phase: phase, short: short, vertical: false)
        guard page.main.box.size.height > 0, !page.main.box.isEmpty, page.other?.box.isEmpty != true else { return nil }
        let book = page.other != nil
        self.book = book
        pictureRect = page.picture
        matchboxFrames = [page.main.matchbox, page.other?.matchbox].compactMap { $0 }
        let cap = short * style.cap * (sideways ? 1.1 : 1) * (theme == 7 ? 1 : factor)
        let floorB = (sideways ? 22 : 17) * factor
        let floorA = first == nil ? floorB : (sideways ? 30 : 22) * factor
        let a = Measure(main, style: style, panel: page.main, minimumRuby: 12 * factor)
        let b = second.map { Measure($0, style: style, panel: page.other ?? page.main, minimumRuby: 12 * factor) }
        guard var fit = Self.fit(a, book ? nil : b, cap: cap, floor: floorA, nextFloor: floorB) else { return nil }
        if book, let b {
            // Each leaf has its own best split. Keep any intermediate ratio
            // up to 75%; shrink the first leaf only when 68% won't fit.
            guard let other = Self.fit(b, nil, cap: fit.size * 0.75, floor: max(floorB, floorA * 0.68), nextFloor: 0)
            else { return nil }
            fit = Fit(a: fit.a, b: other.a, size: min(fit.size, other.size / 0.68), preview: other.size, score: fit.score)
        }
        let s = fit.size, t = fit.preview
        let count = fit.a.pieces.count + (fit.b?.pieces.count ?? 0)
        let hA = a.block(fit.a.pieces.count, at: s)
        let hB = fit.b.flatMap { q in b.map { $0.block(q.pieces.count, at: t) } } ?? 0
        let stacked = hB > 0 && !book
        let mid = stacked ? style.mid * s : 0
        let total = hA + mid + (stacked ? hB : 0)
        let edges = a.edges(s, last: stacked ? t : nil)
        let box = page.main.box
        let free = max(0, edges.bottom - edges.top - total)
        let more = stacked ? min(free, (box.height - total) * 0.5, s * 0.7) : 0
        let desired = box.minY + (box.height - total - more) * (book ? 0.5 : style.ay)
        let y = max(edges.top, min(desired, edges.bottom - total - more))
        var rows = a.put(fit.a, size: s, y: y, next: first == nil, offset: 0, total: count)
        let target = page.main.target
        if let b, let plan = fit.b {
            let edge = b.edges(t, last: nil)
            let centered = max(edge.top, min(b.panel.box.midY - hB / 2, edge.bottom - hB))
            let otherY = book ? centered : y + hA + mid + more
            rows += b.put(plan, size: t, y: otherY, next: true, offset: rows.count, total: count)
            if let other = page.other {
                firstTarget = target
                nextTarget = other.target
            } else {
                let split = max(44, min(target.height - 44, (y + hA + otherY) / 2))
                let hits = target.divided(atDistance: split, from: .minYEdge)
                firstTarget = hits.slice
                nextTarget = hits.remainder
            }
        } else {
            firstTarget = first == nil ? nil : target
            nextTarget = first == nil ? target : nil
        }
        self.rows = rows
        firstTimed = first?.timed == true
        nextCount = next?.words.count ?? 0
    }
}
