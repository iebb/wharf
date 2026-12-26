import UIKit

extension MVPrint {
    // MARK: 9 – Skyline

    func skyline() {
        let cap: CGFloat = verticalScript ? 3.1 : 3.4
        let units = words.map { $0.width + (verticalScript ? 10 : 16) }
        var streets = [[Int]]()
        var scale: CGFloat = 0
        var best: CGFloat = 0
        // Reward a broad face, but leave enough room above every street for
        // a convincing rise. The tallest word includes its reading rail.
        for n in 1...min(5, words.count) {
            let candidate = rows(in: bounds, count: n)
            let band = h / CGFloat(candidate.count)
            let advance = candidate.map { row in row.reduce(CGFloat.zero) { $0 + units[$1] } }.max() ?? 1
            let height = words.map(\.height).max() ?? 100
            let room = band - min(26, band * 0.14)
            let s = min(w / advance, room / height)
            let rise = min(cap, room / (s * height))
            var score = sqrt(s) * min(3, rise)
            if rise < 1.5 { score *= 0.5 }
            if rise >= cap { score *= 0.7 }
            if score > best * 1.02 {
                best = score
                streets = candidate
                scale = s
            }
        }
        guard scale > 0 else { return plain() }
        let band = h / CGFloat(streets.count)
        let inset = min(13, band * 0.07)
        let waiting: [CGFloat] = [0.10, 0.34, 0.20, 0.42]
        let held: [CGFloat] = [0.70, 1, 0.82, 0.92]
        // On the hot page only the current tower may use the dark pigment.
        let towers: [UIColor] = switch groundRole {
        case .night: [mid, deep]
        case .deep: [mid, dark]
        case .mid: [deep, dark]
        case .hot, .paper, .home, .away: [deep, mid]
        }
        for (j, row) in streets.enumerated() {
            let unit = w / row.reduce(CGFloat.zero) { $0 + units[$1] }
            let floor = CGFloat(j + 1) * band
            let tallest = row.map { words[$0].height }.max() ?? 100
            let rise = min(cap, (band - 2 * inset) / (scale * tallest))
            let low = max(0.36, 0.8 / rise)
            var x: CGFloat = 0
            for i in row {
                let word = words[i]
                let width = unit * units[i]
                let rest = low + (1 - low) * (whole ? held[i % 4] : waiting[i % 4])
                var lift: CGFloat = 0
                if i == active {
                    lift = phase(0.13)
                } else if word.past, let active, i == active - 1 {
                    lift = 1 - phase(0.3)
                }
                let height = word.height * scale * rise * (rest + (1 - rest) * lift)
                let tower = CGRect(x: x, y: floor - height - 2 * inset, width: width + 0.25, height: height + 2 * inset)
                let surface = i == active ? sig : towers[i % 2]
                fill(toSides(tower), surface)
                let text = CGRect(x: x + (width - word.width * scale) / 2, y: floor - inset - height,
                                  width: word.width * scale, height: height)
                let letters = i == active ? onSig : streetInk(i, on: surface)
                draw(i, in: text, color: letters, stretch: true)
                x += width
            }
        }
    }

    // These shapes are dark even on a light page. Proof the quiet ink
    // against its actual surface, leaving the cover pigment intact.
    private func streetInk(_ i: Int, on surface: UIColor) -> UIColor {
        if whole || highContrast || active == i { return paper }
        let minimum = words[i].past ? 5.6 : 4.5
        if theme == 17 { return legible(color(i), on: surface, minimum: minimum) }
        func swatch(_ color: UIColor) -> LyricMVPalette.Swatch {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: nil)
            return .init(red: Double(r), green: Double(g), blue: Double(b))
        }
        // Mix paper into the actual tower or road, never the page ink.
        let stock = swatch(paper), base = swatch(surface)
        var result = stock
        for step in 1...31 {
            let next = stock.mixed(with: base, amount: Double(step) * 0.02)
            guard next.contrast(with: base) >= minimum else { break }
            result = next
        }
        return result.uiColor
    }

    // MARK: 15 – Weight

    func weight() {
        let right = !lineIndex.isMultiple(of: 2)
        let anchor: CGFloat = switch lineIndex % 3 {
        case 0: 1
        case 1: 0
        default: 0.5
        }
        polygon([CGPoint(x: artBounds.minX, y: right ? 0 : h),
                 CGPoint(x: artBounds.maxX, y: 0), CGPoint(x: artBounds.maxX, y: h)], t1)
        let space: CGFloat = verticalScript ? 0.04 : 0.24
        let lines = rows(in: bounds, gap: 0.12, space: space, fill: true)
        // Measure only once in the black face. Swapping faces must not
        // redistribute the spare width or change a line break.
        let frames = streetFrames(lines, gap: 0.12, space: space, cap: short * 0.46 * amp, spread: 0, anchor: anchor)
        for row in lines {
            let dx = right ? w - (row.last.map { frames[$0].maxX } ?? w) : 0
            for i in row {
                draw(i, in: frames[i].offsetBy(dx: dx, dy: 0), color: color(i), heavy: whole || i == active)
            }
        }
    }

    // Cap short rows without changing the baseline shared by their words.
    // Weight anchors the stack; Blinds distributes some slack between rows.
    private func streetFrames(_ lines: [[Int]], gap: CGFloat, space: CGFloat, cap: CGFloat,
                              spread: CGFloat, anchor: CGFloat = 0.5) -> [CGRect] {
        var frames = fit(lines, in: bounds, gap: gap, space: space, fill: true, align: 0)
        var used: CGFloat = 0
        var last: CGFloat = 0
        for (j, row) in lines.enumerated() {
            guard let first = row.first else { continue }
            let top = row.map { frames[$0].minY }.min() ?? 0
            let bottom = frames[first].maxY
            let scale = min(1, cap * words[first].height / max(0.001, frames[first].height * 100))
            if j > 0 { used += top - last }
            for i in row {
                let box = frames[i]
                frames[i] = CGRect(x: box.minX * scale, y: used + (box.minY - top) * scale,
                                   width: box.width * scale, height: box.height * scale)
            }
            used += (bottom - top) * scale
            last = bottom
        }
        let free = max(0, h - used)
        for (j, row) in lines.enumerated() {
            let position = lines.count > 1 ? CGFloat(j) / CGFloat(lines.count - 1) : 0.5
            let dy = free * (anchor + (position - 0.5) * spread)
            for i in row { frames[i].origin.y += dy }
        }
        return frames
    }

    // MARK: 17 – Piano Roll

    func piano() {
        let lines = rows(in: bounds, count: 6, space: 0.4)
        let pitch = h / CGFloat(lines.count)
        let hasReading = words.contains { $0.reading != nil }
        let maxSize = min(pitch * (hasReading ? 0.56 : 0.72), short * 0.2)
        // With only line timing, give every row the same full measure and
        // type size. Do not synthesize attacks, a time grid or a playhead.
        if whole {
            let widths = lines.map { row in row.reduce(CGFloat.zero) { $0 + words[$1].width + 40 } }
            let tallest = words.map(\.height).max() ?? 100
            let scale = min(maxSize / 100, w * 0.94 / (widths.max() ?? 100), pitch * 0.81 / tallest)
            for (j, row) in lines.enumerated() {
                let center = (CGFloat(j) + 0.5) * pitch
                let bar = CGRect(x: 0, y: center - pitch * 0.45, width: w, height: pitch * 0.9)
                fill(bar, sig, radius: min(bar.height * 0.16, 18 * scale))
                var x = (w - widths[j] * scale) / 2 + 20 * scale
                for i in row {
                    let height = words[i].height * scale
                    let text = CGRect(x: x, y: center - height / 2, width: words[i].width * scale, height: height)
                    draw(i, in: text, color: onSig)
                    x = text.maxX + 40 * scale
                }
            }
            return
        }
        // Convert the half-second grid into score coordinates, including
        // silence. Use the longest interval to minimize rounding error.
        let longest = words.max { $0.end - $0.start < $1.end - $1.start } ?? words[0]
        let span = max(0.4, longest.duration / max(0.001, longest.end - longest.start))
        let step = max(6, w * 0.5 / span)
        var x: CGFloat = 0
        while x < w {
            fill(CGRect(x: x - 1, y: 0, width: 2, height: h).intersection(bounds), t1)
            x += step
        }
        let still = reduced
        let head = active.map { i in
            let word = words[i]
            return (word.start + (word.end - word.start) * (still ? 0 : progress)) * w
        }
        for (j, row) in lines.enumerated() {
            let center = (CGFloat(j) + 0.5) * pitch
            let units = row.reduce(CGFloat.zero) { $0 + words[$1].width + 40 }
            let height = row.map { words[$0].height }.max() ?? 100
            let scale = min(maxSize / 100, w * 0.94 / units, pitch * 0.81 / height)
            let pad = 18 * scale
            var edge: CGFloat = 0
            var later = units * scale
            var labels: [CGRect] = []
            // Reserve the remaining notes first, then slide each label as
            // close as possible to the recorded attack without a collision.
            for i in row {
                let width = words[i].width * scale
                later -= width + 40 * scale
                let left = max(edge + pad, min(w * words[i].start + pad, w - later - width - pad))
                let height = words[i].height * scale
                labels.append(CGRect(x: left, y: center - height / 2, width: width, height: height))
                edge = left + width + 22 * scale
            }
            for (k, i) in row.enumerated() {
                let word = words[i]
                let text = labels[k]
                let left = k == 0 ? 0 : (labels[k - 1].maxX + text.minX) / 2
                let right = k + 1 == row.count ? w : (labels[k + 1].minX + text.maxX) / 2
                let start = max(left, min(w * word.start, text.minX - pad * 0.7))
                let end = min(right, max(w * word.end - 3, text.maxX + pad * 0.7))
                let note = CGRect(x: start, y: center - 0.45 * pitch, width: end - start, height: 0.9 * pitch)
                let radius = min(note.height * 0.16, pad)
                let finished = word.past && i != active
                fill(note, finished ? mid : t2, radius: radius)
                if i == active && still {
                    fill(note, sig, radius: radius)
                    draw(i, in: text, color: onSig)
                } else {
                    draw(i, in: text, color: finished ? streetInk(i, on: mid) : color(i))
                    if i == active, let head {
                        let tail = max(0, end - w * word.end)
                        let close = max(0, 1 - (1 - progress) * word.duration / 0.16)
                        let edge = min(end, max(start + min(3, note.width), head + tail * close * close))
                        scoped {
                            cg.clip(to: CGRect(x: start, y: note.minY, width: edge - start, height: note.height))
                            fill(note, sig, radius: radius)
                            draw(i, in: text, color: onSig)
                        }
                    }
                }
            }
        }
        if let head {
            let thickness = min(4, short * 0.012)
            fill(CGRect(x: head - thickness / 2, y: 0, width: thickness, height: h).intersection(bounds), sig)
        }
    }

    // MARK: 18 – Road

    // Keep the vanishing point on the text, even with one-sided bleed.
    struct Road {
        let page: CGRect
        var tilt: CGFloat { CGFloat.pi * (page.height > page.width ? 27 : 40) / 180 }

        private func stripe(_ left: CGFloat, _ right: CGFloat) -> [CGPoint] {
            let scale = 1 - tan(tilt) / 1.5
            let x = page.midX
            return [CGPoint(x: x + left, y: page.maxY), CGPoint(x: x + right, y: page.maxY),
                    CGPoint(x: x + right * scale, y: page.minY), CGPoint(x: x + left * scale, y: page.minY)]
        }

        private func offset(_ edge: CGFloat) -> CGFloat { (edge - page.midX) * 1.032 }

        func surface(_ art: CGRect) -> [CGPoint] {
            stripe(offset(art.minX), offset(art.maxX))
        }

        func rail(at edge: CGFloat, artWidth: CGFloat) -> [CGPoint] {
            let center = offset(edge) * 0.955
            let half = min(9, artWidth * 0.02)
            return stripe(center - half, center + half)
        }
    }

    func road() {
        let road = Road(page: bounds)
        let tilt = road.tilt
        let distance = h * 1.5
        let sine = sin(tilt), cosine = cos(tilt)
        // Invert the perspective projection at the far edge of the type.
        let depth = h * 0.94 / (cosine - 0.94 * sine / 1.5)
        fill(artBounds, t2)
        polygon(road.surface(artBounds), dark)
        let stripeInk = groundRole == .hot ? paper : hot
        for edge in [artBounds.minX, artBounds.maxX] {
            polygon(road.rail(at: edge, artWidth: artBounds.width), stripeInk)
        }

        let frames = streetRoadLayout(depth: depth, tilt: tilt, distance: distance)
        guard !frames.isEmpty else {
            fill(artBounds, ground)
            return plain()
        }
        var lastBase: CGFloat = 0
        for row in frames {
            guard let first = row.first else { continue }
            let v = first.box.minY
            let baseY = h - v * cosine * distance / (distance + v * sine)
            for (k, item) in row.enumerated() {
                let box = item.box
                let i = item.index
                // Rotate around the baseline. Limit the lift where it would
                // intercept the previous street or a neighbour on this one.
                var lift: CGFloat = 0
                if active == i {
                    var upper = tilt * 0.74
                    for _ in 0..<8 {
                        let beta = (lift + upper) / 2
                        let z = v * sine + box.height * sin(tilt - beta)
                        let y = v * cosine + box.height * cos(tilt - beta)
                        let top = h - y * distance / (distance + z)
                        let spread = 1 - box.height * sin(beta) / (distance * cosine)
                        let left = k == 0 || box.minX >= row[k - 1].box.maxX * spread
                        let right = k + 1 == row.count || box.maxX <= row[k + 1].box.minX * spread
                        let outer = max(-box.minX, box.maxX) - box.width * 0.22
                        if top >= lastBase + 9, left, right, outer <= w * 0.46 * spread { lift = beta }
                        else { upper = beta }
                    }
                    lift *= phase(0.18)
                }
                streetProject(i, box: box, tilt: tilt, lift: lift, distance: distance, paint: streetInk(i, on: dark))
            }
            lastBase = baseY
        }
    }

    // Plane coordinates: x about the road centre, y measured away from us.
    private func streetRoadLayout(depth: CGFloat, tilt: CGFloat, distance: CGFloat) -> [[(index: Int, box: CGRect)]] {
        let space: CGFloat = verticalScript ? 7 : 27
        let gap: CGFloat = 0.13
        let sine = sin(tilt), cosine = cos(tilt)
        let plane = CGRect(x: 0, y: 0, width: w * 0.89, height: depth * 0.95)
        var result = [[(index: Int, box: CGRect)]]()
        var best: CGFloat = 0
        for count in min(2, words.count)...min(4, words.count) {
            let lines = rows(in: plane, count: count, gap: gap, space: space / 100, fill: true)
            let widths = lines.map { row in row.reduce(-space) { $0 + space + words[$1].width } }
            let heights = lines.map { row in row.map { words[$0].height }.max() ?? 100 }
            let overheads = lines.indices.map { j -> CGFloat in
                let reading = lines[j].contains { words[$0].reading != nil }
                let factor: CGFloat = j == 0 ? 0.4 : (reading ? 1.68 : 0.8)
                return factor * min(100, heights[j]) + (j > 0 ? gap * 100 : 0)
            }
            // Reserve nine screen points even before the word rises. Invert
            // the projection at the previous baseline, where depth varies.
            func baselines(at ceiling: CGFloat) -> [CGFloat] {
                var v = depth * 0.97
                return lines.indices.map { j in
                    guard v > 0 else { return 0 }
                    let scale = min(ceiling, plane.width / widths[j])
                    let previous = j == 0 ? h : v * cosine * distance / (distance + v * sine)
                    let above = previous - 9
                    let limit = above * distance / (distance * cosine - above * sine)
                    v = min(v - overheads[j] * scale, limit) - heights[j] * scale
                    return v
                }
            }
            // Independent row sizes, with a shared ceiling fitted to depth.
            var lo: CGFloat = 0, hi = depth * 0.0042 * (0.8 + amp * 0.2)
            for _ in 0..<14 {
                let mid = (lo + hi) / 2
                if (baselines(at: mid).last ?? 0) >= depth * 0.02 { lo = mid } else { hi = mid }
            }
            let scales = widths.map { min(lo, plane.width / $0) }
            let score = lines.indices.reduce(CGFloat.zero) { $0 + widths[$1] * scales[$1] * scales[$1] }
            guard score > best else { continue }
            best = score
            let bases = baselines(at: lo)
            let free = (bases.last ?? 0) - depth * 0.02
            result = lines.enumerated().map { j, row in
                let scale = scales[j]
                let fraction = lines.count > 1 ? 0.25 + 0.5 * CGFloat(j) / CGFloat(lines.count - 1) : 0.5
                let v = bases[j] - free * fraction
                var x = -widths[j] * scale / 2
                return row.map { i in
                    let box = CGRect(x: x, y: v, width: words[i].width * scale, height: words[i].height * scale)
                    x = box.maxX + space * scale
                    return (i, box)
                }
            }
        }
        return result
    }

    private func streetProject(_ index: Int, box: CGRect, tilt: CGFloat, lift: CGFloat, distance: CGFloat, paint: UIColor) {
        guard !box.isEmpty else { return }
        let baseY = box.minY * cos(tilt), baseZ = box.minY * sin(tilt)
        let dy = cos(tilt - lift), dz = sin(tilt - lift)
        let taper = tan(tilt) / distance
        func edge(_ height: CGFloat) -> (x: CGFloat, y: CGFloat, scale: CGFloat) {
            let scale = distance / (distance + baseZ + height * dz)
            let y = h - (baseY + height * dy) * scale
            // The lifted face can be wider than the road at its new height.
            // Taper only the outside edge, keeping it clear of the rails.
            let limit = w * 0.46 * (1 - (h - y) * taper)
            let left = max(-limit, box.minX * scale)
            let right = min(limit, box.maxX * scale)
            return (w / 2 + (left + right) / 2, y, (right - left) / box.width)
        }
        // Projected width varies linearly in screen y until an edge hits a
        // rail. Group adjacent pixel rows while the width varies by ≤ 0.5 pt,
        // including the tapered parts, without redrawing subpixel bands.
        let pixel = 1 / max(1, hypot(cg.ctm.c, cg.ctm.d))
        let base = edge(0), peak = edge(box.height)
        let narrow = (base.scale - peak.scale) * box.width <= 0.5
        let rows = narrow ? 1 : max(1, Int(ceil((base.y - peak.y) / pixel)))
        var start: CGFloat = 0, end: CGFloat = 0
        var bottom = base, top = base
        func paintBand() {
            let step = end - start
            guard step > 0 else { return }
            scoped {
                cg.setShouldAntialias(false)
                let overlap = start == 0 ? 0 : pixel
                cg.clip(to: CGRect(x: 0, y: top.y, width: w, height: bottom.y - top.y + overlap))
                cg.setShouldAntialias(true)
                cg.concatenate(CGAffineTransform(a: (top.scale + bottom.scale) / 2, b: 0,
                                                c: (bottom.x - top.x) / step, d: (bottom.y - top.y) / step,
                                                tx: bottom.x, ty: bottom.y))
                let text = CGRect(x: -box.width / 2, y: start - box.height, width: box.width, height: box.height)
                draw(index, in: text, color: paint)
            }
        }
        for j in 1...rows {
            // Invert the projection at this screen row, not at equal depths.
            let rise = h - base.y + (base.y - peak.y) * CGFloat(j) / CGFloat(rows)
            let height = j == rows ? box.height
                : (rise * (distance + baseZ) - distance * baseY) / (distance * dy - rise * dz)
            let next = j == rows ? peak : edge(height)
            if end > start, (bottom.scale - next.scale) * box.width > 0.5 {
                paintBand()
                start = end
                bottom = top
            }
            end = height
            top = next
        }
        paintBand()
    }

    // MARK: 20 – Blinds

    func blinds() {
        let radius = artBounds.width * 0.54
        let disc = radius <= h * 0.72
        let slats = disc ? CGRect(x: artBounds.midX - radius, y: artBounds.midY - radius,
                                  width: radius * 2, height: radius * 2) : artBounds
        scoped {
            if disc {
                cg.addEllipse(in: slats)
                cg.clip()
            }
            let pitch = slats.height / 9
            for j in 0..<9 {
                let height = pitch * (0.94 - 0.72 * CGFloat(j) / 8)
                fill(CGRect(x: slats.minX, y: slats.minY + CGFloat(j) * pitch, width: slats.width, height: height), t2)
            }
        }
        let space: CGFloat = verticalScript ? 0.02 : 0.27
        let lines = rows(in: bounds, gap: 0.16, space: space, fill: true)
        let frames = streetFrames(lines, gap: 0.16, space: space, cap: h * 0.56 * amp, spread: 0.4)
        for (j, row) in lines.enumerated() {
            let dx = j.isMultiple(of: 2) ? 0 : w - (row.map { frames[$0].maxX }.max() ?? w)
            for i in row {
                let rect = frames[i].offsetBy(dx: dx, dy: 0)
                let em = 100 * rect.height / words[i].height
                let pitch = min(26, max(3, em / 8.5))
                let size = min(1, max(0, (em - 60) / 110))
                let waiting = 0.72 - 0.16 * size
                let solid = i == active ? waiting + (1 - waiting) * phase(0.12)
                                        : waiting + (words[i].past ? 0.08 : 0)
                scoped {
                    if !whole && solid < 0.995 {
                        // Keep the small reading intact above the slatted base.
                        let rail = words[i].reading == nil ? 0 : min(rect.height * 0.42, max(14, em * 0.36))
                        var y = rect.minY + rail
                        cg.beginPath()
                        if rail > 0 { cg.addRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rail)) }
                        while y < rect.maxY {
                            cg.addRect(CGRect(x: rect.minX, y: y, width: rect.width, height: pitch * solid))
                            y += pitch
                        }
                        cg.clip()
                    }
                    draw(i, in: rect, color: i == active && !highContrast ? now : ink)
                }
            }
        }
    }
}
