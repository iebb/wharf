import UIKit

/// Both painters draw an opaque page in the original UIKit word-stage coordinates.
/// The caller's incoming ground shows through the corners of the Hill turn.
@MainActor enum MVChange {
    static func paint(in cg: CGContext, bounds: CGRect, theme: Int, japanese: Bool, mirrored: Bool,
                      reduced: Bool, fraction: CGFloat, oldGround: UIColor, newGround: UIColor,
                      previous: () -> Void, current: () -> Void) {
        guard !bounds.isEmpty else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: bounds)

        guard fraction > 0 else { previous(); return }
        guard fraction < 1, reduced || theme != 15 else { current(); return }

        func page(_ draw: () -> Void, _ transform: CGAffineTransform = .identity) {
            cg.saveGState()
            if !transform.isIdentity {
                cg.concatenate(transform)
                cg.clip(to: bounds)
            }
            if !cg.boundingBoxOfClipPath.isEmpty { draw() }
            cg.restoreGState()
        }

        if reduced || theme == 8 || theme == 21 {
            // Mirror the two halves: only one page ever contributes words, and
            // at the midpoint neither page is needed. Grounds blend throughout.
            let outgoing = fraction < 0.5
            let t = min(fraction, 1 - fraction)
            let cover = smoothstep(2 * t)
            let other = smoothstep(t)
            if cover < 1 {
                if outgoing { page(previous) } else { page(current) }
            }
            // The final coat supplies `other` of the opposite ground. Account
            // for it here so the page's remaining opacity is exactly 1 - cover.
            cg.setFillColor((outgoing ? oldGround : newGround).cgColor)
            cg.setAlpha((cover - other) / (1 - other))
            cg.fill(bounds)
            cg.setFillColor((outgoing ? newGround : oldGround).cgColor)
            cg.setAlpha(other)
            cg.fill(bounds)
            return
        }

        let e = smoothstep(fraction)
        switch theme {
        case 5, 6, 13, 17, 22: // Manuscript page, rise, push up / left / down
            let horizontal = theme == 5 || theme == 17
            let forward = theme == 22 || (theme == 5 && japanese)
            let low = horizontal ? bounds.minX : bounds.minY
            let high = horizontal ? bounds.maxX : bounds.maxY
            let start = forward ? low : high, end = forward ? high : low
            // Share one device-pixel boundary. Two separately antialiased page
            // edges would leave a translucent seam even at identical offsets.
            let position = start + (end - start) * e
            let point = horizontal ? CGPoint(x: position, y: bounds.minY) : CGPoint(x: bounds.minX, y: position)
            let pixel = point.applying(cg.ctm)
            let snapped = CGPoint(x: pixel.x.rounded(), y: pixel.y.rounded()).applying(cg.ctm.inverted())
            let edge = horizontal ? snapped.x : snapped.y
            if (forward ? edge <= start : edge >= start) { previous(); return }
            if (forward ? edge >= end : edge <= end) { current(); return }
            func shift(_ distance: CGFloat) -> CGAffineTransform {
                CGAffineTransform(translationX: horizontal ? distance : 0, y: horizontal ? 0 : distance)
            }
            page(previous, theme == 6 ? .identity : shift(edge - start))
            page(current, shift(edge - end))

        case 7: // Hill
            let x = bounds.midX, y = bounds.minY + 2.6 * bounds.height
            func turn(_ degrees: CGFloat) -> CGAffineTransform {
                CGAffineTransform(translationX: x, y: y)
                    .rotated(by: degrees * .pi / 180)
                    .translatedBy(x: -x, y: -y)
            }
            page(previous, turn(-30 * e))
            page(current, turn(34 * (1 - e)))

        default:
            // A single winding clip unions overlapping pieces without repeatedly
            // painting the live voice. Never punch a matching hole in the old page.
            switch reveal(theme, mirrored: mirrored, size: bounds.size, progress: e) {
            case .hidden: previous()
            case .full: current()
            case .partial(let path):
                page(previous)
                cg.translateBy(x: bounds.minX, y: bounds.minY)
                cg.beginPath()
                cg.addPath(path)
                cg.clip(using: .winding)
                cg.translateBy(x: -bounds.minX, y: -bounds.minY)
                if !cg.boundingBoxOfClipPath.isEmpty { current() }
            }
        }
    }

    private static func smoothstep(_ value: CGFloat) -> CGFloat {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }

    private static func seed(_ index: Int) -> CGFloat {
        let n = sin(Double(index) * 127.1 + 311.7) * 43758.5453
        return CGFloat(n - floor(n))
    }

    private enum Reveal {
        case hidden, full, partial(CGPath)
    }

    private static func reveal(_ theme: Int, mirrored: Bool, size: CGSize, progress e: CGFloat) -> Reveal {
        let w = size.width, h = size.height
        let path = CGMutablePath()
        switch theme {
        case 2: // Shutter
            if e * 1.25 - 0.12 >= 1 { return .full }
            for i in 0..<5 {
                let right = i % 2 == 1
                let width = w * min(1, max(0, e * 1.25 - (right ? 0.12 : 0)))
                guard width > 0 else { continue }
                path.addRect(CGRect(x: right ? w - width : 0, y: h * CGFloat(i) / 5 - 0.5,
                                    width: width, height: h / 5 + 1))
            }

        case 3: // Mosaic
            let columns = w > h ? 6 : 4, rows = w > h ? 4 : 7
            let dx = w / CGFloat(columns), dy = h / CGFloat(rows)
            if (1 - smoothstep(e * 1.8 - 0.8)) * max(dx, dy) <= 1 { return .full }
            for i in 0..<columns {
                for j in 0..<rows {
                    let diagonal = CGFloat(i + j) / CGFloat(columns + rows - 2)
                    let k = smoothstep(e * 1.8 - diagonal * 0.8)
                    guard k > 0 else { continue }
                    let tile = CGRect(x: CGFloat(i) * dx, y: CGFloat(j) * dy, width: dx, height: dy)
                    path.addRect(tile.insetBy(dx: (dx * (1 - k) - 1) / 2, dy: (dy * (1 - k) - 1) / 2))
                }
            }

        case 4, 24: // Slant
            let lean = h * 0.3
            let x = (w + 2 + lean) * e - lean
            if x >= w { return .full }
            path.move(to: CGPoint(x: -1, y: -1))
            path.addLine(to: CGPoint(x: x + lean, y: -1))
            path.addLine(to: CGPoint(x: x, y: h + 1))
            path.addLine(to: CGPoint(x: -1, y: h + 1))
            path.closeSubpath()

        case 9: // Skyline
            for i in 0..<8 {
                let height = h * smoothstep(e * 1.5 - CGFloat(i) / 14)
                guard height > 0 else { continue }
                path.addRect(CGRect(x: w * CGFloat(i) / 8 - 0.5, y: h - height, width: w / 8 + 1, height: height))
            }

        case 10: // Torn paper
            let x = (w + 60) * e - 30
            var left = CGFloat.infinity, right = -CGFloat.infinity
            path.move(to: .zero)
            for i in 0...12 {
                let tooth = x + (seed(i * 3) - 0.5) * 46
                left = min(left, tooth)
                right = max(right, tooth)
                path.addLine(to: CGPoint(x: tooth, y: h * CGFloat(i) / 12))
            }
            if left >= w { return .full }
            if right <= 0 { return .hidden }
            path.addLine(to: CGPoint(x: 0, y: h))
            path.closeSubpath()

        case 11: // Unroll
            path.addRect(CGRect(x: 0, y: 0, width: w, height: h * e))

        case 12: // Pixel blocks
            let side = max(w, h) / 14
            var full = true
            for i in 0..<14 where CGFloat(i) * side < w {
                for j in 0..<14 where CGFloat(j) * side < h {
                    guard seed(i * 7 + j * 13) < e * 1.001 else { full = false; continue }
                    path.addRect(CGRect(x: CGFloat(i) * side - 0.5, y: CGFloat(j) * side - 0.5,
                                        width: side + 1, height: side + 1))
                }
            }
            if full { return .full }

        case 14: // Tide
            let y = h + 30 - (h + 60) * e
            if y + 16 <= 0 { return .full }
            if y - 16 >= h { return .hidden }
            path.move(to: CGPoint(x: 0, y: h + 1))
            for i in 0...24 {
                let t = CGFloat(i) / 24
                path.addLine(to: CGPoint(x: w * t, y: y + sin(t * 12.6) * 16))
            }
            path.addLine(to: CGPoint(x: w, y: h + 1))
            path.closeSubpath()

        case 16: // Beads
            let side = max(w, h) / 8, radius = side * 0.74 * e
            if 2 * radius * radius >= side * side { return .full }
            for i in 0...8 where CGFloat(i) * side <= w {
                for j in 0...8 where CGFloat(j) * side <= h {
                    let x = (CGFloat(i) + 0.5) * side, y = (CGFloat(j) + 0.5) * side
                    path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
                }
            }

        case 18: // Gate
            path.addRect(CGRect(x: w * 0.5 * (1 - e), y: h * 0.38 * (1 - e), width: w * e, height: h * e))

        case 19, 23: // Alternating Sleeve curtain or left-to-right Route wipe
            let fromLeft = theme == 23 || mirrored
            path.addRect(CGRect(x: fromLeft ? 0 : w * (1 - e), y: 0, width: w * e, height: h))

        case 20: // Blinds
            let step = h / 10, height = (step + 1) * e
            if height >= step + 0.5 { return .full }
            for i in 0..<10 {
                path.addRect(CGRect(x: 0, y: CGFloat(i) * step - 0.5, width: w, height: height))
            }

        default: return .full
        }
        return path.isEmpty ? .hidden : .partial(path)
    }
}
