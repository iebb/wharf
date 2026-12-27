import UIKit

extension PosterPairDrawing {
    static func water(_ g: LyricMVInks) -> [Ink] {
        [g.ground, g.t1, g.t2]
    }

    // A row can straddle any waterline. Proof all of them on the lightest
    // water rather than assuming that a particular word lives in one band.
    static func level(_: Row, layout _: PosterPairLayout) -> Int { 2 }

    /// Shorelines belong to the canvas, not the row count, the scene or
    /// the playhead. Their tangents also set the tilt of the lettering.
    private struct Wave {
        let height, amplitude, rate, phase: CGFloat

        init(_ zone: CGRect, depth: CGFloat, amplitude: CGFloat, phase: CGFloat) {
            height = zone.minY + zone.height * depth
            self.amplitude = amplitude
            rate = 2 * CGFloat.pi / max(1, zone.width * 0.68)
            self.phase = phase - zone.minX * rate
        }

        func y(_ x: CGFloat) -> CGFloat { height + amplitude * sin(x * rate + phase) }
        func slope(_ x: CGFloat) -> CGFloat { amplitude * rate * cos(x * rate + phase) }
    }

    func tide(_ cg: CGContext, bounds: CGRect, time _: Double = 0, cut _: CGFloat = 1) {
        let amplitude = min(bounds.width, bounds.height) * 0.036
        let shores = [Wave(bounds, depth: 0.58, amplitude: amplitude, phase: 0),
                      Wave(bounds, depth: 0.79, amplitude: amplitude * 0.78, phase: 2.1)]
        for (wave, color) in zip(shores, [inks.t1, inks.t2]) {
            cg.move(to: CGPoint(x: bounds.minX, y: bounds.maxY))
            for i in 0...96 {
                let x = bounds.minX + bounds.width * CGFloat(i) / 96
                cg.addLine(to: CGPoint(x: x, y: wave.y(x)))
            }
            cg.addLine(to: CGPoint(x: bounds.maxX, y: bounds.maxY))
            cg.closePath()
            cg.setFillColor(color.uiColor.cgColor)
            cg.fillPath()
        }
    }

    /// Fit the whole group, its reading and its wave on one tangent.
    func tidePose(_ row: Row, index: Int) -> CGAffineTransform {
        let q = row.words[index].frame
        let s = row.size, m = q.midX
        let wave = Wave(row.zone, depth: 0, amplitude: s * 0.10, phase: 0)
        let a = index > 0 ? row.words[index - 1].frame.maxX : row.zone.minX
        let z = index + 1 < row.words.count ? row.words[index + 1].frame.minX : row.zone.maxX
        let left = max(0, min((q.minX - a) / 2 - s * 0.02, s * 0.2))
        let right = max(0, min((z - q.maxX) / 2 - s * 0.02, s * 0.2))
        let limit = min(4 * CGFloat.pi / 180, min(left, right) * 0.7 / max(1, q.height + s * 0.2))
        let lean = sin(min(limit, max(-limit, atan(wave.slope(m)))))
        let lift = abs(lean) * (q.width / 2 + 1.1 * max(left, right))
        let floor = min(row.zone.maxY, row.bottom + 0.5 * s)
        let shift = min(wave.y(m) - wave.height, floor - row.bottom - lift - s * 0.18)
        var ceiling = row.zone.minY
        if row.index > 0 {
            let prior = layout.rows[row.index - 1]
            if prior.zone == row.zone { ceiling = prior.bottom + prior.size * 0.50 }
        }
        let room = max(0, q.minY - ceiling - 0.20 * s)
        let fit = lift - shift > room ? room / (lift - shift) : 1
        return CGAffineTransform(translationX: m, y: row.bottom + shift * fit)
            .rotated(by: asin(lean * fit)).translatedBy(x: -m, y: -row.bottom)
    }

    func ride(_ cg: CGContext, row: Row, index: Int) {
        cg.concatenate(tidePose(row, index: index))
    }

    /// Soft shoulders rise into a broad crest. The foot flares into the
    /// neighbouring gutter only where the full stroke still fits it.
    func waveRim(_ box: CGRect, side: CGFloat, size: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let x = box.minX, u = box.maxX, w = box.width
        let h = box.height, y = box.minY, v = box.maxY
        let flare = min(side * 0.4, size * 0.055)
        let reach = min(w * 0.24, size * 0.26, (side - flare) * 3.5)
        let rise = min(size * 0.05, h * 0.065)
        let bottom = v - rise / 2
        path.move(to: CGPoint(x: x, y: bottom))
        path.addCurve(to: CGPoint(x: x + flare, y: y + 0.45 * h),
                      control1: CGPoint(x: x + flare, y: bottom - 0.1 * h),
                      control2: CGPoint(x: x + flare, y: bottom - 0.3 * h))
        path.addCurve(to: CGPoint(x: x + flare + reach, y: y + rise),
                      control1: CGPoint(x: x + flare, y: y + rise),
                      control2: CGPoint(x: x + flare, y: y + rise))
        path.addQuadCurve(to: CGPoint(x: u - flare - reach, y: y + rise),
                          control: CGPoint(x: box.midX, y: y - rise))
        path.addCurve(to: CGPoint(x: u - flare, y: y + 0.45 * h),
                      control1: CGPoint(x: u - flare, y: y + rise),
                      control2: CGPoint(x: u - flare, y: y + rise))
        path.addCurve(to: CGPoint(x: u, y: bottom),
                      control1: CGPoint(x: u - flare, y: bottom - 0.3 * h),
                      control2: CGPoint(x: u - flare, y: bottom - 0.1 * h))
        path.addQuadCurve(to: CGPoint(x: box.midX, y: bottom), control: CGPoint(x: u - w / 4, y: bottom + rise))
        path.addQuadCurve(to: CGPoint(x: x, y: bottom), control: CGPoint(x: x + w / 4, y: bottom - rise))
        path.closeSubpath()
        return path
    }
}
