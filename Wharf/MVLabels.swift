import UIKit

extension MVPrint {
    // MARK: - Manuscript

    func manuscript() {
        let upright = verticalScript
        let lengths = words.map { max(1, $0.glyphs) }
        let total = lengths.reduce(0, +) + (upright ? 0 : words.count - 1)
        let cap = upright ? min(h / 3.02, short * 0.30) * (0.8 + 0.2 * amp) : short * 0.17
        let pitch: CGFloat = upright ? 1.36 : 1.5 * 1.19
        var rail: CGFloat = 0
        var side: CGFloat = 0
        var starts = [(strip: Int, cell: Int)]()
        var capacity = 1
        var strips = 1

        // Pack whole words where possible. A word longer than a column may
        // continue at the head of the next one, without restarting its mark.
        let preferred = upright ? rows(in: bounds, count: 3).compactMap { $0.first } : []
        let limit = min(total, Int((upright ? h : w) / 3))
        let longest = lengths.max() ?? 1
        let annotated = words.indices.filter { words[$0].reading != nil }.map { lengths[$0] }.max() ?? 1
        let minimum = upright ? max(annotated, min(4, longest)) : longest
        guard limit >= minimum else { return plain() }
        for length in minimum...limit {
            var column = 0, cell = 0
            var positions = [(strip: Int, cell: Int)]()
            for i in words.indices {
                let wrap = cell + lengths[i] > length && lengths[i] <= length
                if cell >= length || (cell > 0 && (wrap || preferred.contains(i))) {
                    column += 1
                    cell = 0
                }
                positions.append((column, cell))
                cell += lengths[i]
                column += (cell - 1) / length
                cell = (cell - 1) % length + (upright ? 1 : 2)
            }
            let count = CGFloat(column + 1)
            let needsRail = upright && words.indices.contains { positions[$0].strip == 0 && words[$0].reading != nil }
            let gutter: CGFloat = needsRail ? 0.36 : 0
            let across = upright ? w / (count * pitch - 0.36 + gutter) : w / CGFloat(length)
            let down = upright ? h / CGFloat(length) : h / (count * pitch)
            let candidate = min(cap, across, down)
            if candidate > side * (upright ? 1 : 1.03) {
                side = candidate
                rail = gutter
                starts = positions
                capacity = length
                strips = column + 1
            }
        }
        guard side >= 3 else { return plain() }
        if !upright { side *= 0.86 + 0.14 * amp }
        let step = side * pitch
        let cellHeight = side * (upright ? 1 : 1.5)
        let em = cellHeight * (upright ? 0.84 : 0.92)
        let spare = max(0, Int((w / side + 0.36 - rail) / pitch) - strips)
        let x0 = upright ? w - (1 + rail) * side - CGFloat(spare / 2) * step : 0
        let reserve: CGFloat = !upright && words.contains { $0.reading != nil } ? side * 0.25 : 0
        let y0 = upright ? (h - side * floor(h / side)) / 2 : (h - CGFloat(strips - 1) * step - cellHeight + reserve) / 2
        let rule = (ink == dark && sig != dark ? sig : ink).withAlphaComponent(0.43)
        let grid = CGMutablePath()
        if upright {
            var x = x0 + floor((artBounds.maxX - x0) / step) * step
            while x + side >= artBounds.minX {
                grid.addLines(between: [CGPoint(x: x, y: 0), CGPoint(x: x, y: h)])
                grid.addLines(between: [CGPoint(x: x + side, y: 0), CGPoint(x: x + side, y: h)])
                for y in stride(from: y0, through: h, by: side) {
                    grid.addLines(between: [CGPoint(x: x, y: y), CGPoint(x: x + side, y: y)])
                }
                x -= step
            }
        } else {
            let first = ceil(artBounds.minX / side) * side
            for y in stride(from: y0 - ceil(y0 / step) * step, through: h, by: step) {
                for edge in [y, y + cellHeight] {
                    grid.addLines(between: [CGPoint(x: artBounds.minX, y: edge), CGPoint(x: artBounds.maxX, y: edge)])
                }
                for x in stride(from: first, through: artBounds.maxX, by: side) {
                    grid.addLines(between: [CGPoint(x: x, y: y), CGPoint(x: x, y: y + cellHeight)])
                }
            }
        }
        scoped {
            cg.addPath(grid)
            cg.setStrokeColor(rule.cgColor)
            cg.setLineWidth(min(1.5, side * 0.035))
            cg.strokePath()
        }
        // Only the ruling bleeds; the cells, readings and marks stay on the page.
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: bounds)
        for i in words.indices {
            let delay = min(0.04, 0.2 / CGFloat(lengths[i]))
            for k in 0..<lengths[i] {
                let offset = starts[i].cell + k
                let strip = CGFloat(starts[i].strip + offset / capacity)
                let cell = CGFloat(offset % capacity)
                let x = upright ? x0 - strip * step : x0 + cell * side
                let y = upright ? y0 + cell * side : y0 + strip * step
                let box = CGRect(x: x, y: y, width: side, height: cellHeight)
                let lit = i == active && (reduced || elapsed + 0.03 >= CGFloat(k) * delay)
                if lit || words[i].past { fill(box, lit ? sig : t2) }
                drawLetter(i, glyph: k, in: box, em: em, color: lit ? onSig : color(i))
            }
            if words[i].reading != nil {
                let strip = CGFloat(starts[i].strip), cell = CGFloat(starts[i].cell)
                let length = CGFloat(lengths[i]) * side
                // Keep this rail entirely outside the highlighted cells, so
                // even the first frame of the per-letter reveal has one ink.
                let gutter = upright
                    ? CGRect(x: x0 - strip * step + side * 1.04, y: y0 + cell * side + 0.06 * side,
                             width: side * 0.28, height: length - 0.12 * side)
                    : CGRect(x: x0 + cell * side + 0.06 * side, y: y0 + strip * step - 0.25 * side,
                             width: length - 0.12 * side, height: side * 0.22)
                drawGutter(i, in: gutter, vertical: upright, color: ink)
            }
        }
    }

    // Quiet ink is proofed on the cloth or station plate, not the page.
    private func labelInks(_ pen: UIColor, on surface: UIColor) -> (waiting: UIColor, past: UIColor) {
        func swatch(_ color: UIColor) -> LyricMVPalette.Swatch {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: nil)
            return .init(red: Double(r), green: Double(g), blue: Double(b))
        }
        let stock = swatch(pen), base = swatch(surface)
        func lettering(_ minimum: Double) -> UIColor {
            if highContrast || whole { return legible(pen, on: surface, minimum: minimum) }
            var last = stock
            for step in 1...31 {
                let next = stock.mixed(with: base, amount: Double(step) * 0.02)
                guard next.contrast(with: base) >= minimum else { break }
                last = next
            }
            return legible(last.uiColor, on: surface, minimum: minimum)
        }
        return (lettering(4.5), lettering(5.6))
    }

    // MARK: - Noren

    private func norenDyes() -> [(cloth: UIColor, waiting: UIColor, past: UIColor)] {
        // On the hot ground only the current cloth uses the dark pigment.
        let cloths: [UIColor] = switch groundRole {
        case .hot, .paper: [deep, mid]
        case .deep: [dark, mid]
        case .mid: [dark, deep]
        case .night, .home, .away: [mid, deep]
        }
        return cloths.map { dye in
            let inks = labelInks(paper, on: dye)
            return (dye, inks.waiting, inks.past)
        }
    }

    func noren() {
        let edges = words.breakEdges
        let units = edges.count - 1
        guard units > 0 else { return }
        var groups = [[Int]]()
        var size: CGFloat = 0
        for count in 1...min(4, units) {
            let height = h / CGFloat(count)
            var candidate = [[Int]]()
            var first = 0
            var limit = CGFloat.infinity
            // Balance by cloth count, moving each cut to a legal boundary
            // while leaving at least one unit for every remaining rod.
            for remaining in (1...count).reversed() {
                let start = edges[first]
                let target = start + (words.count - start + remaining - 1) / remaining
                var end = first + 1
                while end <= units - remaining && abs(edges[end + 1] - target) <= abs(edges[end] - target) {
                    end += 1
                }
                let row = Array(start..<edges[end])
                candidate.append(row)
                first = end
                let width = w / CGFloat(row.count)
                let available = height - min(40, 0.2 * height)
                for i in row {
                    let word = words[i]
                    if verticalScript {
                        let length = 1.02 * CGFloat(max(1, word.glyphs))
                        let across = width * (word.reading == nil ? 0.76 : 0.60)
                        limit = min(limit, across, available * 0.9 / length)
                    } else {
                        let across = (width - min(10, width * 0.1)) * 84 / max(1, word.width)
                        limit = min(limit, across, height * 0.4, available * 80 / max(1, word.height))
                    }
                }
            }
            if limit > size * 1.02 {
                size = limit
                groups = candidate
            }
        }
        guard size > 2 else { return plain() }
        size *= 0.9 + 0.1 * amp
        let height = h / CGFloat(groups.count)
        let rod = min(height * 0.055, max(5, 0.02 * height))
        let dyes = norenDyes()
        for (j, row) in groups.enumerated() {
            let y = CGFloat(j) * height
            let pitch = w / CGFloat(row.count)
            let inset = min(3, pitch * 0.045)
            for (k, i) in row.enumerated() {
                let word = words[i]
                let slot = verticalScript ? row.count - 1 - k : k
                let x = CGFloat(slot) * pitch + inset
                let width = pitch - 2 * inset
                let wave = min(10, width * 0.06, height * 0.05)
                let length = verticalScript ? CGFloat(word.glyphs) * 1.02 * size : word.height * size / 100
                let room = height - min(40, height * 0.2) - max(length, size)
                let drop = max(0, min(room * 0.5, height * 0.16))
                let down = active == i ? drop * phase(0.16) : 0
                let slack = (room - drop) * (0.2 + 0.5 * seed(i))
                let trim = verticalScript ? min(34, height * 0.16) : height * 0.26
                let hang = rod + length + trim + slack * (verticalScript ? 1 : 0.4)
                let bottom = y + min(hang, height - drop - wave) + down
                let cloth = CGMutablePath()
                cloth.move(to: CGPoint(x: x, y: y))
                cloth.addLine(to: CGPoint(x: x + width, y: y))
                cloth.addLine(to: CGPoint(x: x + width, y: bottom))
                cloth.addQuadCurve(to: CGPoint(x: x + width / 2, y: bottom),
                                   control: CGPoint(x: x + width * 0.75, y: bottom + wave))
                cloth.addQuadCurve(to: CGPoint(x: x, y: bottom),
                                   control: CGPoint(x: x + width * 0.25, y: bottom - wave))
                cloth.closeSubpath()
                let dye = dyes[(lineIndex + i) % dyes.count]
                scoped {
                    cg.addPath(cloth)
                    cg.setFillColor((active == i ? sig : dye.cloth).cgColor)
                    cg.fillPath()
                }
                let center = (y + rod + down + bottom) / 2
                let top = verticalScript ? center - length / 2 : bottom - length - min(size * 0.25, height * 0.08)
                let box = CGRect(x: x + width * 0.04, y: top, width: width * 0.92, height: length)
                let normal = word.past ? dye.past : dye.waiting
                draw(i, in: box, color: active == i ? onSig : normal, vertical: verticalScript)
            }
            fill(toSides(CGRect(x: 0, y: y, width: w, height: rod)), ink)
        }
    }

    // MARK: - Label typography

    private func labelSize(_ row: [Int], space: CGFloat) -> CGSize {
        var width = space * CGFloat(row.count - 1)
        var height: CGFloat = 0
        for i in row {
            width += words[i].width / 100
            height = max(height, words[i].height / 100)
        }
        return CGSize(width: width, height: height)
    }

    private func labelFrame(inset: CGFloat, radius: CGFloat, lineWidth: CGFloat) {
        // Extend the rules into the outside margins, never into the fold.
        let left = min(bounds.minX, artBounds.minX + 9)
        let right = max(bounds.maxX, artBounds.maxX - 11)
        let frame = CGRect(x: left, y: 0, width: right - left, height: h)
        let r = frame.insetBy(dx: inset, dy: inset)
        let path = CGMutablePath()
        let corners = [CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY),
                       CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.minY)]
        for (i, corner) in corners.enumerated() {
            let angle = CGFloat.pi + CGFloat(i) * .pi / 2
            path.addArc(center: corner, radius: radius, startAngle: angle,
                        endAngle: angle - .pi / 2, clockwise: true)
        }
        path.closeSubpath()
        scoped {
            cg.addPath(path)
            cg.setStrokeColor(ink.cgColor)
            cg.setLineWidth(lineWidth)
            cg.strokePath()
        }
    }

    func matchbox() {
        let border = min(short * 0.029, max(5, short * 0.022))
        let pad = border * 4.4 + short * 0.035
        let inner = bounds.insetBy(dx: pad, dy: pad * 0.82)
        let space: CGFloat = verticalScript ? 0.7 : 0.78
        let leading: CGFloat = verticalScript ? 0.36 : 0.5
        let groups = rows(in: inner, count: 3, gap: leading, space: space)
        let holds = groups.map { row in row.reduce(CGFloat.zero) { $0 + words[$1].duration } }
        let main = holds.firstIndex(of: holds.max() ?? 0) ?? 0
        let sizes = groups.map { labelSize($0, space: space) }
        let limits = sizes.map { inner.width / ($0.width * 1.06 + 0.9) }
        func scale(_ i: Int, _ ceiling: CGFloat) -> CGFloat {
            min(limits[i], ceiling * (i == main ? 1 : 0.78))
        }
        let gaps = CGFloat(groups.count - 1)
        var low: CGFloat = 0
        var high = max(inner.width, inner.height) * 2
        for _ in 0..<22 {
            let mid = (low + high) / 2
            var total = leading * min(mid, inner.height * 0.3) * gaps
            for i in sizes.indices { total += sizes[i].height * scale(i, mid) }
            if total > inner.height { high = mid } else { low = mid }
        }
        low *= 0.9 + 0.1 * amp
        let sizesInPoints = sizes.indices.map { scale($0, low) }
        guard (sizesInPoints.min() ?? 0) >= 2 else { return plain() }
        var gap = leading * min(low, inner.height * 0.3)
        var used: CGFloat = 0
        for j in sizes.indices { used += sizes[j].height * sizesInPoints[j] }
        if gaps > 0 { gap = min(gap * 2.4, (inner.height - used) / gaps) }
        var y = (h - used - gap * gaps) / 2
        let thin = min(1.5, border * 0.38)
        labelFrame(inset: border * 0.5, radius: short * 0.1, lineWidth: border)
        labelFrame(inset: border * 2.1, radius: short * 0.1, lineWidth: thin)
        for (j, row) in groups.enumerated() {
            let size = sizesInPoints[j]
            var x = (w - sizes[j].width * size) / 2
            y += sizes[j].height * size
            for i in row {
                let width = words[i].width * size / 100
                let height = words[i].height * size / 100
                let box = CGRect(x: x, y: y - height, width: width, height: height)
                let grow = active == i ? phase(0.15) * min(0.03, 0.16 * size / max(1, width)) : 0
                let text = box.insetBy(dx: -width * grow, dy: -height * grow)
                draw(i, in: text, color: color(i))
                if active == i {
                    let k = 0.42 + 0.58 * phase(0.16)
                    let gem = min(26, size * 0.16)
                    let d = gem + size * space * 0.14 + (1 - k) * gem * 1.4
                    let mid = text.midY + (words[i].reading == nil ? 0 : height * 0.14)
                    for cx in [text.minX - d, text.maxX + d] {
                        polygon([CGPoint(x: cx - gem * k * 0.78, y: mid), CGPoint(x: cx, y: mid - gem * k * 1.25),
                                 CGPoint(x: cx + gem * k * 0.78, y: mid), CGPoint(x: cx, y: mid + gem * k * 1.25)], ink)
                    }
                }
                x += width + space * size
            }
            if j + 1 < groups.count {
                let cy = y + gap / 2
                let q = min(short * 0.016, inner.width * 0.014, gap * 0.22)
                let span = max(q * 5.5, inner.width * 0.06)
                let end = inner.width * 0.38
                for direction in [CGFloat(-1), CGFloat(1)] {
                    line([CGPoint(x: w / 2 + direction * span, y: cy), CGPoint(x: w / 2 + direction * end, y: cy)], ink, thin)
                }
                for d in -1...1 {
                    let cx = w / 2 + CGFloat(d) * q * 3.4
                    oval(CGRect(x: cx - q, y: cy - q, width: 2 * q, height: 2 * q), d == 0 ? sig : ink)
                }
                y += gap
            }
        }
    }

    // MARK: - Route

    func route() {
        let space: CGFloat = 1.05
        var groups = [[Int]]()
        var sizes = [CGSize]()
        var size: CGFloat = 0
        for count in min(2, words.count)...min(4, words.count) {
            let candidate = rows(in: bounds, count: count, gap: space, space: space)
            guard !candidate.isEmpty else { return }
            let metrics = candidate.map { labelSize($0, space: space) }
            let width = metrics.map(\.width).max() ?? 1
            let height = metrics.reduce(CGFloat(candidate.count - 1) * space) { $0 + $1.height }
            let limit = min(short * 0.24 * amp, w / ((width + 0.68) * 1.12 + 0.08), h / (height + 0.86))
            if limit > size * 1.012 {
                size = limit
                groups = candidate
                sizes = metrics
            }
            if candidate.count < count { break }
        }
        guard size > 2 else { return plain() }
        let edge = size * 0.34
        let ring = size * 0.07
        let heights = sizes.map { $0.height * size }
        let gaps = CGFloat(groups.count - 1)
        let used = heights.reduce(0, +) + gaps * space * size
        let extra = max(0, h - used - size * 0.86) * 0.62
        var y = (h - used - (gaps > 0 ? extra : 0)) / 2
        let alignment: [CGFloat] = [0.08, 0.8, 0.3]
        var boxes = [CGRect](repeating: .zero, count: words.count)
        var bands = [CGRect]()
        var track = [CGFloat]()
        for (j, row) in groups.enumerated() {
            let width = sizes[j].width * size + edge * 2
            let reserve = width * 0.06 + ring * 0.56
            let slack = max(0, w - width - reserve * 2)
            var x = edge + reserve + slack * alignment[(lineIndex + j) % alignment.count]
            y += heights[j]
            var band = CGRect.null
            var mid = CGFloat.infinity
            for i in row {
                let word = words[i]
                let box = CGRect(x: x, y: y - word.height * size / 100, width: word.width * size / 100, height: word.height * size / 100)
                boxes[i] = box
                band = band.union(box.insetBy(dx: -edge, dy: -size * 0.26))
                mid = min(mid, box.midY)
                x += box.width + space * size
            }
            bands.append(band)
            track.append(mid)
            y += size * space + extra / max(1, gaps)
        }
        let thickness = size * 0.2
        scoped {
            cg.setLineJoin(.round)
            for direction in [CGFloat(-1), CGFloat(1)] {
                let off = direction * thickness * 0.56
                var points = [CGPoint(x: artBounds.minX - thickness, y: track[0] + off)]
                for j in 1..<bands.count {
                    let a = track[j - 1] + off, b = track[j] + off
                    let mid = (bands[j - 1].maxY + bands[j].minY) / 2 + off
                    let c = min(edge, w * 0.06, (mid - a) / 2, (b - mid) / 2)
                    let right = min(w - thickness, max(w * 0.6, bands[j - 1].maxX + size * 0.5)) + off
                    let left = max(thickness, min(w * 0.4, bands[j].minX - size * 0.5)) + off
                    points += [CGPoint(x: right - c, y: a), CGPoint(x: right, y: a + c),
                               CGPoint(x: right, y: mid - c), CGPoint(x: right - c, y: mid),
                               CGPoint(x: left + c, y: mid), CGPoint(x: left, y: mid + c),
                               CGPoint(x: left, y: b - c), CGPoint(x: left + c, y: b)]
                }
                points.append(CGPoint(x: artBounds.maxX + thickness, y: track[track.count - 1] + off))
                line(points, direction < 0 ? sig : deep, thickness)
            }
        }
        let plate = groundRole == .paper ? ground : paper
        let inks = labelInks(dark, on: plate)
        let outline = ink == dark ? dark : ground
        func station(_ i: Int) {
            let current = i == active
            let box = boxes[i]
            let base = box.insetBy(dx: -edge, dy: -size * 0.26)
            // Do not let a very long station's pop reach the next word.
            let grow = current ? min(0.06, size * 0.56 / base.width) * phase(0.15) : 0
            let face = base.insetBy(dx: -base.width * grow, dy: -base.height * grow)
            let radius = min(face.height / 2, size * 0.5 * (1 + grow * 2))
            fill(face.insetBy(dx: -ring / 2, dy: -ring / 2), outline, radius: radius + ring / 2)
            fill(face.insetBy(dx: ring / 2, dy: ring / 2), current ? sig : plate, radius: radius - ring / 2)
            let text = box.insetBy(dx: -box.width * grow, dy: -box.height * grow)
            let normal = words[i].past ? inks.past : inks.waiting
            draw(i, in: text, color: current ? onSig : normal)
        }
        for i in words.indices where i != active { station(i) }
        if let active { station(active) }
    }
}
