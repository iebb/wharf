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
