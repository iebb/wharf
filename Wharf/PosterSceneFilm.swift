import UIKit

@MainActor extension PosterPairDrawing {
    func film(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        let rows = layout.rows
        let pages = layout.book ? [rows.filter { !$0.next }, rows.filter(\.next)] : [rows]
        for sheet in pages {
            guard let first = sheet.first else { continue }
            cg.saveGState()
            cg.clip(to: first.zone.intersection(bounds))
            switch theme {
            case 1: filmHorizon(cg, rows: sheet, bounds: bounds, time: time)
            case 6: filmStairs(cg, rows: sheet, time: time)
            case 7: filmHill(cg, rows: sheet, time: time)
            case 8: filmSpotlight(cg, rows: sheet, time: time)
            case 9: filmSkyline(cg, rows: sheet, time: time)
            case 15: filmWeight(cg, rows: sheet, bounds: bounds, time: time)
            default: break
            }
            cg.restoreGState()
        }
    }

    static func filmEase(_ p: CGFloat) -> CGFloat {
        let u = min(1, max(0, p))
        return u * u * (3 - 2 * u)
    }

    /// The step count is absolute, not accumulated across frames. The two
    /// prints that keep their marks still advance discretely in Reduce Motion.
    func filmSteps(time: Double, duration: Double) -> CGFloat {
        guard layout.firstTimed else { return 0 }
        var steps: CGFloat = 0
        for row in layout.rows where !row.next {
            for word in row.words {
                guard let start = word.group.start, time >= start else { continue }
                steps += reduced ? 1 : Self.filmEase(CGFloat((time - start) / duration))
            }
        }
        return steps
    }

    /// Join runs across a line wrap. The pulse begins at its first word;
    /// only the falling treads follow the latest *started* word of the run.
    func filmMoves(_ rows: [Row], time: Double, base: Double, extra: Double, follow: Bool = false,
                   draw: (Row, CGRect, CGFloat) -> Void) {
        guard !reduced, !quiet, exit == nil, layout.firstTimed else { return }
        let runs = rows.filter { !$0.next }.flatMap { row in Self.runs(row).map { (row: row, run: $0) } }
        var end = runs.count, remaining = 2
        while end > 0 && remaining > 0 {
            var start = end - 1
            let last = runs[start].run
            while start > 0 {
                let previous = runs[start - 1].run
                guard runs[start].run.start <= (previous.start + previous.span + 0.27).nextUp else { break }
                start -= 1
            }
            let group = runs[start..<end]
            end = start
            let first = runs[start]
            guard time >= first.run.start else { continue }
            let span = last.start + last.span - first.run.start
            let life = base + span + extra * max(last.hold, min(1, span / 0.8))
            let p = CGFloat((time - first.run.start) / life)
            guard p < 1 else { continue }
            remaining -= 1
            if follow, let now = group.last(where: { $0.run.start <= time }) {
                let limit = min(time, (now.run.start + now.run.span).nextUp)
                let at = now.row.words.last { ($0.group.start ?? .infinity) <= limit }
                draw(now.row, at?.frame ?? now.run.origin, p)
            } else {
                draw(first.row, first.run.origin, p)
            }
        }
    }

    private func filmSettle(_ word: Word, time: Double) -> CGFloat {
        guard !reduced, let start = word.group.start else { return 1 }
        return 0.72 + 0.28 * Self.out(CGFloat((time - start + 0.02) / 0.12))
    }

    /// Merge the padded boxes before applying an even-odd knockout: adjacent
    /// kana have no space, so unmerged holes would paint back over each other.
    func filmOutsideText(_ cg: CGContext, rows: [Row], except liveIndex: Int? = nil) {
        guard let first = rows.first else { return }
        cg.addRect(first.zone)
        for row in rows where !row.next || exit == nil {
            let air = row.size * 0.1
            var cut = CGRect.null
            func punch() {
                guard !cut.isNull else { return }
                cg.addPath(CGPath(roundedRect: cut, cornerWidth: air, cornerHeight: air, transform: nil))
            }
            for word in row.words {
                if !row.next && word.group.index == liveIndex { continue }
                var box = word.frame.insetBy(dx: -air, dy: -air)
                box.size.height += 0.2 * air
                if !cut.isNull && cut.maxX < box.minX {
                    punch()
                    cut = .null
                }
                cut = cut.union(box)
            }
            punch()
        }
        cg.clip(using: .evenOdd)
    }

    /// Keep a single sheet through both lines. If the contrast plan needed
    /// different stock, paint that same opaque colour under the knockouts.
    private func filmStock(_ cg: CGContext, rows: [Row], signal: Ink? = nil) -> Tone {
        let stock = tone(on: inks.ground, signal: signal, next: false)
        if let first = rows.first, stock.ground != inks.ground {
            cg.setFillColor(stock.ground.uiColor.cgColor)
            cg.fill(first.zone)
        }
        return stock
    }

    private func filmText(_ cg: CGContext, rows: [Row], time: Double, material: (Row) -> Tone) {
        for row in rows where !row.next || exit == nil {
            let color = material(row)
            for word in row.words { paint(cg, row: row, word: word, tone: color, time: time) }
        }
    }

    // MARK: Horizon

    private func filmHorizon(_ cg: CGContext, rows: [Row], bounds: CGRect, time: Double) {
        guard let last = rows.last(where: { !$0.next }) ?? rows.last else { return }
        let zone = last.zone, s = last.size
        let sky = filmStock(cg, rows: rows)
        let horizon: CGFloat
        if layout.book {
            horizon = layout.rows.reduce(last.box.minY + 0.9 * last.box.height) {
                max($0, $1.bottom + 0.45 * $1.size)
            }
        } else if !last.next, let next = rows.first(where: \.next) {
            horizon = last.bottom + 0.56 * (next.top - last.bottom)
        } else {
            horizon = last.bottom + 0.5 * s
        }
        let y = min(horizon, zone.maxY)
        let water = tone(on: inks.t1, next: true)
        cg.setFillColor(water.ground.uiColor.cgColor)
        cg.fill(CGRect(x: zone.minX, y: y, width: zone.width, height: zone.maxY - y))

        func band(x: CGFloat, outside: CGFloat, inside: CGFloat = 0) {
            guard outside - inside > 0.5 else { return }
            let center = CGPoint(x: x, y: y)
            cg.addArc(center: center, radius: outside, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
            if inside > 0 {
                cg.addArc(center: center, radius: inside, startAngle: 0, endAngle: -.pi, clockwise: true)
            }
            cg.closePath()
            cg.fillPath()
        }
        cg.saveGState()
        filmOutsideText(cg, rows: rows)
        let focal = inks.sun?.center.x ?? 0.5
        cg.setFillColor(sky.ground.mixed(with: inks.ink, amount: 0.05).uiColor.cgColor)
        let radius = min(layout.viewport.width, layout.viewport.height) * 0.4
        band(x: bounds.minX + bounds.width * (0.35 + focal * 0.5), outside: radius)
        let away: Ink = inks.ink.isPale ? .blackPoint : .paperWhite
        cg.setFillColor(sky.ground.mixed(with: away, amount: 0.34).uiColor.cgColor)
        filmMoves(rows, time: time, base: 0.62, extra: 0.7) { _, origin, p in
            for k in 0...1 {
                let i = CGFloat(k), reach = zone.width * (0.62 - i * 0.3)
                let leading = Self.out(p * 1.25 - i * 0.1)
                let trailing = Self.filmEase(p * 1.35 - 0.35 + i * 0.06)
                band(x: origin.midX, outside: reach * leading, inside: reach * trailing)
            }
        }
        let accent = inks.groundRole != .hot && inks.hot.contrast(with: sky.ground) >= 1.8 ? inks.hot : inks.sig
        cg.setFillColor(accent.uiColor.cgColor)
        for row in rows where !row.next {
            for word in row.words where lit(word, row: row, time: time) {
                var x = word.frame.midX
                // A second beat inside a visual group carries the sun with it.
                if let first = word.group.parts.first(where: { part in
                    guard let beat = part.beat else { return false }
                    return beat.start <= time && time < beat.end
                }), first.beat?.start != word.group.start,
                   let end = word.group.parts.last(where: { $0.beat == first.beat }) {
                    x = word.baseX + (first.x + end.x + end.width) * row.size / 2
                }
                let radius = min(s * 0.3, (y - last.bottom) * 0.86)
                band(x: x, outside: radius * filmSettle(word, time: time))
            }
        }
        cg.restoreGState()
        filmText(cg, rows: rows, time: time) { row in
            row.top >= y ? water : (row.next ? tone(on: sky.ground, next: true) : sky)
        }
    }

    // MARK: Stairs

    private func filmStairs(_ cg: CGContext, rows: [Row], time: Double) {
        let fills = [inks.t1, inks.t2, inks.ground.mixed(with: inks.ink, amount: 0.06), inks.t1]
        let stock = filmStock(cg, rows: rows)
        var under = rows.first?.next == true ? tone(on: stock.ground, next: true) : stock
        var colors = [Tone]()
        for (i, row) in rows.enumerated() {
            colors.append(under)
            let next = i + 1 < rows.count ? rows[i + 1] : nil
            let nextFill = fills[row.index % fills.count]
            let material = tone(on: nextFill, next: next?.next == true)
            under = material
            let y = row.bottom + 0.16 * row.size
            guard y < row.zone.maxY else { continue }
            var x = row.zone.minX
            if i > 0 || row.next {
                x = (row.words.first?.frame.minX ?? x) - 0.22 * row.size
                // A wider following row must not straddle the riser.
                if let next, let start = next.words.first?.frame.minX { x = min(x, start - 0.1 * next.size) }
                x = max(x, row.zone.minX)
            }
            cg.setFillColor(material.ground.uiColor.cgColor)
            cg.fill(CGRect(x: x, y: y, width: row.zone.maxX - x, height: row.zone.maxY - y))
        }
        cg.saveGState()
        filmOutsideText(cg, rows: rows)
        cg.setFillColor(inks.sig.uiColor.cgColor)
        for row in rows where !row.next {
            let s = row.size
            for word in row.words where lit(word, row: row, time: time) {
                cg.fill(CGRect(x: word.frame.minX - s * 0.04, y: row.bottom + s * 0.16,
                               width: word.frame.width + s * 0.08, height: s * 0.17))
            }
        }
        filmMoves(rows, time: time, base: 0.52, extra: 0.4, follow: true) { row, word, p in
            let s = row.size, y = row.bottom + 0.33 * s
            let following = rows.first { $0.index > row.index }
            let floor = following.map { $0.top - $0.size * 0.1 } ?? row.zone.maxY
            let step = min(word.width * 0.3, s * 0.7), width = max(word.width * 0.8, s)
            for k in 0..<3 {
                let i = CGFloat(k), center = y + s * (0.09 + i * 0.125)
                guard center + s * 0.0325 <= floor else { break }
                let front = Self.out(p * 2.4 - i * 0.28)
                let back = Self.filmEase(p * 2.4 - 1.2 - i * 0.1)
                guard width * (front - back) > 0.5 else { continue }
                let x = word.minX + (i + 1) * step + width * back
                cg.fill(CGRect(x: x, y: center - s * 0.0325, width: width * (front - back), height: s * 0.065))
            }
        }
        cg.restoreGState()
        for (row, color) in zip(rows, colors) where !row.next || exit == nil {
            for word in row.words { paint(cg, row: row, word: word, tone: color, time: time) }
        }
    }

    // MARK: Spotlight

    private func filmSpotlight(_ cg: CGContext, rows: [Row], time: Double) {
        guard let zone = rows.first?.zone else { return }
        let lamp = inks.groundRole == .hot ? inks.dark : inks.paper
        let stage = filmStock(cg, rows: rows, signal: lamp)
        let preview = tone(on: stage.ground, next: true)
        let sy = zone.minY - 60
        var pools = [(row: Row, word: Word, ellipse: CGRect)]()
        func beam(_ corners: [CGPoint]) {
            cg.addLines(between: corners)
            cg.closePath()
            cg.fillPath()
        }
        cg.saveGState()
        filmOutsideText(cg, rows: rows)
        cg.setFillColor(inks.t1.uiColor.cgColor)
        filmMoves(rows, time: time, base: 0.7, extra: 0.7) { row, q, p in
            let u = Self.filmEase(p), side: CGFloat = q.midX < zone.midX ? 1 : -1
            let sx = zone.midX - side * zone.width * 0.5
            let tx = q.midX + side * zone.width * 0.9 * u
            let half = (q.width * 0.565 + 0.15 * row.size) * (1.1 - 0.9 * u)
            beam([CGPoint(x: sx - 5, y: sy), CGPoint(x: sx + 5, y: sy),
                  CGPoint(x: tx + half, y: zone.maxY + 20), CGPoint(x: tx - half, y: zone.maxY + 20)])
        }
        for row in rows where !row.next {
            for word in row.words where lit(word, row: row, time: time) {
                let q = word.frame, k = filmSettle(word, time: time)
                let a = (q.width * 0.565 + row.size * 0.15) * k
                let b = (q.height * 0.62 + row.size * 0.1) * k
                let ellipse = CGRect(x: q.midX - a, y: q.midY - b, width: 2 * a, height: 2 * b)
                pools.append((row, word, ellipse))
                let sx = zone.midX + zone.width * (q.midX < zone.midX ? 0.42 : -0.42)
                let dx = q.midX - sx, dy = q.midY - sy
                let length = max(1, hypot(dx, dy)), nx = -dy / length, ny = dx / length
                let r = 1 / hypot(nx / a, ny / b)
                beam([CGPoint(x: sx - nx * 6, y: sy - ny * 6), CGPoint(x: sx + nx * 6, y: sy + ny * 6),
                      CGPoint(x: q.midX + nx * r, y: q.midY + ny * r), CGPoint(x: q.midX - nx * r, y: q.midY - ny * r)])
            }
        }
        cg.restoreGState()
        for (row, word, ellipse) in pools {
            cg.saveGState()
            filmOutsideText(cg, rows: rows, except: word.group.index)
            cg.setFillColor(stage.live.uiColor.cgColor)
            cg.fillEllipse(in: ellipse)
            // Keep a solid core even in the first, smaller pool. A long
            // italic tail or an off-centre reading can miss the ellipse.
            let air = row.size * 0.1, corner = air * 1.35
            func core(_ rect: CGRect) {
                cg.addPath(CGPath(roundedRect: rect.insetBy(dx: -air, dy: -air),
                                  cornerWidth: corner, cornerHeight: corner, transform: nil))
                cg.fillPath()
            }
            let scale = row.size / PosterPairText.em
            for part in word.group.parts {
                let ink = part.plain.bounds.union(part.bold.bounds)
                let x = word.baseX + part.x * row.size + ink.minX * scale
                core(CGRect(x: x, y: row.baseline - ink.maxY * scale,
                            width: ink.width * scale, height: ink.height * scale))
            }
            for note in word.notes { core(note) }
            cg.restoreGState()
        }
        filmText(cg, rows: rows, time: time) { $0.next ? preview : stage }
    }

    // MARK: Weight

    private func filmWeight(_ cg: CGContext, rows: [Row], bounds: CGRect, time: Double) {
        let stock = filmStock(cg, rows: rows)
        let count = layout.rows.reduce(0) { $0 + ($1.next ? 0 : $1.words.count) }
        let progress = layout.firstTimed ? filmSteps(time: time, duration: 0.3) / CGFloat(max(1, count)) : 0.5
        let left = !layout.phase.isMultiple(of: 2)
        let fraction = 0.1 + 0.8 * progress
        let edge = left ? bounds.minX : bounds.maxX
        let x = bounds.minX + bounds.width * (left ? 1 - fraction : fraction)
        let d = bounds.width * (left ? -0.17 : 0.17)
        cg.saveGState()
        filmOutsideText(cg, rows: rows)
        cg.setFillColor(inks.t1.uiColor.cgColor)
        cg.addLines(between: [CGPoint(x: edge, y: bounds.minY), CGPoint(x: x + d, y: bounds.minY),
                              CGPoint(x: x - d, y: bounds.maxY), CGPoint(x: edge, y: bounds.maxY)])
        cg.closePath()
        cg.fillPath()
        cg.restoreGState()
        filmText(cg, rows: rows, time: time) { $0.next ? tone(on: stock.ground, next: true) : stock }
    }
}
