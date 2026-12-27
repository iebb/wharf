import UIKit

extension PosterPairDrawing {
    /// Check the small, positive marks against the actual print materials,
    /// including where a mark straddles two of them. Never reverse the type.
    func printMark(_ preferred: Ink, on surfaces: [Ink]) -> Ink {
        let minimum = inks.highContrast ? 7.0 : 4.6
        for pigment in [preferred, inks.ink] where surfaces.allSatisfy({ pigment.contrast(with: $0) >= minimum }) {
            return pigment
        }
        return inks.ground.isPale ? .blackPoint : .paperWhite
    }

    private func sign(_ row: Row, _ word: Word) -> CGRect {
        let s = row.size
        return CGRect(x: word.frame.minX - s * 0.224, y: row.top - s * 0.08,
                      width: word.frame.width + s * 0.448, height: row.bottom - row.top + s * 0.30)
    }

    // The opaque sign interrupts the track even while its lettering is
    // arriving. The live cue follows this exact perimeter, never a dash.
    func station(_ cg: CGContext, row: Row, word: Word, cue: Mark?, ink: Ink) {
        let box = sign(row, word)
        let radius = min(box.height / 2, row.size * 0.24)
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        cg.addPath(path)
        cg.setFillColor(inks.t1.uiColor.cgColor)
        cg.setStrokeColor(inks.t2.uiColor.cgColor)
        cg.setLineWidth(min(3, max(1, row.size * 0.035)))
        cg.drawPath(using: .fillStroke)
        if let cue {
            plateMark(cg, path: path, box: box, cue: cue, ink: ink, size: row.size)
        }
    }

    func route(_ cg: CGContext, bounds: CGRect, time _: Double, cut _: CGFloat = 1) {
        let rows = layout.rows
        let groups = layout.book ? [rows.filter { !$0.next }, rows.filter(\.next)] : [rows]
        for list in groups {
            guard let top = list.first else { continue }
            let zone = top.zone.intersection(bounds)
            guard !zone.isEmpty else { continue }
            cg.saveGState()
            cg.clip(to: zone)
            cg.setLineJoin(.round)
            let th = min(6, max(1.6, top.size * 0.08))
            cg.setLineWidth(th)
            for (offset, color) in [(-th * 0.65, inks.t2), (th * 0.65, inks.t1)] {
                cg.addLines(between: rails(list, offset: offset))
                cg.setStrokeColor(color.uiColor.cgColor)
                cg.strokePath()
            }
            if !top.next {
                // A parked car belongs to the rails, not the singing cue.
                train(cg, rows: list, zone: zone, ink: inks.t2)
            }
            cg.restoreGState()
        }
    }

    private func rails(_ rows: [Row], offset: CGFloat) -> [CGPoint] {
        let zone = rows[0].zone
        var points = [CGPoint(x: zone.minX, y: rows[0].mid + offset)]
        for (r, n) in zip(rows, rows.dropFirst()) {
            let xe = min(r.last + r.size * 0.34, r.box.maxX + 12) + offset
            let nx = max(n.first - n.size * 0.34, r.box.minX - 12) + offset
            let mid = (r.bottom + r.size * 0.22 + n.top - n.size * 0.16) / 2 + offset
            let y = r.mid + offset, y2 = n.mid + offset
            let k = min(r.size * 0.24, (mid - y) / 2, (y2 - mid) / 2)
            points.append(contentsOf: [CGPoint(x: xe - k, y: y), CGPoint(x: xe, y: y + k),
                CGPoint(x: xe, y: mid - k), CGPoint(x: xe - k, y: mid),
                CGPoint(x: nx + k, y: mid), CGPoint(x: nx, y: mid + k),
                CGPoint(x: nx, y: y2 - k), CGPoint(x: nx + k, y: y2)])
        }
        points.append(CGPoint(x: zone.maxX, y: rows[rows.count - 1].mid + offset))
        return points
    }

    /// Park one carriage on a straight section of the map. Reserve *all*
    /// signs, including previews and contour clearance, before choosing a berth.
    private func train(_ cg: CGContext, rows: [Row], zone: CGRect, ink: Ink) {
        let track = rails(rows, offset: 0)
        let signs = rows.flatMap { row in
            row.words.map { word in
                let clearance = row.size * 0.11
                let inset = max(3, row.size * 0.025 + 0.5)
                var area = sign(row, word).insetBy(dx: -inset, dy: -min(inset, row.size * 0.07))
                area.origin.y -= clearance
                area.size.height += clearance
                return area
            }
        }
        let height = min(13, max(5, rows[0].size * 0.20))
        let room = zone.insetBy(dx: 3, dy: 2)
        var berth: CGRect?
        // Prefer a return stretch after the current line's last sign, not
        // an approach that points back at the first completed word.
        let stretches = Array(zip(track, track.dropFirst()))
        let exitY = rows.last(where: { !$0.next })?.mid ?? zone.minY
        let preferred = stretches.filter { $0.0.y > exitY && $0.1.y < (rows.first(where: \.next)?.top ?? zone.maxY) }
        for (a, b) in preferred + stretches where a.y == b.y {
            // The return rail is between rows. On a one-row map use an
            // unoccupied stretch at the entrance or exit instead.
            let left = max(room.minX, min(a.x, b.x)), right = min(room.maxX, max(a.x, b.x))
            let occupied = signs.filter { $0.minY < a.y + height / 2 && $0.maxY > a.y - height / 2 }
            var x = left
            func consider(to end: CGFloat) {
                let width = min(3 * height, end - x)
                guard width >= 12, width > (berth?.width ?? 0) else { return }
                let h = min(height, width / 2.4)
                let box = CGRect(x: (x + end - width) / 2, y: a.y - h / 2, width: width, height: h)
                if room.contains(box) { berth = box }
            }
            for sign in occupied.sorted(by: { $0.minX < $1.minX }) {
                consider(to: min(right, sign.minX))
                x = max(x, sign.maxX)
            }
            consider(to: right)
        }
        guard let box = berth else { return }
        let h = box.height
        cg.setFillColor(ink.uiColor.cgColor)
        cg.addPath(CGPath(roundedRect: box, cornerWidth: h * 0.4, cornerHeight: h * 0.4, transform: nil))
        cg.fillPath()
        cg.setFillColor(inks.ground.uiColor.cgColor)
        for i in 1...3 {
            let x = box.minX + box.width * CGFloat(i) / 4
            cg.fill(CGRect(x: x - h * 0.16, y: box.minY + h * 0.24, width: h * 0.32, height: h * 0.39))
        }
    }
}
