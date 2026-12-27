import UIKit

@MainActor extension PosterPairDrawing {
    func paperArt(_ cg: CGContext, bounds: CGRect, time: Double, cut _: CGFloat = 1) {
        illustratedScene(cg, bounds: bounds, time: time) { art in
            switch theme {
            case 3: art.mosaic()
            case 4: art.tape()
            case 5: art.manuscript()
            case 10: art.scraps()
            case 11: art.noren()
            case 24: art.panels()
            default: break
            }
        }
    }
}

private extension PosterSceneArt {
    func mosaic() {
        let side = short * 0.16
        let corner = CGPoint(x: bounds.maxX - side, y: bounds.minY + side)
        cg.setFillColor(wash)
        cg.fill(CGRect(x: corner.x - side, y: bounds.minY, width: side * 2, height: side))
        cg.fill(CGRect(x: corner.x, y: corner.y, width: side, height: side))
        disc(detail, at: CGPoint(x: corner.x - side / 2, y: corner.y - side / 2), radius: side / 2)
        polygon(detail, corner, CGPoint(x: bounds.maxX, y: bounds.minY), CGPoint(x: bounds.maxX, y: corner.y))
        cg.move(to: corner)
        cg.addArc(center: corner, radius: side, startAngle: 0, endAngle: .pi / 2, clockwise: false)
        cg.fillPath()
    }

    func tape() {
        let length = bounds.width * 1.10, width = bounds.height * 0.163
        func strip(_ origin: CGPoint, angle: CGFloat, ink: CGColor) {
            cg.saveGState()
            cg.translateBy(x: origin.x, y: origin.y)
            cg.rotate(by: angle)
            cg.move(to: .zero)
            for i in 0...8 {
                let tooth = i.isMultiple(of: 2) ? 0 : width * 0.1
                cg.addLine(to: CGPoint(x: length - tooth, y: CGFloat(i) * width / 8))
            }
            cg.addLine(to: CGPoint(x: 0, y: width))
            cg.setFillColor(ink)
            cg.fillPath()
            cg.restoreGState()
        }
        let angle = atan2(bounds.height * 0.034, bounds.width)
        strip(point(-0.05, 0.074), angle: -angle, ink: wash)
        strip(point(-0.05, 0.268), angle: angle, ink: wash)
        strip(point(-0.05, 0.606), angle: -angle, ink: wash)
        strip(point(-0.05, 0.795), angle: angle, ink: wash)
    }

    func manuscript() {
        let height = short * 0.13
        cg.setFillColor(wash)
        var y = bounds.minY + height
        while y < bounds.maxY {
            cg.fill(CGRect(x: bounds.minX, y: y, width: bounds.width, height: 1.25))
            y += height
        }
        cg.setFillColor(detail)
        cg.fill(CGRect(x: point(0.12, 0).x, y: bounds.minY, width: 1.5, height: bounds.height))
        let center = point(0.89, 0.89), r = short * 0.046
        cg.setStrokeColor(detail)
        cg.setLineWidth(r * 0.14)
        cg.stroke(CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        polygon(detail, CGPoint(x: center.x, y: center.y - 0.65 * r), CGPoint(x: center.x + 0.65 * r, y: center.y),
                CGPoint(x: center.x, y: center.y + 0.65 * r), CGPoint(x: center.x - 0.65 * r, y: center.y))
    }

    func scraps() {
        polygon(wash, point(0, 0.64), point(0.13, 0.75), point(0.15, 0.74), point(0.26, 0.86),
                point(0.34, 0.88), point(0.45, 1), point(0, 1))
        polygon(detail, point(0, 0.87), point(0.1, 0.82), point(0.12, 0.84), point(0.26, 0.79),
                point(0.3, 0.85), point(0.29, 0.9), point(0.37, 1), point(0, 1))
        polygon(wash, point(0.71, 0), point(1, 0), point(1, 0.28), point(0.96, 0.23),
                point(0.92, 0.23), point(0.84, 0.11), point(0.8, 0.1))
    }

    func noren() {
        let rod = bounds.minY + short * 0.025
        let width = bounds.width / 5
        let hem = short * 0.024
        cg.setFillColor(wash)
        for i in 0..<5 {
            let x = bounds.minX + CGFloat(i) * width + hem / 4
            let right = x + width - hem / 2
            let bottom = rod + short * (i.isMultiple(of: 2) ? 0.24 : 0.21)
            cg.move(to: CGPoint(x: x, y: rod))
            cg.addLine(to: CGPoint(x: right, y: rod))
            cg.addLine(to: CGPoint(x: right, y: bottom))
            cg.addCurve(to: CGPoint(x: x, y: bottom), control1: CGPoint(x: right - width / 4, y: bottom + hem),
                        control2: CGPoint(x: x + width / 4, y: bottom - hem))
            cg.fillPath()
        }
        cg.setFillColor(detail)
        cg.fill(CGRect(x: bounds.minX, y: rod, width: bounds.width, height: short * 0.012))
    }

    func panels() {
        // Fixed comic gutters and a few focus lines, independent of wrapping.
        polygon(wash, point(0, 0.74), point(0.32, 0.74), point(0.23, 1), point(0, 1))
        polygon(wash, point(0.34, 0.74), point(0.76, 0.74), point(0.65, 1), point(0.25, 1))
        polygon(detail, point(0.78, 0.74), point(1, 0.74), point(1, 1), point(0.67, 1))
        for x: CGFloat in [0.7, 0.81, 0.92] {
            polygon(wash, point(x, 1), point(0.9, 0.8), point(x + 0.035, 1))
        }
    }
}
