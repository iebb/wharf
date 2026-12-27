import UIKit

extension PosterPairDrawing {
    static func water(_ g: LyricMVInks) -> [Ink] {
        switch g.groundRole {
        case .paper: [g.ground, g.ground.mixed(with: g.hot, amount: 0.42), g.ground.mixed(with: g.hot, amount: 0.75), g.mid, g.deep]
        case .hot: [g.ground, g.hot.mixed(with: g.paper, amount: 0.3), g.hot.mixed(with: g.paper, amount: 0.55), g.mid, g.deep]
        case .night: [g.ground, g.deep, g.deep.mixed(with: g.mid, amount: 0.5), g.mid, g.deep]
        case .mid: [g.ground, g.deep, g.deep.mixed(with: g.dark, amount: 0.5), g.dark, g.deep]
        default: [g.ground, g.mid, g.mid.mixed(with: g.dark, amount: 0.5), g.dark, g.deep]
        }
    }

    static func level(_ row: Row, layout: PosterPairLayout) -> Int {
        if layout.book && row.next { return row.index - (layout.rows.firstIndex(where: \.next) ?? 0) }
        return row.index
    }

    private struct Wave {
        let height, amplitude, rate, phase: CGFloat
        init(_ row: Row, phase: Int) {
            height = row.bottom + row.size * 0.2
            amplitude = row.size * 0.1
            rate = 2 * CGFloat.pi / max(row.zone.width * 0.55, row.size * 4)
            self.phase = CGFloat(row.index) * 2.1 + CGFloat(phase) - row.zone.minX * rate
        }
        func y(_ x: CGFloat) -> CGFloat { height + amplitude * sin(x * rate + phase) }
        func slope(_ x: CGFloat) -> CGFloat { amplitude * rate * cos(x * rate + phase) }
        func below(_ zone: CGRect, extra: CGFloat = 0) -> CGPath {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: zone.minX, y: zone.maxY))
            var x = zone.minX
            while x < zone.maxX {
                path.addLine(to: CGPoint(x: x, y: y(x) + extra))
                x += 6
            }
            path.addLine(to: CGPoint(x: zone.maxX, y: y(zone.maxX) + extra))
            path.addLine(to: CGPoint(x: zone.maxX, y: zone.maxY))
            path.closeSubpath()
            return path
        }
    }

    private func seaBands(_ cg: CGContext, page: PosterPairLayout, layers: [Ink]) {
        for row in page.rows {
            let wave = Wave(row, phase: page.phase)
            let index = (Self.level(row, layout: page) + 1) % layers.count
            cg.setFillColor(layers[index].uiColor.cgColor)
            cg.addPath(wave.below(row.zone))
            cg.fillPath()
        }
    }

    func tide(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        seaBands(cg, page: layout, layers: sea)
        if let exit, cut < 1, let last = layout.rows.last(where: { !$0.next }) {
            // The new singer owns everything through the waterline from the
            // first frame. Only the old water, never its signs or type, remains.
            cg.saveGState()
            let wave = Wave(last, phase: layout.phase)
            cg.addPath(wave.below(last.zone, extra: last.size * 0.15))
            if layout.book, let second = layout.rows.first(where: \.next) { cg.addRect(second.zone) }
            cg.clip()
            cg.move(to: CGPoint(x: bounds.minX, y: bounds.minY))
            // This canvas is only the lyric area, not the full viewport.
            // Sweep the unclaimed water; crossing the centre of the canvas
            // too early can leave only identical bands on the two sheets.
            let top = layout.book ? bounds.minY : wave.height - wave.amplitude + last.size * 0.15
            let y = bounds.maxY + 30 - (bounds.maxY - top + 60) * cut
            for i in 0...24 {
                let u = CGFloat(i) / 24
                cg.addLine(to: CGPoint(x: bounds.minX + bounds.width * u, y: y + sin(u * 12.6) * 16))
            }
            cg.addLine(to: CGPoint(x: bounds.maxX, y: bounds.minY))
            cg.closePath()
            cg.clip()
            cg.setFillColor(exit.inks.ground.uiColor.cgColor)
            cg.fill(bounds)
            if let previous = page.previous { seaBands(cg, page: previous, layers: oldSea) }
            cg.restoreGState()
        }
        guard !reduced, exit == nil else { return }
        var count = 0
        for row in layout.rows.reversed() where !row.next {
            for run in Self.runs(row).reversed() where run.start <= time {
                guard count < 2 else { return }
                count += 1
                let p = (time - run.start) / run.life
                if p < 1 { ripple(cg, row: row, run: run, p: CGFloat(p)) }
            }
        }
    }

    private func ripple(_ cg: CGContext, row: Row, run: Run, p: CGFloat) {
        let wave = Wave(row, phase: layout.phase)
        let bg = sea[(Self.level(row, layout: layout) + 1) % sea.count]
        let white = inks.paper.contrast(with: bg) > inks.dark.contrast(with: bg) ? inks.paper : inks.dark
        let foam = bg.mixed(with: white, amount: 0.72)
        let s = row.size, big = CGFloat(run.big)
        let go = Self.out(p), fade = 1 - pow(p, 2.2)
        let x0 = run.origin.minX + run.origin.width * 0.3
        let x1 = run.origin.minX + run.origin.width * 0.7
        let tail = s * (1.7 + 2.6 * big)
        cg.saveGState()
        cg.clip(to: row.zone)
        if let next = layout.rows.dropFirst(row.index + 1).first, next.zone == row.zone {
            clipRipples(cg, around: next)
        }
        for k in 0..<3 {
            let i = CGFloat(k)
            let q = min(1, max(0, go * 1.06 - i * 0.1))
            let w = s * (0.13 + 0.11 * big) * fade * (1 - i * 0.24)
            guard q > 0, w >= 0.3 else { continue }
            let offset = s * (0.07 + 0.065 * (1 + big) + i * (0.11 + 0.15 * q))
            let left = x0 + (row.zone.minX - tail * 0.6 - x0) * q
            let right = x1 + (row.zone.maxX + tail * 0.6 - x1) * q
            let end = left + min(tail * (1 - i * 0.16), x0 - left + s * 0.3)
            let start = right - min(tail * (1 - i * 0.16), right - x1 + s * 0.3)
            cg.setFillColor((k == 0 ? tones[row.index].live : foam).uiColor.cgColor)
            func crest(_ a: CGFloat, _ b: CGFloat) {
                guard b - a > s * 0.7 else { return }
                let count = max(6, Int(((b - a) / 9).rounded()))
                cg.move(to: CGPoint(x: a, y: wave.y(a) + offset))
                for n in 1...(2 * count) {
                    let u = CGFloat(n <= count ? n : 2 * count - n) / CGFloat(count)
                    let x = a + (b - a) * u
                    let h = w * pow(max(0, sin(.pi * u)), 0.8) * (n <= count ? -0.5 : 0.5)
                    cg.addLine(to: CGPoint(x: x, y: wave.y(x) + offset + h))
                }
                cg.closePath()
                cg.fillPath()
            }
            crest(left, end)
            crest(start, right)
        }
        cg.restoreGState()
    }

    /// Clip the finished crests against the next row, not its whole span.
    /// Overlapping clearances (including ruby) must not punch holes in one
    /// another. The same transform is used for both cuts and their plate.
    private func clipRipples(_ cg: CGContext, around row: Row) {
        let mask = CGMutablePath()
        let margin = row.size * 0.10, scale = row.size / PosterPairText.em
        for (i, word) in row.words.enumerated() {
            let pose = tidePose(row, index: i).transform
            func reserve(_ rect: CGRect) {
                mask.addRect(rect.insetBy(dx: -margin, dy: -margin), transform: pose)
            }
            for part in word.group.parts {
                let ink = part.plain.bounds.union(part.bold.bounds)
                let x = word.baseX + part.x * row.size + ink.minX * scale
                reserve(CGRect(x: x, y: row.baseline - ink.maxY * scale,
                               width: ink.width * scale, height: ink.height * scale))
            }
            for note in word.notes { reserve(note) }
        }
        cg.addPath(CGPath(rect: row.zone, transform: nil).subtracting(mask, using: .winding))
        cg.clip()
    }

    /// Take the tangent under the middle of the word, independent of the
    /// active beat. Fit its entire reserved frame, including the readings.
    private func tidePose(_ row: Row, index: Int) -> (transform: CGAffineTransform, left: CGFloat, right: CGFloat) {
        let q = row.words[index].frame
        let wave = Wave(row, phase: layout.phase)
        let s = row.size, m = q.midX
        let a = index > 0 ? row.words[index - 1].frame.maxX : row.zone.minX
        let z = index + 1 < row.words.count ? row.words[index + 1].frame.minX : row.zone.maxX
        let left = max(0, min((q.minX - a) / 2 - s * 0.02, s * 0.2))
        let right = max(0, min((z - q.maxX) / 2 - s * 0.02, s * 0.2))
        let limit = min(4 * CGFloat.pi / 180, min(left, right) * 0.7 / max(1, q.height))
        let lean = sin(min(limit, max(-limit, atan(wave.slope(m)))))
        let lift = abs(lean) * (q.width / 2 + 1.1 * max(left, right))
        var shift = min(wave.y(m) - wave.height, row.zone.maxY - row.bottom - lift - s * 0.18)
        let samples = max(2, Int(ceil(q.width / 8)))
        for j in 0...samples {
            let x = q.minX + q.width * CGFloat(j) / CGFloat(samples)
            shift = min(shift, wave.y(x) - row.bottom - (x - m) * lean - s * 0.10)
        }
        // Only reduce the tangent if the raised end would leave the page
        // or enter the band above. Scale the shift with it so the lower end
        // still clears the water. Long words need not be flatter by default.
        var ceiling = row.zone.minY
        if row.index > 0 {
            let prior = layout.rows[row.index - 1]
            if prior.zone == row.zone { ceiling = prior.bottom + prior.size * 0.30 }
        }
        let room = max(0, q.minY - ceiling - 0.11 * s)
        let fit = lift - shift > room ? room / (lift - shift) : 1
        let transform = CGAffineTransform(translationX: m, y: row.bottom + shift * fit)
            .rotated(by: asin(lean * fit)).translatedBy(x: -m, y: -row.bottom)
        return (transform, left, right)
    }

    func ride(_ cg: CGContext, row: Row, index: Int, fill: Ink?) {
        let (transform, left, right) = tidePose(row, index: index)
        // Leave this transform in place for the caller's lettering and rule.
        cg.concatenate(transform)
        guard let fill else { return }
        let q = row.words[index].frame, s = row.size
        let x0 = q.minX - left * 0.7, x1 = q.maxX + right * 0.7
        let b = row.bottom + s * 0.13, y = q.minY - s * 0.06, h = b - y
        let o = min(q.width * 0.3, s * 0.26, min(left, right) + s * 0.08), w = q.width
        func curve(_ x: CGFloat, _ y: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) {
            cg.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: x1, y: y1), control2: CGPoint(x: x2, y: y2))
        }
        cg.move(to: CGPoint(x: x0 - left * 0.4, y: b))
        curve(x0, b - h * 0.55, x0 + left * 0.1, b - h * 0.1, x0, b - h * 0.3)
        curve(x0 + o, y, x0, y + h * 0.06, x0 + o * 0.3, y)
        curve(x1 - o, y, x0 + w * 0.4, y - s * 0.05, x1 - w * 0.4, y - s * 0.05)
        curve(x1, b - h * 0.55, x1 - o * 0.3, y, x1, y + h * 0.06)
        curve(x1 + right * 0.4, b, x1, b - h * 0.3, x1 - right * 0.1, b - h * 0.1)
        curve(x0 - left * 0.4, b, x1 - w * 0.3, b + s * 0.08, x0 + w * 0.3, b - s * 0.05)
        cg.closePath()
        cg.setFillColor(fill.uiColor.cgColor)
        cg.fillPath()
    }
}
