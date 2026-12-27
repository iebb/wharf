import UIKit

extension PosterVertical {
    /// Every cloth on a rail gets the same width, even if only one carries
    /// a reading. Reserve both clear edges *inside* the eight-percent gap.
    @MainActor private struct Rail {
        let measure: Measure
        let pitch, width, height, spaces, count: CGFloat

        init(_ measure: Measure) {
            self.measure = measure
            count = CGFloat(measure.groups.count)
            spaces = measure.groups.reduce(measure.line.text.trailing) { $0 + $1.gap }
            pitch = max(1.62, (1.32 + measure.rail) / 0.92)
            width = pitch * count + spaces
            height = measure.tallest + 1.5
        }

        func expanded(in room: CGFloat, size: CGFloat, limit: CGFloat) -> CGFloat {
            min(room, (count * max(pitch, limit) + spaces) * size)
        }

        func hang(size: CGFloat, top: CGFloat, right: CGFloat, width: CGFloat) -> [Column] {
            let step = (width - spaces * size) / count
            var x = right
            let longest = measure.tallest
            return measure.groups.map { group in
                x -= step + size * group.gap
                let left = x + (step - size * (1 + group.rail)) / 2
                let word = measure.place(group, x: left, y: top + size * 0.55, size: size)
                let depth = max(group.height, longest * (0.72 + 0.28 * PosterVertical.seed(group.word.index)))
                let cloth = CGRect(x: x + step * 0.04, y: top, width: step * 0.92, height: size * (0.97 + depth))
                return Column(box: measure.line.box, frame: word.frame, next: measure.line.next,
                              words: [word], cloth: cloth)
            }
        }
    }

    static func seed(_ index: Int) -> CGFloat {
        let n = sin(Double(index) * 127.1 + 311.7) * 43758.5453
        return CGFloat(n - floor(n))
    }

    static func clothFit(_ a: Measure, _ b: Measure?, book: Bool, cap: CGFloat, ratio: CGFloat) -> Fit? {
        let first = Rail(a)
        let box = a.line.box
        let available = box.height - 4
        var beside = min(cap, box.width / first.width, available / first.height)
        var below: CGFloat = 0
        if let b {
            let second = Rail(b)
            let w = second.width * ratio, h = second.height * ratio
            if book {
                beside = min(beside, b.line.box.width / w, (b.line.box.height - 4) / h)
            } else {
                below = min(beside, box.width / w, available / (first.height + h))
                beside = min(beside, box.width / (first.width + w + 0.4), available / h)
            }
        }
        let size = max(beside, below)
        return Fit(a: a, b: b, size: size, ratio: ratio, plans: [], stacked: below > beside,
                   score: size * (ratio < 0.75 ? 0.95 : 1))
    }

    static func hang(_ fit: Fit, book: Bool) -> [Column] {
        let first = Rail(fit.a)
        let second = fit.b.map { Rail($0) }
        let box = fit.a.line.box
        let s = fit.size, t = s * fit.ratio
        let rod = box.minY + 4
        if !book, !fit.stacked, let second {
            let available = box.width - 0.3 * s
            let share = available * first.width / (first.width + second.width * fit.ratio)
            let w = first.expanded(in: share, size: s, limit: 2.4)
            let v = second.expanded(in: available - share, size: t, limit: 2.4)
            let right = box.midX + (w + v + 0.3 * s) / 2
            let free = box.height - max(first.height * s, second.height * t)
            let top = max(rod, box.minY + free * 0.3 - 10)
            return first.hang(size: s, top: top, right: right, width: w) +
                second.hang(size: t, top: top, right: right - w - 0.3 * s, width: v)
        }
        let w = first.expanded(in: box.width, size: s, limit: 2.6)
        var result = first.hang(size: s, top: rod, right: box.midX + w / 2, width: w)
        if let second {
            let other = second.measure.line.box
            let w = second.expanded(in: other.width, size: t, limit: 2.6)
            let share = first.height / (first.height + fit.ratio * second.height)
            let top = book ? other.minY + 4 : rod + (box.height - 4) * share
            result += second.hang(size: t, top: top, right: other.midX + w / 2, width: w)
        }
        return result
    }

    /// Only a line without word times gets the single stationary knot.
    func knot(_ cg: CGContext, x: CGFloat, y: CGFloat, width w: CGFloat) {
        cg.addLines(between: [CGPoint(x: x, y: y - w), CGPoint(x: x + w / 2, y: y),
                              CGPoint(x: x, y: y + w), CGPoint(x: x - w / 2, y: y)])
        cg.closePath()
        cg.fillPath()
    }

    /// The live edge and the underlying fabric share the same hem. Its actual
    /// excursion is half the height of the quadratic controls on either side.
    private func clothPath(_ cloth: CGRect) -> CGPath {
        let bottom = cloth.maxY, h = min(9, cloth.width * 0.06)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: cloth.minX, y: cloth.minY))
        path.addLine(to: CGPoint(x: cloth.maxX, y: cloth.minY))
        path.addLine(to: CGPoint(x: cloth.maxX, y: bottom))
        path.addQuadCurve(to: CGPoint(x: cloth.midX, y: bottom),
                          control: CGPoint(x: cloth.midX + cloth.width / 4, y: bottom + h))
        path.addQuadCurve(to: CGPoint(x: cloth.minX, y: bottom),
                          control: CGPoint(x: cloth.midX - cloth.width / 4, y: bottom - h))
        path.closeSubpath()
        return path
    }

    /// Both rails print before any lettering, including a hidden preview. Each
    /// short rod belongs to its cloth, never a page-wide rule at a moving y.
    func drawCloths(_ cg: CGContext, inks: LyricMVInks) {
        let stock = inks.ground.mixed(with: inks.t2, amount: 0.86).uiColor.cgColor
        let rod = inks.t2.uiColor.cgColor
        for column in columns {
            guard let cloth = column.cloth else { continue }
            cg.setFillColor(stock)
            cg.addPath(clothPath(cloth))
            cg.fillPath()
            let thickness = min(5, max(2, column.size * 0.065))
            let overhang = cloth.width * 0.03
            cg.setFillColor(rod)
            cg.fill(CGRect(x: cloth.minX - overhang, y: cloth.minY - thickness / 2,
                           width: cloth.width + 2 * overhang, height: thickness))
        }
    }

    func traceCloth(_ cg: CGContext, segment: Stroke.Segment, tint: Ink) {
        let frame = segment.frame
        guard let column = columns.first(where: { !$0.next && $0.frame.minX == frame.minX }),
              let cloth = column.cloth, let last = column.words.first?.parts.last else { return }
        let path = clothPath(cloth)
        let rail = PosterPairDrawing.Rail(theme: 11, size: frame.width)
        let half = rail.travelled / 2
        let outer = path.boundingBoxOfPath.insetBy(dx: -half, dy: -half)
        // A shared wrapping group still has just one cloth. Stop at the real
        // run boundary, without drawing a crossbar through borrowed readings.
        let head = frame.minY <= column.frame.minY + 0.001 ? outer.minY : frame.minY
        let foot = frame.maxY >= last.frame.maxY - 0.001 ? outer.maxY : frame.maxY
        let run = CGRect(x: outer.minX, y: head, width: outer.width, height: foot - head)
        let cut = segment.depth.map { depth in
            CGRect(x: run.minX, y: head, width: run.width, height: run.height * depth / frame.height)
        }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: run)
        if let cut, !cut.isEmpty {
            cg.saveGState()
            cg.addPath(path)
            cg.clip()
            cg.setFillColor(tint.uiColor.cgColor)
            cg.fill(cut)
            cg.restoreGState()
        }
        cg.setLineJoin(.round)
        cg.setLineWidth(rail.outline)
        cg.addPath(path)
        cg.strokePath()
        guard let cut, !cut.isEmpty else { return }
        // Rasterize a fixed rim before the clock cut so already-sung curves
        // cannot be retessellated as the leading edge passes the hem.
        cg.setLineWidth(rail.travelled)
        cg.addPath(path)
        cg.replacePathWithStrokedPath()
        cg.clip()
        cg.fill(cut)
    }
}
