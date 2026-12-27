import UIKit

extension PosterVertical {
    func drawGrid(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing) {
        let inks = drawing.inks
        let paper = inks.groundRole == .paper
        let rule = inks.ground.mixed(with: paper ? inks.hot : inks.ink, amount: paper ? 0.5 : 0.26)
        cg.setFillColor(rule.uiColor.cgColor)
        guard let first = columns.first else { return }
        let s = first.size, square = s * style.pitch
        let rail = columns.flatMap(\.words).map(\.rail).max() ?? 0
        let period = s + max(0.56 * s, rail + 0.03 * s)
        // Continue the ruling right through the empty space and out to the
        // bleed. The facing page has its own independently centred anchor.
        func rulePage(_ anchor: Column, _ page: CGRect) {
            cg.saveGState()
            cg.clip(to: page)
            let base = anchor.frame.midX - square / 2 + gridShift
            let left = base + floor((page.minX - base) / period) * period
            let top = anchor.frame.minY + floor((page.minY - anchor.frame.minY) / square) * square
            var x = left
            while x < page.maxX {
                cg.fill(CGRect(x: x, y: page.minY, width: 1.25, height: page.height))
                cg.fill(CGRect(x: x + square, y: page.minY, width: 1.25, height: page.height))
                var y = top
                while y < page.maxY {
                    cg.fill(CGRect(x: x, y: y, width: square, height: 1.25))
                    y += square
                }
                x += period
            }
            cg.restoreGState()
        }
        rulePage(first, book ? firstBox : bounds)
        if book { rulePage(columns.first(where: \.next) ?? first, nextBox) }
    }

    private struct SealStrip {
        let start: CGPoint
        let horizontal: Bool
        let unit: CGFloat
    }

    private func corner(_ bounds: CGRect, count: Int, size: CGFloat) -> SealStrip? {
        let room = book ? nextBox : bounds
        let busy = columns.flatMap(\.words).map { $0.occupied.insetBy(dx: -0.15 * size, dy: -0.15 * size) }
        for u in [size * 0.3, size * 0.225] {
            let gap = 0.7 * u, long = CGFloat(count) * 2.5 * u, short = 2.4 * u
            for horizontal in [true, false] {
                let w = horizontal ? long : short, h = horizontal ? short : long
                guard w + 2 * gap < room.width, h + 2 * gap < room.height else { continue }
                for x in [room.maxX - gap - w, room.minX + gap] {
                    for y in [room.maxY - gap - h, room.minY + gap] {
                        let area = CGRect(x: x, y: y, width: w, height: h).insetBy(dx: -u * 0.4, dy: -u * 0.4)
                        if busy.contains(where: { area.intersects($0) }) { continue }
                        return SealStrip(start: CGPoint(x: x + 1.2 * u, y: y + 1.2 * u), horizontal: horizontal, unit: u)
                    }
                }
            }
        }
        return nil
    }

    func stamps(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing, time: Double) {
        let words = columns.filter { !$0.next }.flatMap(\.words)
        guard let size = words.first?.frame.width, let spot = corner(bounds, count: words.count, size: size) else { return }
        let ink = drawing.inks.sig.uiColor.cgColor
        cg.setFillColor(ink)
        cg.setStrokeColor(ink)
        cg.setLineWidth(max(1.5, 0.12 * spot.unit))
        for (i, word) in words.enumerated() {
            guard let start = word.group.start, time >= start else { continue }
            let shift = CGFloat(i) * 2.5 * spot.unit
            let x = spot.start.x + (spot.horizontal ? shift : 0), y = spot.start.y + (spot.horizontal ? 0 : shift)
            let easing: CGFloat = drawing.reduced ? 1 : PosterPairDrawing.out(CGFloat((time - start) / 0.15))
            let q = spot.unit * (1.6 - easing * 0.6)
            let r = q * 0.92
            cg.stroke(CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            cg.beginPath()
            switch (i + drawing.layout.phase) & 3 {
            case 0: cg.addEllipse(in: CGRect(x: x - r / 2, y: y - r / 2, width: r, height: r))
            case 1:
                cg.move(to: CGPoint(x: x, y: y - 0.58 * q))
                cg.addLine(to: CGPoint(x: x + 0.58 * q, y: y))
                cg.addLine(to: CGPoint(x: x, y: y + 0.58 * q))
                cg.addLine(to: CGPoint(x: x - 0.58 * q, y: y))
            case 2:
                cg.move(to: CGPoint(x: x, y: y - 0.52 * q))
                cg.addLine(to: CGPoint(x: x + 0.52 * q, y: y + 0.38 * q))
                cg.addLine(to: CGPoint(x: x - 0.52 * q, y: y + 0.38 * q))
            default:
                cg.addArc(center: CGPoint(x: x, y: y + 0.22 * q), radius: 0.54 * q,
                          startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
            }
            cg.closePath()
            cg.fillPath()
        }
    }

    func frontPage(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing, time: Double) {
        let ink = drawing.inks.ink
        let hair = ink.mixed(with: drawing.inks.ground, amount: 0.5)
        if let picture = drawing.layout.pictureRect {
            if !book {
                let top = min(picture.minY, firstBox.minY)
                let outer = firstBox.union(picture)
                let y = max(bounds.minY, top - 13)
                cg.setFillColor(ink.uiColor.cgColor)
                cg.fill(CGRect(x: outer.minX, y: y, width: outer.width, height: 5))
                cg.fill(CGRect(x: outer.minX, y: y + 7, width: outer.width, height: 1.25))
            }
            drawing.coverPlate(cg, in: picture, time: time)
        }
        for (current, following) in zip(columns, columns.dropFirst()) where current.box == following.box {
            let divider = current.next != following.next
            let trace = current.next ? 0 : 0.072 * current.size + max(1.75, 0.034 * current.size)
            let gap = current.frame.minX - trace - following.right
            let w = min(gap, divider ? 2.5 : 1.25)
            let x = following.right + gap / 2
            cg.setFillColor((divider ? ink : hair).uiColor.cgColor)
            cg.fill(CGRect(x: x - w / 2, y: current.box.minY, width: w, height: current.box.height))
        }
        if firstTimed && !drawing.quiet && !drawing.reduced {
            dots(cg, bounds: bounds, color: drawing.inks.sig, time: time)
        }
    }

    /// A fast run shares a wave; its origin advances only on a real onset.
    private func dots(_ cg: CGContext, bounds: CGRect, color: Ink, time: Double) {
        let all = columns.flatMap(\.words)
        let words = columns.filter { !$0.next }.flatMap(\.words).filter { $0.group.start != nil }
        guard let s = words.first?.frame.width, let end = words.map(\.frame.maxY).max() else { return }
        let top = end + 0.3 * s, pitch = 0.15 * s
        let height = min(0.62 * s, (book ? firstBox.maxY : bounds.maxY) - 4 - top)
        guard height >= pitch else { return }
        let exclusions = all.map { $0.occupied.insetBy(dx: -0.1 * s, dy: -0.1 * s) }
        let lo = firstBox.minX, hi = firstBox.maxX
        var j = words.count, moves = 0
        cg.setFillColor(color.uiColor.cgColor)
        while j > 0 && moves < 2 {
            j -= 1
            let last = words[j]
            var origin = last
            while j > 0, let before = words[j - 1].group.start, let after = words[j].group.start,
                  after <= (before + 0.27).nextUp {
                if time < after { origin = words[j - 1] }
                j -= 1
            }
            guard let start = words[j].group.start, let tail = last.group.start,
                  let finish = last.group.end, start <= time else { continue }
            let span = tail - start
            let big = min(1, max(span / 0.8, (finish - tail - 0.45) / 0.7))
            let p = CGFloat((time - start) / (0.6 + span + 0.7 * big))
            guard p < 1 else { continue }
            moves += 1
            let center = origin.frame.midX
            let wave = PosterPairDrawing.out(p) * max(center - lo, hi - center) * 1.15
            cg.beginPath()
            for i in 0..<Int(height / pitch) {
                let y = top + pitch * (CGFloat(i) + 0.6)
                var x = lo + pitch * (i.isMultiple(of: 2) ? 0.5 : 1)
                while x < hi {
                    let q = abs(abs(x - center) - wave) / (s * (0.9 + CGFloat(big)))
                    let r = pitch * 0.56 * max(0, 1 - q) * (1 - p * p * p) * (1 - 0.22 * CGFloat(i))
                    if r > 0.7 && x + r <= hi && x - r >= lo {
                        let circle = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
                        if !exclusions.contains(where: { $0.intersects(circle) }) { cg.addEllipse(in: circle) }
                    }
                    x += pitch
                }
            }
            cg.fillPath()
        }
    }
}
