import UIKit

@MainActor extension PosterPairDrawing {
    func signs(_ cg: CGContext, bounds: CGRect, time: Double, cut _: CGFloat = 1) {
        illustratedScene(cg, bounds: bounds, time: time) { art in
            switch theme {
            case 2: art.trail()
            case 12: art.pixelField()
            case 16: art.beads()
            case 17: art.pianoRoll()
            case 18: art.leaves()
            case 22: art.matchbox()
            default: break
            }
        }
    }
}

private extension PosterSceneArt {
    func trail() {
        // The paired bands occupy a fixed proportion of the stage, even
        // when a line wraps or disappears. Only each word's block can move.
        cg.setFillColor(wash)
        cg.fill(rect(0, 0.065, 1, 0.185))
        cg.fill(rect(0, 0.276, 1, 0.222))
        cg.fill(rect(0, 0.618, 1, 0.138))
        cg.fill(rect(0, 0.782, 1, 0.154))
        // The two opposed rules have the same thickness and clearance.
        let thickness = max(2, short * 0.014)
        let inset = thickness * 3, length = bounds.width * 0.42
        let top = bounds.minY + inset, bottom = bounds.maxY - inset - thickness
        cg.setFillColor(detail)
        cg.fill(CGRect(x: bounds.minX, y: top, width: length, height: thickness))
        cg.fill(CGRect(x: bounds.maxX - length, y: bottom, width: length, height: thickness))
        cg.setFillColor(wash)
        cg.fill(CGRect(x: bounds.minX, y: top + thickness * 2, width: length * 0.72, height: thickness))
        cg.fill(CGRect(x: bounds.maxX - length * 0.72, y: bottom - thickness * 2, width: length * 0.72, height: thickness))
    }

    func pixelField() {
        // A small stair-stepped sprite instead of a resampled jacket or
        // checkerboard. Neither the tiles nor their gaps follow word boxes.
        let unit = short / 28
        let origin = CGPoint(x: bounds.maxX - 10 * unit, y: bounds.minY + 2 * unit)
        let widths = [3, 5, 7, 7, 7, 5, 3]
        for (row, count) in widths.enumerated() {
            let x = origin.x + CGFloat(7 - count) * unit / 2
            let y = origin.y + CGFloat(row) * unit
            cg.setFillColor(row < 4 ? detail : wash)
            cg.fill(CGRect(x: x, y: y, width: CGFloat(count) * unit, height: unit))
        }
        cg.setFillColor(wash)
        for (x, y) in [(-2, 1), (-1, 5), (1, 7), (6, 8), (8, 2)] {
            cg.fill(CGRect(x: origin.x + CGFloat(x) * unit, y: origin.y + CGFloat(y) * unit, width: unit, height: unit))
        }
    }

    func beads() {
        cg.move(to: point(0, 0.73))
        cg.addQuadCurve(to: point(1, 0.73), control: point(0.5, 1.02))
        cg.setLineWidth(short * 0.006)
        cg.setStrokeColor(wash)
        cg.strokePath()
        let r = short * 0.034
        for i in 1...9 {
            let x = CGFloat(i) / 10
            let center = point(x, 0.73 + 0.58 * x * (1 - x))
            disc(detail, at: center, radius: i.isMultiple(of: 2) ? 0.64 * r : r)
            disc(ground, at: center, radius: 0.22 * r)
        }
    }

    func pianoRoll() {
        cg.setFillColor(wash)
        for i in 1...9 {
            let start = point(CGFloat(i) / 10, 0.025)
            cg.fill(CGRect(x: start.x, y: start.y, width: 1.5, height: bounds.maxY - start.y))
        }
        cg.setFillColor(detail)
        for bar in [rect(0.1, 0.82, 0.18, 0.03), rect(0.3, 0.75, 0.28, 0.03),
                    rect(0.6, 0.89, 0.08, 0.03), rect(0.7, 0.82, 0.2, 0.03)] {
            let radius = bar.height * 0.25
            cg.addPath(CGPath(roundedRect: bar, cornerWidth: radius, cornerHeight: radius, transform: nil))
        }
        cg.fillPath()
    }

    // A single fixed branch. The pages never decide which leaf to dim or
    // move: the whole branch stays quieter than the darkest proof surface.
    func leaves() {
        let u = short, wide = bounds.width > bounds.height * 1.15
        func base(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: bounds.maxX + u * x, y: bounds.maxY + u * y)
        }
        let p0 = wide ? base(0.05, 0.02) : base(-0.1, 0.04)
        let p1 = wide ? base(-0.5, -0.1) : base(-0.02, -0.55)
        let p2 = wide ? base(-0.42, -0.5) : base(-0.5, -0.62)
        let p3 = wide ? base(-0.86, -0.94) : base(-0.34, -1.3)
        func stem(_ t: CGFloat) -> CGPoint {
            let v = 1 - t, a = v * v * v, b = 3 * v * v * t, c = 3 * v * t * t, d = t * t * t
            return CGPoint(x: a * p0.x + b * p1.x + c * p2.x + d * p3.x,
                           y: a * p0.y + b * p1.y + c * p2.y + d * p3.y)
        }
        cg.setLineCap(.round)
        cg.setLineWidth(u * 0.011)
        cg.setStrokeColor(wash)
        cg.move(to: p0)
        cg.addCurve(to: p3, control1: p1, control2: p2)
        cg.strokePath()
        for i in 0..<7 {
            let t = 0.08 + CGFloat(i) * 0.92 / 6
            let start = stem(t), previous = stem(t - 0.02)
            let side: CGFloat = i == 6 ? 0 : i.isMultiple(of: 2) ? -1 : 1
            let angle = atan2(start.y - previous.y, start.x - previous.x) + side * (0.95 - 0.04 * CGFloat(i))
            let length = u * (0.44 - 0.035 * CGFloat(i))
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * length, y: y * length * 0.62) }
            cg.saveGState()
            cg.translateBy(x: start.x, y: start.y)
            cg.rotate(by: angle)
            cg.move(to: .zero)
            cg.addCurve(to: at(1, 0), control1: at(0.22, 0.62), control2: at(0.66, 0.6))
            cg.addCurve(to: .zero, control1: at(0.7, -0.42), control2: at(0.26, -0.6))
            cg.setFillColor(i.isMultiple(of: 2) ? wash : detail)
            cg.fillPath()
            cg.setStrokeColor(ground)
            cg.setLineWidth(u * 0.005)
            cg.move(to: at(0.04, 0))
            cg.addQuadCurve(to: at(0.86, 0.01), control: at(0.5, 0.06))
            cg.strokePath()
            cg.restoreGState()
        }
    }

    func matchbox() {
        let radius = short * 0.052
        cg.setStrokeColor(detail)
        for inset: CGFloat in [0.035, 0.052] {
            let box = bounds.insetBy(dx: inset * short, dy: inset * short)
            cg.setLineWidth((inset < 0.05 ? 0.01 : 0.004) * short)
            cg.move(to: CGPoint(x: box.minX + radius, y: box.minY))
            cg.addArc(center: CGPoint(x: box.maxX, y: box.minY), radius: radius, startAngle: .pi, endAngle: .pi / 2, clockwise: true)
            cg.addArc(center: CGPoint(x: box.maxX, y: box.maxY), radius: radius, startAngle: -.pi / 2, endAngle: -.pi, clockwise: true)
            cg.addArc(center: CGPoint(x: box.minX, y: box.maxY), radius: radius, startAngle: 0, endAngle: -.pi / 2, clockwise: true)
            cg.addArc(center: CGPoint(x: box.minX, y: box.minY), radius: radius, startAngle: .pi / 2, endAngle: 0, clockwise: true)
            cg.closePath()
            cg.strokePath()
        }
        let x = bounds.midX, y = bounds.maxY - short * 0.10
        let r = short * 0.018
        polygon(detail, CGPoint(x: x - 1.5 * r, y: y), CGPoint(x: x, y: y - r),
                CGPoint(x: x + 1.5 * r, y: y), CGPoint(x: x, y: y + r))
        for dx: CGFloat in [-3, 3] { disc(detail, at: CGPoint(x: x + dx * r, y: y), radius: r * 0.4) }
    }
}
