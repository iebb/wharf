import SwiftUI

/// A measured, immutable two-line print. The scene, the words and the two
/// original seek actions all consume this same coordinate space.
@MainActor struct PosterPairLayout {
    struct Reading {
        let cuts: PosterPairText.Cuts
        let frame: CGRect
        let origin: CGPoint

        func glyphs(active: Bool) -> PosterPairText.Glyphs {
            active ? cuts.bold : cuts.plain
        }
    }
    struct Word {
        let group: PosterPairText.Word
        let frame: CGRect
        let ruby: [Reading]
        var notes: [CGRect] { ruby.map(\.frame) }
        var readings: [PosterPairText.Glyphs] { ruby.map(\.cuts.plain) }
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
    let pictureScale: CGFloat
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
        let minimumRuby, rubyScale, wordGap: CGFloat
        let plans: [[Plan]]

        init(_ text: PosterPairText, style: Style, panel: Panel, minimumRuby: CGFloat,
             rubyScale: CGFloat = 0.4, maxRows: Int = 3, extraGap: CGFloat = 0) {
            self.text = text
            self.style = style
            self.panel = panel
            self.minimumRuby = minimumRuby
            self.rubyScale = rubyScale
            let wordGap = style.gap + extraGap
            self.wordGap = wordGap
            let widths = text.words.map { $0.measure(size: 1, ruby: rubyScale).width }
            let minima = text.words.map { $0.measure(size: 0, ruby: minimumRuby).width }
            let readings = widths.indices.filter { minima[$0] > 0 }.sorted {
                minima[$0] * widths[$1] > minima[$1] * widths[$0]
            }
            var prefix: [CGFloat] = [0]
            for (i, word) in text.words.enumerated() {
                let step = widths[i] + 2 * style.pad + wordGap + word.gap
                prefix.append(prefix[i] + step)
            }
            let count = widths.count
            func width(_ piece: Range<Int>) -> CGFloat {
                let start = piece.lowerBound, end = piece.upperBound
                // A wrap replaces the separator between those two words. A
                // literal space at the very start or end remains in the line.
                let gap = start == 0 ? 0 : text.words[start].gap
                let tail = end == count ? text.trailing : 0
                return prefix[end] - prefix[start] - wordGap - gap + tail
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
            for (i, a) in cuts.enumerated() where maxRows >= 2 {
                consider([0..<a, a..<count])
                if maxRows >= 3 {
                    for b in cuts.dropFirst(i + 1) { consider([0..<a, a..<b, b..<count]) }
                }
            }
            self.plans = plans.filter { !$0.isEmpty }
        }

        func ruby(_ size: CGFloat) -> CGFloat { max(rubyScale * size, minimumRuby) }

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

        func put(_ plan: Plan, size: CGFloat, y: CGFloat, next: Bool, offset: Int, total: Int,
                 pitch: CGFloat? = nil) -> [Row] {
            let head = self.head(size), small = ruby(size), box = panel.box
            let step = pitch ?? (head + (text.ascent + text.descent + style.lead) * size)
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
                    let between = j == piece.lowerBound ? 0 : wordGap
                    width += value.width + (2 * style.pad + between + gap(j)) * size
                }
                var x = box.minX + max(0, box.width - width) * style.alignment(n, of: total)
                var words = [Word]()
                for (j, measure) in zip(piece, measured) {
                    let group = text.words[j]
                    x += (gap(j) + style.pad) * size
                    let wordTop = measure.notes.isEmpty ? inkTop : top
                    let frame = CGRect(x: x, y: wordTop, width: measure.width, height: bottom - wordTop)
                    let ruby = zip(measure.notes, measure.glyphs).map { place, cuts in
                        let ratio = small / PosterPairText.em, ink = cuts.bounds
                        let box = CGRect(x: x + place.midX - ink.width * ratio / 2,
                                         y: noteBase - ink.maxY * ratio,
                                         width: ink.width * ratio, height: ink.height * ratio)
                        return Reading(cuts: cuts, frame: box,
                                       origin: CGPoint(x: box.minX - ink.minX * ratio, y: noteBase))
                    }
                    words.append(Word(group: group, frame: frame, ruby: ruby,
                                      baseX: x + (measure.width - group.width * size) / 2))
                    x += measure.width + (wordGap + style.pad) * size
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
    private static func fit(_ a: Measure, _ b: Measure?, cap: CGFloat, floor: CGFloat, nextFloor: CGFloat,
                            nextCap: CGFloat = .infinity, manuscriptPitch: CGFloat? = nil) -> Fit? {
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
                        if let manuscriptPitch {
                            // Reserve the widest cue rail on both sides before
                            // centring the complete ink + ruby in a ruled row.
                            let rail = PosterPairDrawing.Rail(theme: 5, size: size)
                            let rim = max(0.06 * size, rail.resting / 2 + 0.5)
                            let air = rim + max(rail.resting, rail.travelled) / 2 + 1
                            return a.block(1, at: size) + 2 * air <= manuscriptPitch
                        }
                        var h = a.block(rows, at: size)
                        if let b, let q { h += a.style.mid * size + b.block(q.pieces.count, at: size * ratio) }
                        let edges = a.edges(size, last: q == nil ? nil : size * ratio)
                        return h <= edges.bottom - edges.top
                    }
                    var limit = cap
                    if let q { limit = min(limit, min(q.ceiling, nextCap) / ratio) }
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

    /// Latin or mixed text runs horizontally over the stationary ruling.
    /// The short preview uses the existing word and ruby measurement, so it
    /// has exactly the same source grouping and reveal indices as other pages.
    private static func manuscript(first: PosterPairText?, next: PosterPairText?, grid: PosterVertical.Grid,
                                   style: Style, scale: CGFloat) -> (vertical: PosterVertical, rows: [Row])? {
        var rows = [Row]()
        let columns = first.flatMap { $0.latin ? nil : PosterVertical.manuscriptColumns($0, grid: grid) }
        if let first, columns == nil {
            let panel = Panel(target: grid.box, zone: grid.box, style: style, book: false)
            // The fixed gap belongs to the setting, not the lyric or its
            // source intervals. Leave it between measured reading envelopes.
            let line = Measure(first, style: style, panel: panel, minimumRuby: 11, extraGap: 0.16)
            let aligned = fit(line, nil, cap: grid.typeSize, floor: 22, nextFloor: 0, manuscriptPitch: grid.square)
            // On very dense grids, prefer readable horizontal type to forcing
            // ink and readings into a square smaller than the minimum setting.
            guard let print = aligned ?? fit(line, nil, cap: grid.typeSize, floor: 22, nextFloor: 0) else { return nil }
            let count = print.a.pieces.count
            let y: CGFloat
            if aligned != nil {
                let top = CGFloat((grid.rows - count) / 2) * grid.square
                y = top + (grid.square - line.block(1, at: print.size)) / 2
            } else {
                let edges = line.edges(print.size, last: nil)
                let h = line.block(count, at: print.size)
                y = max(edges.top, min(grid.box.midY - h / 2, edges.bottom - h))
            }
            rows = line.put(print.a, size: print.size, y: y, next: false, offset: 0, total: count,
                            pitch: aligned == nil ? nil : grid.square)
        }
        if let next {
            let panel = Panel(target: grid.footer, zone: grid.footer, style: style, book: false)
            let line = Measure(next, style: style, panel: panel, minimumRuby: 11,
                               rubyScale: 0.42, maxRows: grid.previewRows)
            // At large type, use the footer's spare leading before changing
            // the size of any square or dropping an otherwise printable row.
            let cap = min(40, grid.previewSize * scale)
            guard let print = fit(line, nil, cap: cap, floor: 17, nextFloor: 0) else {
                // The footer cannot borrow a third row from the grid. Keep the
                // existing current setting; only a preview-only page needs the
                // full-page fallback. The queued cue still owns its real onset.
                guard first != nil else { return nil }
                return (PosterVertical(grid: grid, columns: columns ?? [], first: first, next: nil), rows)
            }
            let count = print.a.pieces.count, h = line.block(count, at: print.size)
            let edges = line.edges(print.size, last: nil)
            let y = max(edges.top, edges.bottom - h)
            rows += line.put(print.a, size: print.size, y: y, next: true, offset: rows.count, total: rows.count + count)
        }
        return (PosterVertical(grid: grid, columns: columns ?? [], first: first, next: next), rows)
    }

    private var pointSizes: (first: CGFloat, last: CGFloat) {
        (vertical?.columns.first?.size ?? rows.first?.size ?? 0,
         rows.last?.size ?? vertical?.columns.last?.size ?? 0)
    }

    init?(first: PosterPairText?, next: PosterPairText?, phase: Int, theme: Int, size: CGSize,
          viewport: CGSize, panes: LyricMVPanes?, bleed: CGFloat, scale: CGFloat, grid: PosterVertical.Grid? = nil) {
        // The picture belongs to the stage, not the cue. Even the fallback
        // setting measures its words in the requested artwork reservation.
        let requested = min(1.5, max(1, scale))
        var grid = grid
        if grid == nil, theme == 5, panes == nil, first?.japanese == true || next?.japanese == true {
            // A stand-alone page has no document. Use both lines for the same fit.
            let lines = [first, next].compactMap { $0 }
            grid = PosterVertical.Manuscript(lines: lines).grid(size: size, viewport: viewport == .zero ? size : viewport)
        }
        func setting(_ factor: CGFloat, minimum: CGFloat, baseline: Self? = nil) -> Self? {
            Self(first: first, next: next, phase: phase, theme: theme, size: size, viewport: viewport,
                 panes: panes, bleed: bleed, artworkScale: requested, factor: factor, minimum: minimum,
                 baseline: baseline?.pointSizes, grid: grid)
        }
        let standard = setting(1, minimum: 1)
        // The ruling and reading lanes are a document-level decision. A new
        // line cannot independently trade grid height for a larger footer.
        if let standard, standard.vertical?.grid != nil {
            self = standard
            return
        }
        if requested > 1 {
            // A higher ruby floor or a new wrap can make either line smaller.
            // Try the larger setting with ordinary minimums before giving up
            // the extra room, and never lose a printable pair to fit(nil).
            for minimum in [requested, 1] {
                guard let page = setting(requested, minimum: minimum, baseline: standard) else { continue }
                if let standard {
                    // A failed vertical setting must not move Front Page's
                    // picture to the other leaf when trying a larger print.
                    guard page.pictureRect == standard.pictureRect,
                          page.pointSizes.first >= standard.pointSizes.first,
                          page.pointSizes.last >= standard.pointSizes.last else { continue }
                }
                self = page
                return
            }
        }
        guard let standard else { return nil }
        self = standard
    }

    private init?(first: PosterPairText?, next: PosterPairText?, phase: Int, theme: Int, size: CGSize,
                  viewport: CGSize, panes: LyricMVPanes?, bleed: CGFloat, artworkScale: CGFloat,
                  factor: CGFloat, minimum: CGFloat, baseline: (first: CGFloat, last: CGFloat)?, grid: PosterVertical.Grid?) {
        guard let main = first ?? next, size.width >= 170, size.height >= 88,
              size.width.isFinite, size.height.isFinite, (1...24).contains(theme) else { return nil }
        let second = first == nil ? nil : next
        let style = Style(theme: theme, scale: factor)
        let view = viewport == .zero ? size : viewport
        let short = min(view.width, view.height)
        guard short.isFinite, short > 0 else { return nil }
        // A compact sideways stage (including a tent or tabletop) is viewed
        // from farther away. A wide, fully open sheet isn't a sideways phone.
        let sideways = panes == nil && view.width > view.height * 1.2 && view.height < 480
        self.size = size
        self.viewport = view
        self.style = style
        self.phase = phase
        pictureScale = artworkScale
        if theme == 5, let grid, panes == nil,
           let print = Self.manuscript(first: first, next: next, grid: grid, style: style, scale: artworkScale) {
            vertical = print.vertical
            rows = print.rows
            firstTarget = print.vertical.firstTarget
            nextTarget = print.vertical.nextTarget
            firstTimed = print.vertical.firstTimed
            nextCount = print.vertical.nextCount
            book = false
            pictureRect = nil
            matchboxFrames = []
            return
        }
        if (theme == 11 || theme == 13 || (theme == 5 && panes != nil)), !main.latin, second?.latin != true,
           main.japanese || second?.japanese == true {
            let page = Ground(size: size, panes: panes, bleed: bleed, style: style,
                              artworkScale: artworkScale, short: short, vertical: true)
            if let print = PosterVertical(first: first, next: next, theme: theme, firstBox: page.main.box,
                                          nextBox: page.other?.box, viewport: view, scale: minimum, sideways: sideways) {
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
        let page = Ground(size: size, panes: panes, bleed: bleed, style: style,
                          artworkScale: artworkScale, short: short, vertical: false)
        guard page.main.box.size.height > 0, !page.main.box.isEmpty, page.other?.box.isEmpty != true else { return nil }
        let book = page.other != nil
        self.book = book
        pictureRect = page.picture
        matchboxFrames = [page.main.matchbox, page.other?.matchbox].compactMap { $0 }
        // Bound each line by its own fitted size, not just a screen-relative
        // ceiling. A higher-scoring split must not shrink the preview.
        let cap = min(short * style.cap * (sideways ? 1.1 : 1) * (theme == 7 ? 1 : factor),
                      (baseline?.first ?? .infinity) * factor)
        let nextCap = (baseline?.last ?? .infinity) * factor
        let floorB = max((sideways ? 22 : 17) * minimum, baseline?.last.nextDown ?? 0)
        let floorA = first == nil ? floorB : max((sideways ? 30 : 22) * minimum, baseline?.first ?? 0)
        let a = Measure(main, style: style, panel: page.main, minimumRuby: 12 * minimum)
        let b = second.map { Measure($0, style: style, panel: page.other ?? page.main, minimumRuby: 12 * minimum) }
        guard var fit = Self.fit(a, book ? nil : b, cap: cap, floor: floorA, nextFloor: floorB, nextCap: nextCap)
        else { return nil }
        if book, let b {
            // Each leaf has its own best split. Keep any intermediate ratio
            // up to 75%; shrink the first leaf only when 68% won't fit.
            guard let other = Self.fit(b, nil, cap: min(nextCap, fit.size * 0.75),
                                       floor: max(floorB, floorA * 0.68), nextFloor: 0)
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
