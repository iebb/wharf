import UIKit

@MainActor extension PosterPairDrawing {
    /// The incoming print is already complete. Never move it, composite it
    /// twice, or ask the departing page to draw any of its type or signs.
    func pageChange(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        guard let exit, !reduced, cut.isFinite, cut < 1,
              theme != 14, theme != 15, theme != 23,
              let room = changeRoom(in: bounds), !room.isEmpty else { return }
        // Cuts run only in the rest. If a display callback lands on the
        // onset before its page is replaced, the entire live effect wins.
        if let onset = page.current?.time, time >= onset { return }
        let e = max(0, cut)
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.beginPath()
        cg.setAlpha(1)
        cg.setBlendMode(.normal)
        cg.clip(to: room)

        // Push only the old sheet. In a book its edge is the edge of its
        // own leaf: never slide material from the other side of the hinge.
        let sheet = layout.book ? room : bounds
        switch theme {
        case 5, 17:
            let right = theme == 5 && layout.vertical != nil
            cg.translateBy(x: sheet.width * e * (right ? 1 : -1), y: 0)
            cg.clip(to: sheet)
        case 13, 22:
            cg.translateBy(x: 0, y: sheet.height * e * (theme == 22 ? 1 : -1))
            cg.clip(to: sheet)
        case 8, 21:
            // Only bare ground dissolves. The light and the window belong
            // to the live word, not to the outgoing background.
            cg.setAlpha(1 - e)
        default:
            let reveal = changePath(in: sheet, at: e)
            // Adjacent tiles overlap, and the expanding beads eventually
            // intersect. Subtract their union, not the parity of overlaps.
            if !reveal.isEmpty {
                let remaining = CGPath(rect: room, transform: nil).subtracting(reveal, using: .winding)
                guard !remaining.isEmpty else { return }
                cg.beginPath()
                cg.addPath(remaining)
                cg.clip()
            }
        }
        guard !cg.boundingBoxOfClipPath.isEmpty else { return }
        cg.setFillColor(exit.inks.ground.uiColor.cgColor)
        cg.fill(bounds)
        if let old = page.previous { changeBackdrop(cg, old, exit.inks, sheet) }
    }

    /// Return just the unclaimed strip. The split goes all the way to the
    /// edges (including bleed), never around individual runs of lettering.
    private func changeRoom(in bounds: CGRect) -> CGRect? {
        guard let first = layout.firstTarget, let next = layout.nextTarget,
              !first.isEmpty, !next.isEmpty, !bounds.isEmpty else { return nil }
        if layout.book || layout.vertical != nil {
            // Upright columns read right to left. Noren may instead hang a
            // second set below the first, so use the actual target geometry.
            if next.maxX <= first.minX + 0.5 {
                let edge = min(next.maxX, first.minX - (layout.book ? 0 : 7))
                guard edge > bounds.minX else { return nil }
                return CGRect(x: bounds.minX, y: bounds.minY, width: edge - bounds.minX, height: bounds.height)
            }
            if first.maxX <= next.minX + 0.5 {
                let edge = max(next.minX, first.maxX + (layout.book ? 0 : 7))
                guard edge < bounds.maxX else { return nil }
                return CGRect(x: edge, y: bounds.minY, width: bounds.maxX - edge, height: bounds.height)
            }
        }
        var edge = max(first.maxY, next.minY)
        if layout.vertical != nil { edge = max(edge, first.maxY + 7) }
        if let last = layout.rows.last(where: { !$0.next }), let following = layout.rows.first(where: \.next) {
            let halfway = (last.bottom + following.top) / 2
            edge = max(edge, halfway)
            // Include the full reserved mark, even while waiting. In
            // particular a tilted sheet or curved rule can dip below the
            // flat ink bounds. Enlarge the entire strip, never a word box.
            let s = last.size
            let foot: CGFloat
            switch theme {
            case 1: foot = last.bottom + (following.top - last.bottom) * 0.56
            case 3, 9, 24: foot = halfway + 0.5
            case 4: foot = last.bottom + s * 0.2 + last.zone.width * 0.016
            case 6: foot = last.bottom + s * 0.33
            case 7:
                let width = last.box.width
                let radius = width * 1.6 + last.box.height * 0.6
                let r = max(width / 2, radius - last.bottom + (layout.rows.first?.baseline ?? last.baseline))
                foot = last.bottom + s * 0.19 + r - sqrt(max(0, r * r - width * width / 4))
            case 8: foot = last.bottom + s * 0.1 + (last.bottom - last.top) * 0.12
            case 10:
                let longest = last.words.reduce(CGFloat.zero) { max($0, $1.frame.width) }
                foot = last.bottom + s * 0.21 + longest * 0.028
            case 11: foot = last.bottom + s * 0.36 + 4.5
            case 22: foot = last.bottom + s * 0.28
            default: foot = last.bottom + s * 0.2
            }
            edge = max(edge, foot + 7)
        }
        guard edge < bounds.maxY else { return nil }
        return CGRect(x: bounds.minX, y: edge, width: bounds.width, height: bounds.maxY - edge)
    }

    private static func changeSeed(_ i: Int) -> CGFloat {
        let n = sin(Double(i) * 127.1 + 311.7) * 43758.5453
        return CGFloat(n - floor(n))
    }

    /// Portion already opened in addition to the incoming line's share.
    /// `e` is eased by the caller; only the staggered local phases ease again.
    private func changePath(in b: CGRect, at e: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let w = b.width, h = b.height
        func phase(_ t: CGFloat) -> CGFloat {
            let u = min(1, max(0, t))
            return u * u * (3 - 2 * u)
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            guard width > 0, height > 0 else { return }
            path.addRect(CGRect(x: b.minX + x, y: b.minY + y, width: width, height: height))
        }
        switch theme {
        case 1, 19: // Alternating curtains
            box(layout.phase.isMultiple(of: 2) ? w * (1 - e) : 0, 0, w * e, h)
        case 2: // Opposed shutters
            for i in 0..<5 {
                let left = i.isMultiple(of: 2)
                let width = w * min(1, e * 1.25 - (left ? 0 : 0.12))
                box(left ? 0 : w - width, h * CGFloat(i) / 5 - 0.5, width, h / 5 + 1)
            }
        case 3: // Tiles open on the diagonal
            let nx = w > h ? 6 : 4, ny = w > h ? 4 : 7
            let dx = w / CGFloat(nx), dy = h / CGFloat(ny)
            for i in 0..<nx {
                for j in 0..<ny {
                    let k = phase(e * 1.8 - 0.8 * CGFloat(i + j) / CGFloat(nx + ny - 2))
                    guard k > 0 else { continue }
                    let x = dx * (CGFloat(i) + (1 - k) / 2), y = dy * (CGFloat(j) + (1 - k) / 2)
                    box(x - 0.5, y - 0.5, dx * k + 1, dy * k + 1)
                }
            }
        case 4, 24: // Slant
            let lean = h * 0.3, x = b.minX - lean + (w + 2 + lean) * e
            path.move(to: CGPoint(x: b.minX - 1, y: b.minY - 1))
            path.addLine(to: CGPoint(x: x + lean, y: b.minY - 1))
            path.addLine(to: CGPoint(x: x, y: b.maxY + 1))
            path.addLine(to: CGPoint(x: b.minX - 1, y: b.maxY + 1))
            path.closeSubpath()
        case 6: // Rise without pushing the old steps
            box(0, h * (1 - e), w, h * e)
        case 7: // A turning aperture, not a rotating page of words
            let x = b.midX, y = b.minY + h * 2.6
            let rotation = CGAffineTransform(translationX: x, y: y)
                .rotated(by: 34 * (1 - e) * .pi / 180).translatedBy(x: -x, y: -y)
            let leaf = CGRect(x: b.minX - w, y: b.minY - h, width: w * 3, height: h * 2.6)
            path.addRect(leaf, transform: rotation)
        case 9: // Rising skyline
            for i in 0..<8 {
                let height = h * phase(e * 1.5 - CGFloat(i) / 14)
                box(w * CGFloat(i) / 8 - 0.5, h - height, w / 8 + 1, height)
            }
        case 10: // Torn edge
            let x = b.minX - 30 + (w + 60) * e
            path.move(to: CGPoint(x: b.minX - 1, y: b.minY))
            for i in 0...12 {
                let tooth = x + (Self.changeSeed(i * 3) - 0.5) * 46
                path.addLine(to: CGPoint(x: tooth, y: b.minY + h * CGFloat(i) / 12))
            }
            path.addLine(to: CGPoint(x: b.minX - 1, y: b.maxY))
            path.closeSubpath()
        case 11: // Cloth unrolls from above
            box(0, 0, w, h * e)
        case 12: // Discrete blocks, stable across redraws and seeks
            let unit = max(w, h) / 14
            for i in 0..<14 where CGFloat(i) * unit < w {
                for j in 0..<14 where CGFloat(j) * unit < h {
                    if Self.changeSeed(i * 7 + j * 13) < e * 1.001 {
                        box(CGFloat(i) * unit - 0.5, CGFloat(j) * unit - 0.5, unit + 1, unit + 1)
                    }
                }
            }
        case 16: // Beads
            let unit = max(w, h) / 8, r = unit * 0.74 * e
            guard r > 0 else { break }
            for i in 0..<8 where CGFloat(i) * unit < w {
                for j in 0..<8 where CGFloat(j) * unit < h {
                    let x = b.minX + (CGFloat(i) + 0.5) * unit, y = b.minY + (CGFloat(j) + 0.5) * unit
                    path.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                }
            }
        case 18: // Gate at the road's vanishing point
            box(w * 0.5 * (1 - e), h * 0.38 * (1 - e), w * e, h * e)
        case 20: // Blinds
            for i in 0..<10 { box(0, h * CGFloat(i) / 10 - 0.5, w, (h / 10 + 1) * e) }
        default: path.addRect(b)
        }
        return path
    }

    /// Only the fixed material survives on the old sheet. Reconstruct it
    /// from cached geometry, rather than snapshotting a page containing words
    /// or invoking a scene renderer (which would also paint the old signs).
    private func changeBackdrop(_ cg: CGContext, _ old: PosterPairLayout, _ g: LyricMVInks, _ b: CGRect) {
        let rows = old.book ? old.rows.filter(\.next) : old.rows
        let short = min(b.width, b.height)
        func fill(_ rect: CGRect, _ color: Ink) {
            cg.setFillColor(color.uiColor.cgColor)
            cg.fill(rect)
        }
        func stripe(_ y: CGFloat, _ height: CGFloat, _ color: Ink) {
            fill(CGRect(x: b.minX, y: y, width: b.width, height: height), color)
        }
        func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Ink) {
            cg.setFillColor(color.uiColor.cgColor)
            cg.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        }
        func pigment(_ color: Ink, _ fade: Double) -> Ink { color.mixed(with: g.ground, amount: fade) }
        switch theme {
        case 1:
            guard let last = rows.last(where: { !$0.next }) else { return }
            let gap = rows.first(where: \.next).map { ($0.top - last.bottom) * 0.56 } ?? last.size * 0.5
            let y = last.bottom + gap
            disc(b.midX, y, short * 0.4, pigment(g.ink, 0.95))
            stripe(y, max(0, b.maxY - y), g.t1)
        case 2:
            for row in rows {
                stripe(row.top - 0.2 * row.size, row.bottom - row.top + 0.4 * row.size, row.next ? g.t1 : g.t2)
            }
        case 3, 9: // Spare tile or towers; the blocks bearing words are gone.
            for (i, row) in rows.enumerated() {
                guard let last = row.words.last else { continue }
                let top = i == 0 ? b.minY : (rows[i - 1].bottom + row.top) / 2
                let bottom = i + 1 == rows.count ? b.maxY : (row.bottom + rows[i + 1].top) / 2
                let x = last.frame.maxX + row.size * (theme == 3 ? 0.2 : 0.14)
                let spare = b.maxX - x
                if theme == 3, spare > (bottom - top) * 0.7 {
                    let r = min(spare, bottom - top) * 0.92
                    let tile = CGRect(x: x, y: top, width: spare, height: bottom - top)
                    fill(tile, row.next ? g.t1 : g.t2)
                    cg.saveGState()
                    cg.clip(to: tile)
                    disc(x, bottom, r, pigment(g.ink, row.next ? 0.78 : 0.2))
                    cg.restoreGState()
                } else if theme == 9, spare > row.size * 2.06 {
                    let col = pigment(g.mid, row.next ? 0.78 : 0.5)
                    for k in 0..<2 {
                        let y = row.top + row.size * (k == 0 ? 0.36 : -0.02)
                        let start = x + spare * (k == 0 ? 0.16 : 0.56)
                        fill(CGRect(x: start, y: y, width: spare * (k == 0 ? 0.3 : 0.26), height: bottom - y), col)
                    }
                }
            }
        case 4:
            let stock = g.groundRole == .hot ? [g.dark, g.paper, g.deep] :
                (g.groundRole == .paper ? [g.dark, g.hot, g.deep] : [g.paper, g.hot, g.dark == g.ground ? g.mid : g.dark])
            for row in rows {
                let n = row.index + old.phase
                let turn: CGFloat = n.isMultiple(of: 2) ? -1 : 1
                let dye = stock[abs(n % stock.count)]
                cg.saveGState()
                cg.translateBy(x: row.box.midX, y: row.mid)
                cg.rotate(by: turn * (row.next ? 1.2 : 1.8) * .pi / 180)
                let h = row.bottom - row.top + row.size * 0.4
                fill(CGRect(x: -b.width, y: -h / 2, width: b.width * 2, height: h), row.next ? pigment(dye, 0.66) : dye)
                cg.restoreGState()
            }
        case 5:
            let rule = g.groundRole == .paper ? pigment(g.hot, 0.5) : pigment(g.ink, 0.74)
            if old.vertical != nil {
                let cell = max(22, short * 0.2) * 1.12
                var x = b.maxX - cell
                while x + cell > b.minX {
                    for side in [x, x + cell] {
                        fill(CGRect(x: side, y: b.minY, width: 1.25, height: b.height), rule)
                    }
                    var y = b.minY
                    while y < b.maxY {
                        fill(CGRect(x: x, y: y, width: cell, height: 1.25), rule)
                        y += cell
                    }
                    x -= cell * 1.56 / 1.12
                }
            } else {
                for row in rows { stripe(row.bottom + row.size * 0.1, 1.25, rule) }
            }
        case 6:
            let colors = [g.t1, g.t2, pigment(g.ink, 0.94), g.t1]
            for row in rows {
                let left = row.words.first?.frame.minX ?? b.minX
                let x = row.index == 0 ? b.minX : max(b.minX, left - row.size * 0.22)
                let y = row.bottom + row.size * 0.16
                fill(CGRect(x: x, y: y, width: b.maxX - x, height: b.maxY - y), colors[row.index % 4])
            }
        case 7:
            guard let first = rows.first, let last = rows.last else { return }
            let x = first.box.midX, y = first.baseline + 1.6 * first.box.width + 0.6 * first.box.height
            for (i, row) in rows.enumerated() {
                disc(x, y, y - row.top + row.size * 0.26, i.isMultiple(of: 2) ? g.t2 : g.t1)
            }
            disc(x, y, y - last.bottom - last.size * 0.34, g.sig)
        case 10:
            disc(b.maxX - short * 0.1, b.minY + short * 0.3, short * 0.44, g.t2)
            disc(b.minX + short * 0.06, b.maxY - short * 0.06, short * 0.4, g.t1)
        case 11:
            for row in rows {
                let thickness = max(4, 0.08 * row.size)
                let rod = max(b.minY + 2, row.top - row.size * 0.42)
                stripe(rod - thickness / 2, thickness, row.next ? pigment(g.ink, 0.45) : g.ink)
            }
            if old.vertical != nil {
                stripe(b.minY + 2, 4, g.ink)
                if let lower = old.nextTarget, lower.minY > b.minY { stripe(lower.minY, 4, pigment(g.ink, 0.45)) }
            }
        case 12:
            // Keep the coarse, tapered field behind the much larger blocks
            // of the cut. No jacket decoding or sampling during a change.
            let u = max(1, (short / 17).rounded())
            let nx = Int(ceil(b.width / u)), ny = Int(ceil(b.height / u))
            let colors = g.groundRole == .hot ? [g.dark, g.deep, g.paper] : [g.dark, g.deep, g.hot]
            let field = colors.map { pigment($0, 0.25) }
            let gaps = rows.flatMap { row in
                row.words.map { $0.frame.insetBy(dx: -row.size * 0.3, dy: -row.size * 0.26) }
            }
            for i in 0..<nx {
                let chance = CGFloat(i) / CGFloat(nx) * 1.9 - 0.55
                for j in 0..<ny where Self.changeSeed(i * 31 + j * 17 + 5) <= chance {
                    let x = b.minX + CGFloat(i) * u, y = b.maxY - CGFloat(ny - j) * u
                    let pixel = CGRect(x: x, y: y, width: u + 0.5, height: u + 0.5)
                    guard !gaps.contains(where: { $0.intersects(pixel) }) else { continue }
                    let dx = CGFloat(i) - CGFloat(nx) * 0.62, dy = CGFloat(j) - CGFloat(ny) * 0.5
                    fill(pixel, field[dx * dx + dy * dy < 60 ? 2 : (dy > 7 ? 1 : 0)])
                }
            }
        case 13:
            if !old.book {
                stripe(b.minY, 5, g.ink)
                stripe(b.minY + 7, 1.25, g.ink)
                if old.vertical != nil, let first = old.firstTarget {
                    fill(CGRect(x: first.minX, y: b.minY, width: 2.5, height: b.height), g.ink)
                }
            }
            for (a, z) in zip(rows, rows.dropFirst()) {
                let y = (a.bottom + z.top) / 2, same = a.next == z.next
                fill(CGRect(x: a.box.minX, y: y, width: a.box.width, height: same ? 1.25 : 2.5),
                     same ? pigment(g.ink, 0.5) : g.ink)
            }
        case 16:
            for row in rows { stripe(row.mid - row.size * 0.02, row.size * 0.04, row.next ? g.t2 : pigment(g.ink, 0.6)) }
        case 17:
            let step = max(1, short / 9)
            var x = b.minX + step
            while x < b.maxX {
                fill(CGRect(x: x, y: b.minY, width: 1.5, height: b.height), g.t1)
                x += step
            }
            for row in rows {
                let h = row.bottom - row.top + row.size * 0.28, r = min(h * 0.14, 14)
                cg.setFillColor((row.next ? g.t1 : g.t2).uiColor.cgColor)
                for word in row.words {
                    let note = CGRect(x: word.frame.minX - row.size * 0.1, y: row.top - row.size * 0.13,
                                      width: word.frame.width + row.size * 0.2, height: h)
                    cg.addPath(CGPath(roundedRect: note, cornerWidth: r, cornerHeight: r, transform: nil))
                }
                cg.fillPath()
            }
        case 18:
            let road = g.groundRole == .paper || g.groundRole == .night ? g.deep : g.dark
            let land = switch g.groundRole {
            case .mid: g.deep
            case .deep: g.dark.mixed(with: g.deep, amount: 0.5)
            case .hot: g.deep.mixed(with: g.dark, amount: 0.4)
            default: g.dark
            }
            fill(b, land)
            func lane(_ center: CGFloat, _ width: CGFloat, _ start: CGFloat, _ end: CGFloat, _ color: Ink) {
                func point(_ side: CGFloat, _ y: CGFloat) -> CGPoint {
                    let distance = (y - b.minY + b.height / 2) / (b.height * 1.5)
                    return CGPoint(x: b.midX + (center + side * width) * b.width * 0.5 * distance, y: y)
                }
                cg.move(to: point(-1, start))
                cg.addLine(to: point(1, start))
                cg.addLine(to: point(1, end))
                cg.addLine(to: point(-1, end))
                cg.closePath()
                cg.setFillColor(color.uiColor.cgColor)
                cg.fillPath()
            }
            lane(0, 1.02, b.minY, b.maxY, road)
            lane(-0.965, 0.009, b.minY, b.maxY, g.hot)
            lane(0.965, 0.009, b.minY, b.maxY, g.hot)
            if !old.book {
                let dash = road.mixed(with: g.paper, amount: 0.3)
                for (a, z) in zip([b.minY] + rows.map(\.bottom), rows.map(\.top) + [b.maxY]) where z - a > 14 {
                    lane(0, 0.011, a + (z - a) * 0.24, z - (z - a) * 0.24, dash)
                }
            }
        case 19:
            guard !old.book else { return }
            let side = b.width > b.height * 1.15, left = old.phase.isMultiple(of: 2)
            let x = side ? b.minX + b.width * (left ? 0.33 : 0.67) : b.midX
            let y = side ? b.midY : b.minY + b.height * 0.3
            let r = side ? min(b.height * 0.46, b.width * 0.3) : min(b.width * 0.42, b.height * 0.24)
            disc(x, y, r, pigment(g.groundRole == .paper ? g.ink : .blackPoint, 0.66))
            disc(x, y, r * 0.3, g.ground)
            if side {
                fill(CGRect(x: left ? b.minX : x, y: b.minY, width: b.width * 0.33, height: b.height), g.ground)
            } else { stripe(b.minY, y - b.minY, g.ground) }
        case 20:
            let r = short * 0.42, step = r / 7, y = b.minY + b.height * 0.45 - r
            cg.addEllipse(in: CGRect(x: b.midX - r, y: y, width: 2 * r, height: 2 * r))
            cg.clip()
            for i in 0..<14 { stripe(y + CGFloat(i) * step, step * (0.72 - 0.03 * CGFloat(i)), g.t1) }
        case 22:
            let frame = b.insetBy(dx: 6, dy: 4)
            let thick = max(4, short * 0.016), notch = short * 0.07
            cg.setStrokeColor(g.ink.uiColor.cgColor)
            for inset in [thick / 2, thick * 2.1] {
                let rect = frame.insetBy(dx: inset, dy: inset)
                cg.setLineWidth(inset < thick ? thick : 1.25)
                cg.move(to: CGPoint(x: rect.minX + notch, y: rect.minY))
                for (i, x) in [rect.maxX, rect.maxX, rect.minX, rect.minX].enumerated() {
                    let corner = CGPoint(x: x, y: i == 0 || i == 3 ? rect.minY : rect.maxY)
                    let a = CGFloat(2 - i) * .pi / 2
                    cg.addArc(center: corner, radius: notch, startAngle: a, endAngle: a - .pi / 2, clockwise: true)
                }
                cg.closePath()
                cg.strokePath()
            }
        default: break // The remaining styles leave only the empty ground.
        }
    }
}
