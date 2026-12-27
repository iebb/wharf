import UIKit

extension PosterVertical {
    struct Plan {
        let pieces: [Range<Int>]
        let height, balance: CGFloat
        let stride, gutter: CGFloat
        var width: CGFloat { 1 + CGFloat(pieces.count - 1) * stride }
    }

    /// A column break is always between visual groups. Keep one balanced
    /// candidate for each column count instead of multiplying two sets of cuts.
    private static func plans(_ measure: Measure, lead: CGFloat) -> [Plan] {
        let words = measure.groups
        var sums: [CGFloat] = [0]
        for (i, word) in words.enumerated() {
            sums.append(sums[i] + word.height + word.gap)
        }
        let count = words.count
        let gutter = max(lead * 0.8, measure.rail)
        func height(_ start: Int, _ end: Int) -> CGFloat {
            sums[end] - sums[start] + (end == count ? measure.line.text.trailing : 0)
        }
        var plans = [Plan(pieces: [0..<count], height: height(0, count), balance: 1,
                          stride: 1 + lead, gutter: gutter)]
        var two: Plan?, three: Plan?
        func consider(_ i: Int, _ j: Int?, best: inout Plan?) {
            let a = height(0, i), b = height(j ?? i, count), c = j.map { height(i, $0) } ?? a
            let longest = max(a, b, c)
            let phrase = words[i].word.phrase && (j.map { words[$0].word.phrase } ?? true)
            let balance = (0.93 + 0.07 * min(a, b, c) / longest) * (phrase ? 1 : 0.995)
            if let best, best.balance / best.height >= balance / longest { return }
            let pieces = j.map { [0..<i, i..<$0, $0..<count] } ?? [0..<i, i..<count]
            best = Plan(pieces: pieces, height: longest, balance: balance, stride: 1 + lead, gutter: gutter)
        }
        let phrases = (1..<count).filter { words[$0].word.phrase }
        let cuts = phrases.count >= 2 ? phrases : Array(1..<count)
        for (index, i) in cuts.enumerated() {
            consider(i, nil, best: &two)
            for j in cuts.dropFirst(index + 1) { consider(i, j, best: &three) }
        }
        if let two { plans.append(two) }
        if let three { plans.append(three) }
        return plans
    }

    static func paperFit(_ a: Measure, _ b: Measure?, book: Bool, cap: CGFloat, ratio: CGFloat) -> Fit? {
        let grid = a.style == .manuscript
        // Extend a gutter only when the adjacent ruling or trace would cross
        // the reading, including the 11 pt floor at the smallest text sizes.
        let rail = max(a.rail, b?.rail ?? 0)
        let lead = grid ? max(0.56, rail + 0.03) : max(0.74, rail + 0.21)
        let mid = grid ? lead : max(0.98, lead)
        let margin: CGFloat = grid ? 0.06 : 0.18
        let box = a.line.box
        let second: [Plan?] = b.map { plans($0, lead: lead).map { Optional($0) } } ?? [nil]
        var best: Fit?
        for p in plans(a, lead: lead) {
            for q in second {
                var size = min(cap, box.height / p.height)
                var width = p.width + p.gutter + margin
                var score = p.balance * (1 - 0.03 * CGFloat(p.pieces.count - 1))
                var layout = [p]
                if let q, let next = b?.line.box {
                    layout.append(q)
                    size = min(size, next.height / (q.height * ratio))
                    if book {
                        size = min(size, next.width / ((q.width + q.gutter + margin) * ratio))
                    } else {
                        width += mid + ratio * q.width
                    }
                    score *= q.balance * (1 - 0.03 * CGFloat(q.pieces.count - 1))
                }
                size = min(size, box.width / width)
                score *= size * (ratio < 0.75 ? 0.95 : 1)
                if score > (best?.score ?? 0) {
                    best = Fit(a: a, b: b, size: size, ratio: ratio, plans: layout, stacked: false, score: score)
                }
            }
        }
        return best
    }

    static func printColumns(_ fit: Fit, book: Bool) -> [Column] {
        let grid = fit.a.style == .manuscript
        let margin: CGFloat = grid ? 0.06 : 0.18
        let a = fit.plans[0], b = fit.plans.dropFirst().first
        let s = fit.size, t = fit.size * fit.ratio
        let box = fit.a.line.box
        let gap = s * (grid ? a.stride - 1 : max(0.98, a.stride - 1))
        let span = b.map { book ? 0 : $0.width * t + gap } ?? 0
        let spare = max(0, box.width - (a.width + a.gutter + margin) * s - span)
        let extra = span == 0 ? 0 : grid ? (spare >= a.stride * s ? a.stride * s : 0) : min(spare * 0.3, s * 0.5)
        let right = box.maxX - a.gutter * s - (spare - extra) / 2
        let height = max(a.height * s, book ? 0 : (b?.height ?? 0) * t)
        func put(_ measure: Measure, plan: Plan, size: CGFloat, right: CGFloat) -> [Column] {
            let line = measure.line
            let h = book ? plan.height * size : height
            let top = line.box.minY + (line.box.height - h) * (grid ? 0.5 : 0.12)
            return plan.pieces.enumerated().map { index, piece in
                let x = right - size * (1 + CGFloat(index) * plan.stride)
                var y = top
                var words = [Word]()
                for i in piece {
                    let group = measure.groups[i]
                    y += group.gap * size
                    words.append(measure.place(group, x: x, y: y, size: size))
                    y += group.height * size
                }
                let frame = CGRect(x: x, y: top, width: size, height: y - top)
                return Column(box: line.box, frame: frame, next: line.next, words: words, cloth: nil)
            }
        }
        var result = put(fit.a, plan: a, size: s, right: right)
        if let b, let measure = fit.b {
            let edge = book ? measure.line.box.midX + t * (b.width + margin - b.gutter) / 2
                            : right - a.width * s - gap - extra
            result += put(measure, plan: b, size: t, right: edge)
        }
        return result
    }
}

extension PosterVertical {
    /// One ruling for the document. Only count graphemes here: no font loading,
    /// shaping, or per-frame search across the other lines in the song.
    @MainActor final class Manuscript {
        private struct Line {
            let cells: [Int] // Empty for a horizontal slip.
            let width, splitWidth: CGFloat
        }
        private var lines: [Line] = []
        private var cached: Grid?

        init(track: TrackLyrics) {
            for (i, line) in track.lines.enumerated() where !line.text.isEmpty && line.text.utf16.count <= 1024 {
                let lyric = LyricWordText(line.text, showsReadings: true)
                let groups = track.timing(at: i)?.words.map { NSRange(location: $0.location, length: $0.length) } ?? []
                let words = LyricMVPages.words(lyric, groups: groups)
                let latin = line.text.contains(#/\p{sc=Latin}|[0-9]/#)
                let extra = lyric.ruby.reduce(CGFloat.zero) { width, note in
                    width + max(0, 0.55 * CGFloat(note.placement.reading.count) - CGFloat(note.placement.base.length))
                }
                record(words.map { ($0.separator, $0.text) }, latin: latin, readingOverhang: extra)
            }
        }

        init(lines: [PosterPairText]) {
            for line in lines {
                let extra = line.words.reduce(CGFloat.zero) { width, word in
                    width + max(0, word.measure(size: 1, ruby: 0.55).width - word.width)
                }
                record(line.words.map { ($0.separator, $0.parts.map(\.plain.text).joined()) },
                       latin: line.latin, readingOverhang: extra)
            }
        }

        private func record(_ words: [(String, String)], latin: Bool, readingOverhang: CGFloat) {
            guard !words.isEmpty else { return }
            var cells = [Int](), breaks = [(before: CGFloat, after: CGFloat)]()
            var width: CGFloat = 0
            for (space, text) in words {
                let gap = PosterPairText.gap(space, latin: latin)
                if !cells.isEmpty { breaks.append((width, width + gap)) }
                width += text.reduce(gap) { $0 + ($1.isASCII ? 0.62 : 1) }
                cells.append(Int(ceil(gap)) + text.count)
            }
            // A wrap replaces the separator, but cannot split a preview word.
            let split = breaks.map { max($0.before, width - $0.after) }.min() ?? width
            lines.append(Line(cells: latin ? [] : cells, width: width + readingOverhang,
                              splitWidth: max(split, (width + readingOverhang) / 2)))
        }

        func grid(size: CGSize, viewport: CGSize) -> Grid? {
            if let cached, cached.size == size, cached.viewport == viewport { return cached }
            let short = min(viewport.width, viewport.height)
            guard short.isFinite, short >= 1, size.width.isFinite, size.height.isFinite,
                  (170...100_000).contains(size.width), (88...100_000).contains(size.height) else { return nil }
            let preview = min(40, max(20, short * 0.046))
            let one = preview * 1.1 + max(11, preview * 0.42)
            func setting(two: Bool) -> Grid? {
                let footer = max(44, (two ? 2 * one + preview * 0.55 : one) + preview * 0.7)
                let height = size.height - footer
                // Keep 11 pt readings inside the .4-square gutter.
                let limit = Int(height / 32)
                guard limit >= 3 else { return nil }
                func candidate(_ rows: Int) -> Grid {
                    let square = height / CGFloat(rows)
                    let columns = Int(floor(size.width / (square * 1.4)))
                    return Grid(size: size, viewport: viewport, rows: rows, columns: columns,
                                square: square, previewSize: preview, previewRows: two ? 2 : 1)
                }
                // Test each line against both hard limits before it can ask
                // for more squares OR a taller footer. An impossible outlier
                // takes the normal long-line fallback only on its own page.
                let densest = candidate(limit)
                let printable = lines.filter { line in
                    let width = two ? line.splitWidth : line.width
                    return width * 17 <= size.width && densest.columnsNeeded(line.cells) <= densest.columns
                }
                if two && !printable.contains(where: { $0.width * preview > size.width }) { return nil }
                let longest = printable.compactMap { $0.cells.max() }.max() ?? 0
                let preferred = Int(ceil(height / (0.26 * short)))
                let ceiling = Int(ceil(height / (0.143 * short)))
                let start = max(3, preferred, min(longest, ceiling))
                for count in min(start, limit)...limit {
                    let grid = candidate(count)
                    if grid.columns > 0, printable.allSatisfy({ grid.columnsNeeded($0.cells) <= grid.columns }) {
                        return grid
                    }
                }
                return nil
            }
            cached = setting(two: true) ?? setting(two: false)
            return cached
        }
    }

    struct Grid {
        let size, viewport: CGSize
        let rows, columns: Int
        let square, previewSize: CGFloat
        let previewRows: Int
        var typeSize: CGFloat { square * 0.86 }
        var stride: CGFloat { square * 1.4 }
        var box: CGRect { CGRect(x: 0, y: 0, width: size.width, height: CGFloat(rows) * square) }
        var footer: CGRect { CGRect(x: 0, y: box.maxY, width: size.width, height: size.height - box.height) }
        var left: CGFloat { (size.width - CGFloat(columns) * stride) / 2 }

        /// If the last fragment would be a lone letter, carry one more to it.
        func fragment(_ count: Int) -> Int { count == rows + 1 ? rows - 1 : min(rows, count) }

        func columnsNeeded(_ words: [Int]) -> Int {
            var used = 1, remaining = rows
            for count in words {
                if count > remaining, remaining < rows { used += 1; remaining = rows }
                var rest = count
                while rest > rows {
                    rest -= fragment(rest)
                    used += 1
                }
                remaining -= rest
            }
            return used
        }
    }
}

extension PosterVertical {
    static func manuscriptColumns(_ text: PosterPairText, grid: Grid) -> [Column]? {
        let size = grid.typeSize, square = grid.square
        let line = Line(text: text, box: grid.box, next: false)
        let measure = Measure(line, style: .manuscript, rubyMin: 11 / size, grid: grid)
        let cells = measure.groups.map { Int(($0.height / measure.pitch).rounded()) }
        let gaps = measure.groups.map { Int(($0.gap / measure.pitch).rounded()) }
        let separate = cells.count <= grid.columns && zip(cells, gaps).allSatisfy { $0 + $1 <= grid.rows }
        let count = separate ? cells.count : grid.columnsNeeded(zip(cells, gaps).map { $0 + $1 })
        guard count <= grid.columns else { return nil }
        let start = grid.columns - 1 - (grid.columns - count) / 2
        let inset = (square - size) / 2
        var columns = [Column](), words = [Word]()
        var depth = 0
        func x() -> CGFloat { grid.left + CGFloat(start - columns.count) * grid.stride + inset }
        func finish() {
            let frame = CGRect(x: x(), y: 0, width: size, height: square * CGFloat(depth))
            columns.append(Column(box: grid.box, frame: frame, next: false, words: words, cloth: nil))
            depth = 0
            words.removeAll(keepingCapacity: true)
        }
        for i in measure.groups.indices {
            if depth > 0, separate || depth + gaps[i] + cells[i] > grid.rows { finish() }
            guard gaps[i] < grid.rows else { return nil }
            depth += gaps[i]
            let group = measure.groups[i]
            if depth + cells[i] <= grid.rows {
                words.append(measure.place(group, x: x(), y: CGFloat(depth) * square, size: size))
                depth += cells[i]
                continue
            }
            // A long timed range can cross the fold in the writing, but is
            // still one occurrence. Split only *after* measuring its reading.
            let whole = measure.place(group, x: 0, y: 0, size: size)
            var offset = 0
            while offset < cells[i] {
                let n = grid.fragment(cells[i] - offset + depth) - depth
                guard n > 0, columns.count < grid.columns,
                      let fragment = whole.fragment(offset..<offset + n, square: square,
                                                    x: x(), y: CGFloat(depth) * square) else { return nil }
                words.append(fragment)
                depth += n
                offset += n
                if offset < cells[i] { finish() }
            }
        }
        if !words.isEmpty { finish() }
        return columns.isEmpty ? nil : columns
    }
}

private extension PosterVertical.Word {
    /// Partition the letters and corresponding pronunciation by *base*
    /// position. No new glyph shaping or inferred time at a column boundary.
    func fragment(_ range: Range<Int>, square: CGFloat, x: CGFloat, y: CGFloat) -> Self? {
        let dy = y - CGFloat(range.lowerBound) * square
        var pieces = [PosterVertical.Part]()
        for part in parts {
            let start = Int((part.frame.minY / square).rounded())
            let lo = max(0, range.lowerBound - start)
            let hi = min(part.letters.count, range.upperBound - start)
            guard hi > lo else { continue }
            let letters = part.letters[lo..<hi].map { $0.shifted(x: x, y: dy) }
            let base = CGRect(x: x, y: CGFloat(start + lo) * square + dy,
                              width: frame.width, height: CGFloat(hi - lo) * square)
            let total = part.letters.count, length = part.notes.count
            let a = (lo * length + total / 2) / total
            let b = (hi * length + total / 2) / total
            var notes = [PosterVertical.Letter]()
            if b > a {
                let side = part.notes[a].frame.width
                guard side * CGFloat(b - a) <= base.height + 0.001 else { return nil }
                let step = min(side * 1.6, base.height / CGFloat(b - a))
                let top = base.midY - (step * CGFloat(b - a - 1) + side) / 2
                for j in a..<b {
                    let note = part.notes[j]
                    notes.append(note.shifted(x: x, y: top + CGFloat(j - a) * step - note.frame.minY))
                }
            }
            pieces.append(.init(beat: part.beat, frame: base, letters: letters, notes: notes))
        }
        guard !pieces.isEmpty else { return nil }
        let body = CGRect(x: x, y: y, width: frame.width, height: CGFloat(range.count) * square)
        return Self(group: group, frame: body, rail: rail, parts: pieces)
    }
}
