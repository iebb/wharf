import UIKit

extension PosterPairDrawing {
    /// Cumulative path lengths keep the train on the same continuous track
    /// through every bend, including the return between lines.
    private struct Track {
        let points: [CGPoint]
        let distance: [CGFloat]
        var length: CGFloat { distance.last ?? 0 }
        init(_ points: [CGPoint]) {
            self.points = points
            var total: CGFloat = 0
            var distance: [CGFloat] = [0]
            for (a, b) in zip(points, points.dropFirst()) {
                total += hypot(b.x - a.x, b.y - a.y)
                distance.append(total)
            }
            self.distance = distance
        }
        func stroke(_ cg: CGContext, from: CGFloat = 0, to: CGFloat? = nil, ink: Ink, width: CGFloat, round: Bool = false) {
            let end = min(length, to ?? length)
            guard end - from > 0.5 else { return }
            var started = false
            for i in points.indices.dropFirst() {
                let a = points[i - 1], b = points[i]
                let d = distance[i - 1], step = distance[i] - d
                guard step > 0, distance[i] > from, d < end else { continue }
                func at(_ offset: CGFloat) -> CGPoint {
                    let k = min(1, max(0, (offset - d) / step))
                    return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
                }
                if !started { cg.move(to: at(from)); started = true }
                cg.addLine(to: at(end))
            }
            cg.setStrokeColor(ink.uiColor.cgColor)
            cg.setLineJoin(.round)
            cg.setLineCap(round ? .round : .butt)
            cg.setLineWidth(width)
            cg.strokePath()
        }
    }

    private struct Stop {
        let row: Row
        let word: Word
        let start, end: Double
        let left, right: CGFloat
    }

    private var ring: Ink {
        inks.groundRole == .paper || inks.groundRole == .hot ? inks.dark : inks.ground
    }

    func station(_ cg: CGContext, row: Row, word: Word, color: Ink, opacity: CGFloat) {
        guard opacity > 0 else { return } // Leave the rails intact until the sign arrives.
        let s = row.size, q = word.frame
        let box = CGRect(x: q.minX - s * 0.224, y: row.top - s * 0.16,
                         width: q.width + s * 0.448, height: row.bottom - row.top + s * 0.38)
        let radius = min(box.height / 2, s * 0.36)
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let line = row.next ? ring.mixed(with: color, amount: 0.5) : ring
        // Clear the final footprint first. A rail never bleeds through a
        // half-arrived word. Neither the sign nor its lettering translates.
        cg.addPath(path)
        cg.setFillColor(inks.ground.mixed(with: color, amount: Double(opacity)).uiColor.cgColor)
        cg.setStrokeColor(inks.ground.mixed(with: line, amount: Double(opacity)).uiColor.cgColor)
        cg.setLineWidth(max(2, 0.035 * s))
        cg.drawPath(using: .fillStroke)
    }

    func route(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        tracks(cg, layout: layout, inks: inks, time: reduced || exit != nil ? nil : time)
        guard let exit, cut < 1, let current = layout.firstTarget else { return }
        // Even when both sheets are paper, the old rails should still be
        // leaving. Only the ground and its rails survive the first frame.
        let split = layout.book ? bounds.minY : current.maxY
        let edge = layout.book ? (layout.rows.first?.zone.maxX ?? current.maxX) : bounds.minX
        let x = max(edge, bounds.minX + bounds.width * cut)
        guard x < bounds.maxX, split < bounds.maxY else { return }
        cg.saveGState()
        cg.clip(to: CGRect(x: x, y: split, width: bounds.maxX - x, height: bounds.maxY - split))
        cg.setFillColor(exit.inks.ground.uiColor.cgColor)
        cg.fill(bounds)
        if let old = page.previous { tracks(cg, layout: old, inks: exit.inks, time: nil) }
        cg.restoreGState()
    }

    private func tracks(_ cg: CGContext, layout: PosterPairLayout, inks: LyricMVInks, time: Double?) {
        let rows = layout.rows
        let groups = layout.book ? [rows.filter { !$0.next }, rows.filter(\.next)] : [rows]
        let first = inks.groundRole == .hot ? inks.dark : inks.hot
        let second = inks.groundRole == .paper ? inks.deep : inks.paper
        for list in groups {
            guard let top = list.first else { continue }
            let zone = top.zone
            let th = top.size * 0.10
            cg.saveGState()
            cg.clip(to: zone)
            rails(list, offset: -th * 0.56).stroke(cg, ink: first, width: th)
            rails(list, offset: th * 0.56).stroke(cg, ink: second, width: th)
            if let time, !top.next {
                trains(cg, track: rails(list, offset: 0), rows: list, time: time, th: th, first: first, second: second)
            }
            cg.restoreGState()
        }
    }

    private func rails(_ rows: [Row], offset: CGFloat) -> Track {
        let zone = rows[0].zone
        var points = [CGPoint(x: zone.minX - 30, y: rows[0].mid + offset)]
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
        points.append(CGPoint(x: zone.maxX + 30, y: rows[rows.count - 1].mid + offset))
        return Track(points)
    }

    private func trains(_ cg: CGContext, track: Track, rows: [Row], time: Double,
                        th: CGFloat, first: Ink, second: Ink) {
        var stops = [Stop]()
        for (i, row) in rows.enumerated() where !row.next {
            let p = i * 8
            let offset = track.distance[p] - track.points[p].x
            for word in row.words {
                guard let start = word.group.start, let end = word.group.end else { continue }
                let padding = row.size * 0.224
                stops.append(Stop(row: row, word: word, start: start, end: end,
                                  left: offset + word.frame.minX - padding, right: offset + word.frame.maxX + padding))
            }
        }
        guard let j = stops.lastIndex(where: { $0.start <= time }) else { return }
        func quick(_ i: Int) -> Bool {
            i + 1 < stops.count && stops[i + 1].start <= (stops[i].start + 0.27).nextUp
        }
        func tight(_ stop: Stop) -> Bool { stop.row.index > 0 || stop.row.top <= stop.row.size * 0.50 }
        for m in max(0, j - 1)...j where !quick(m) && !tight(stops[m]) {
            let stop = stops[m]
            let hold = min(1, max(0, (stop.end - stop.start - 0.45) / 0.7))
            let p = CGFloat((time - stop.start) / (0.44 + 0.50 * hold))
            if p < 1 { signal(cg, stop: stop, p: p, width: th, first: first, second: second) }
        }
        let stop = stops[j]
        let s = stop.row.size, age = CGFloat(time - stop.start)
        let last = j + 1 == stops.count
        var length = s * 0.5
        let head: CGFloat
        if quick(j) {
            let next = stops[j + 1]
            let k = min(1, age / max(0.001, CGFloat(next.start - stop.start)))
            head = stop.right - length * 0.5 + (next.left + length - stop.right) * k
            length *= 1.5
        } else if !last && tight(stop) {
            let to = (stop.right + stops[j + 1].left) / 2
            if to - stop.right < length {
                guard age >= 0.06 else { return }
                length = max(s * 0.16, min(length, (to - stop.right) * 1.2))
                head = to
            } else {
                let k = Self.out(age / min(0.6, max(0.25, (to - stop.right) / (s * 9))))
                head = stop.right - length + (to - stop.right + length) * k
                length *= 1 + 1.4 * sin(.pi * k)
            }
        } else if last {
            let mid = stop.row.index * 8 + 4
            let to = mid + 1 < track.distance.count ? (track.distance[mid] + track.distance[mid + 1]) / 2 : stop.right + s * 1.4
            let k = Self.out(age / min(0.7, max(0.3, (to - stop.right) / (s * 9))))
            head = stop.right - length + (to - stop.right + length) * k
            length *= 1 + 1.4 * sin(.pi * k)
        } else { return }
        let fill = inks.groundRole == .paper ? inks.ground : inks.paper
        track.stroke(cg, from: head - length / 2, to: head + length / 2, ink: ring, width: th * 2.7, round: true)
        track.stroke(cg, from: head - length / 2, to: head + length / 2, ink: fill, width: th * 1.5, round: true)
    }

    private func signal(_ cg: CGContext, stop: Stop, p: CGFloat, width: CGFloat, first: Ink, second: Ink) {
        let row = stop.row
        let s = row.size, top = row.top - s * 0.16
        let x = stop.word.frame.midX, y = top - min(top * 0.5, s * 0.5)
        let direction: CGFloat = x < row.zone.midX ? -1 : 1
        let edge = direction < 0 ? row.zone.minX - 20 : row.zone.maxX + 20
        let e = y > s * 0.15 + 8 ? s * 0.15 : min(-(top - y) * 0.42, -5)
        let k = min((top - y) * 0.9, s * 0.22)
        func lane(_ offset: CGFloat) -> Track {
            let start = x - direction * offset
            return Track([CGPoint(x: start, y: top), CGPoint(x: start, y: y + k - offset),
                          CGPoint(x: start + direction * k, y: y - offset), CGPoint(x: edge, y: y - offset)])
        }
        let a = lane(0), b = lane(e)
        let tail = pow(min(1, max(0, (p - 0.42) / 0.58)), 1.6)
        a.stroke(cg, from: a.length * tail, to: a.length * Self.out(p * 1.15), ink: first, width: width)
        b.stroke(cg, from: b.length * tail, to: b.length * Self.out(p * 1.3 - 0.22), ink: second, width: width * 0.45)
    }
}
