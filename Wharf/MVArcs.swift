import UIKit

extension MVPrint {
    // The colored bands can be lighter or darker than the original sheet.
    private func arcRGB(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: nil)
        return (r, g, b)
    }

    private func arcMix(_ a: UIColor, _ b: UIColor, _ t: CGFloat) -> UIColor {
        let (r, g, v) = arcRGB(a), (x, y, z) = arcRGB(b)
        return UIColor(red: r + (x - r) * t, green: g + (y - g) * t, blue: v + (z - v) * t, alpha: 1)
    }

    private func arcLight(_ color: UIColor) -> CGFloat {
        let (r, g, b) = arcRGB(color)
        func linear(_ x: CGFloat) -> CGFloat {
            x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.05 + 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    private func arcInk(_ i: Int, on surface: UIColor) -> UIColor {
        let bg = arcLight(surface)
        func contrast(_ c: UIColor) -> CGFloat {
            let fg = arcLight(c)
            return max(bg, fg) / min(bg, fg)
        }
        let full = contrast(dark) > contrast(paper) ? dark : paper
        if highContrast || whole { return full }
        let tone = i == active ? now : color(i)
        let threshold: CGFloat = words[i].past ? 5.6 : 4.5
        if contrast(tone) >= threshold { return tone }
        for t: CGFloat in [0.2, 0.4, 0.6, 0.8] {
            let candidate = arcMix(tone, full, t)
            if contrast(candidate) >= threshold { return candidate }
        }
        return full
    }

    private func arcOut(_ t: CGFloat) -> CGFloat {
        let u = 1 - min(1, max(0, t))
        return 1 - u * u * u
    }

    private func arcDisc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> CGRect {
        CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius)
    }

    // Fixed-size rows in em. Count the complete reading rail and space for the
    // finished mark in each row, even while the line is between words.
    private func arcRows(widths: [CGFloat], heights: [CGFloat], space: CGFloat, gap: CGFloat,
                         height: CGFloat, cap: CGFloat, indent: CGFloat = 0, minimum: Int = 2)
    -> (groups: [[Int]], widths: [CGFloat], heights: [CGFloat], size: CGFloat) {
        var best: ([[Int]], [CGFloat], [CGFloat], CGFloat) = ([], [], [], 0)
        for n in min(words.count, minimum)...min(words.count, 4) {
            let groups = rows(in: bounds, count: n, gap: gap, space: space)
            let lengths = groups.map { row in
                row.reduce(CGFloat(0)) { $0 + widths[$1] } + CGFloat(row.count - 1) * space
            }
            let depths = groups.map { row in row.map { heights[$0] }.max() ?? 1 }
            var size = min(cap, height / (depths.reduce(0, +) + gap * CGFloat(groups.count - 1)))
            for j in groups.indices {
                size = min(size, (w - CGFloat(j) * indent) / lengths[j])
            }
            if size > best.3 * 1.025 { best = (groups, lengths, depths, size) }
        }
        return best
    }

    func stairs() {
        let space: CGFloat = verticalScript ? 0.06 : 0.27
        let rise = h * 0.94, dx = w * (w > 1.2 * h ? 0.13 : 0.10)
        let plan = arcRows(widths: words.map { $0.width / 100 }, heights: words.map { $0.height / 100 + 0.25 },
                           space: space, gap: 0, height: rise, cap: h * 0.4 * (0.85 + 0.15 * amp),
                           indent: dx, minimum: 3)
        let s = plan.size, n = plan.groups.count
        guard s > 0 else { return plain() }
        let room = plan.widths.indices.map { w - dx * CGFloat($0) - s * plan.widths[$0] }.min() ?? 0
        let run = dx + 0.7 * room / CGFloat(max(1, n - 1))
        let spare = (rise - plan.heights.reduce(0, +) * s) / CGFloat(n)
        let pad = min(s * 0.16, run * 0.48)
        let solid = groundRole == .night ? mid : groundRole == .paper ? deep : dark
        var y: CGFloat = 0
        for (j, row) in plan.groups.enumerated() {
            var x = CGFloat(j) * run
            y += plan.heights[j] * s + spare
            let left = j == 0 ? artBounds.minX : x - pad
            let right = j == n - 1 ? artBounds.maxX : x + run - pad
            let lit = row.contains { $0 == active }
            fill(CGRect(x: left, y: y, width: right - left + 0.5, height: h - y), lit ? sig : solid)
            for i in row {
                let width = words[i].width * s / 100, height = words[i].height * s / 100
                let beat = max(0.01, min(0.3, words[i].duration * 1.2))
                let lift: CGFloat = 0.06 + 0.14 * sin(.pi * min(1, elapsed / beat))
                let bottom = y - s * (0.03 + (i == active ? lift : 0))
                let box = CGRect(x: x, y: bottom - height, width: width, height: height)
                draw(i, in: box, color: i == active && !highContrast ? now : color(i))
                x += width + space * s
            }
        }
    }

    func hill() {
        let wide = w > 1.2 * h
        let inner = w * (wide ? 0.86 : 0.71)
        let cx = w * 0.5, cy = h * (wide ? 0.87 : 0.78) + inner
        let space: CGFloat = verticalScript ? 0.1 : 0.3
        // Give each glyph its own angular sector at the *inside* edge of the
        // ring. The outer corners, including ruby and lift, set the next radius.
        let letters: [[CGFloat]] = words.map { word in
            if !verticalScript { return word.contourAdvances.map { $0 / 100 } }
            let count = word.contourCount
            return Array(repeating: word.width / (100 * CGFloat(count)), count: count)
        }
        func ring(_ row: [Int], _ radius: CGFloat, _ s: CGFloat) -> (angle: CGFloat, outside: CGFloat) {
            var angle = CGFloat(row.count - 1) * space * s / radius
            var outside = radius + 1.27 * s
            for i in row {
                let top = radius + s * (words[i].height * 0.0109 + 0.11)
                for width in letters[i] {
                    let half = width * s * 0.545
                    angle += 2 * atan(half / radius)
                    outside = max(outside, hypot(top, half) + s * 0.055)
                }
            }
            return (angle, outside)
        }
        let base = inner + 0.01 * h
        var rings = [[Int]](), s: CGFloat = 0
        for n in 1...min(words.count, wide ? 3 : 5) {
            let candidate = rows(in: bounds, count: n, gap: 0.27, space: space)
            var low: CGFloat = 0, high = h * 0.5 * (0.82 + 0.18 * amp)
            for _ in 0..<13 {
                let trial = (low + high) / 2
                var r = base, fits = true
                for row in candidate.reversed() {
                    let span = ring(row, r, trial)
                    if span.angle > 1.72 || span.outside * sin(span.angle / 2) > cx || span.outside > cy {
                        fits = false
                        break
                    }
                    r = span.outside
                }
                if fits { low = trial } else { high = trial }
            }
            if low > s * 1.04 { s = low; rings = candidate }
        }
        guard s > 0 else { return plain() }
        for k in (0...5).reversed() {
            let radius = inner + CGFloat(k) * 1.27 * s
            let tone = k == 0 ? sig : k.isMultiple(of: 2) ? ground : t1
            oval(arcDisc(cx, cy, radius), tone)
            if let edge {
                let dx = edge.x - cx, dy = sqrt(radius * radius - dx * dx)
                edge.add(tone, top: cy - dy, slope: dx / dy)
            }
        }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: bounds)
        var r = base
        for row in rings.reversed() {
            let span = ring(row, r, s)
            var theta = -span.angle / 2
            for i in row {
                let height = words[i].height * s / 100
                let tone = arcInk(i, on: t1)
                let scale: CGFloat = i == active ? 1.09 : 1
                // Reserve the swell around the whole word, not as extra
                // tracking between every pair of waiting Latin letters.
                let halfEm = s * (verticalScript ? 1.09 : scale) / 2
                var inset: CGFloat = 0
                if !verticalScript && i != active {
                    for width in letters[i] {
                        inset += atan(width * s * 0.545 / r) - atan(width * halfEm / r)
                    }
                }
                theta += inset
                for (k, width) in letters[i].enumerated() {
                    let half = atan(width * halfEm / r)
                    let a = theta + half
                    let delay = min(0.08, CGFloat(k) * 0.03)
                    let time = max(0, min(1, (elapsed + 0.02 - delay) / 0.14))
                    let lift = i == active ? 0.11 * s * arcOut(time) : 0
                    let radius = r + height * 0.545 + lift
                    let x = cx + radius * sin(a), y = cy - radius * cos(a)
                    let box = CGRect(x: x - width * s * scale / 2, y: y - height * scale / 2,
                                     width: width * s * scale, height: height * scale)
                    if !verticalScript && words[i].reading == nil {
                        drawLetter(i, glyph: k, in: box, em: s * scale, color: tone, radians: a)
                    } else {
                        draw(i, in: box, color: tone, angle: a * 180 / .pi,
                             glyph: words[i].reading == nil ? k : nil)
                    }
                    theta += 2 * half
                }
                theta += inset + space * s / r
            }
            r = span.outside
        }
    }

    func spotlight() {
        let area = bounds.insetBy(dx: w * 0.04, dy: h * 0.06)
        let safe = bounds.insetBy(dx: min(6, w * 0.1), dy: min(6, h * 0.1))
        let spacing: CGFloat = verticalScript ? 0.3 : 0.34
        // Measure every possible pool at the same 100 pt as the word (including ruby).
        // The glide interpolates both center and radius, so fitting its ends fits the path.
        let radii: [CGFloat] = words.map {
            hypot($0.width, $0.height) / 2 + ($0.reading == nil ? 8 : 16)
        }
        var boxes = [CGRect](repeating: .zero, count: words.count)
        var scale: CGFloat = 0
        for count in 1...min(4, words.count) {
            let lines = rows(in: area, count: count, gap: 0.5, space: spacing)
            let trial = fit(lines, in: area, gap: 0.5, space: spacing)
            let base = trial[0].height / words[0].height
            var envelope = CGRect.null
            for i in words.indices {
                let b = trial[i]
                envelope = envelope.union(whole ? b : arcDisc(b.midX, b.midY, radii[i] * base))
            }
            // Rows stay centered even when a short word needs more room on one side.
            let reach = max(area.midX - envelope.minX, envelope.maxX - area.midX)
            let fitScale = min(1, safe.width / (2 * reach), safe.height / envelope.height)
            let candidate = min(0.30 * short * amp / 100, base * fitScale)
            guard candidate > scale else { continue }
            scale = candidate
            let ratio = scale / base
            let spread = max(0, safe.height - envelope.height * ratio) * 0.25
            for (j, row) in lines.enumerated() {
                let extra = lines.count == 1 ? 0 : spread * (CGFloat(j) / CGFloat(lines.count - 1) - 0.5)
                for i in row {
                    let b = trial[i]
                    boxes[i] = CGRect(x: safe.midX + (b.minX - area.midX) * ratio,
                                      y: safe.midY + (b.minY - envelope.midY) * ratio + extra,
                                      width: b.width * ratio, height: b.height * ratio)
                }
            }
        }
        func disc(_ i: Int) -> (x: CGFloat, y: CGFloat, r: CGFloat) {
            let b = boxes[i]
            return (b.midX, b.midY, radii[i] * scale)
        }
        var lamp = CGRect.null
        if whole {
            let b = boxes.reduce(CGRect.null) { $0.union($1) }
            let rx = min(safe.width / 2, b.width * 0.65), ry = min(safe.height / 2, b.height * 0.8)
            lamp = CGRect(x: b.midX - rx, y: b.midY - ry, width: rx * 2, height: ry * 2)
        } else if let i = active {
            let a = disc(i)
            let p = i > 0 && words[i - 1].past ? disc(i - 1) : (x: a.x, y: a.y, r: CGFloat(0))
            let t = arcOut((elapsed + 0.04) / 0.17)
            lamp = arcDisc(p.x + (a.x - p.x) * t, p.y + (a.y - p.y) * t, p.r + (a.r - p.r) * t)
        }
        let reverse = arcLight(ground) > arcLight(ink)
        if !lamp.isNull {
            let x = lamp.midX, y = lamp.midY, r = lamp.height * 0.5
            let sx = w * (x < w * 0.5 ? 0.92 : 0.08), sy = -min(60, h * 0.14)
            let d = hypot(x - sx, y - sy), nx = (sy - y) / d, ny = (x - sx) / d
            let tip = min(6, short * 0.015)
            polygon([CGPoint(x: sx - nx * tip, y: sy - ny * tip), CGPoint(x: sx + nx * tip, y: sy + ny * tip),
                     CGPoint(x: x + nx * r, y: y + ny * r), CGPoint(x: x - nx * r, y: y - ny * r)], t1)
        }
        for i in words.indices { draw(i, in: boxes[i], color: color(i)) }
        // Repaint the paper and all intersecting ink inside the very same path.
        if !lamp.isNull {
            scoped {
                cg.addEllipse(in: lamp)
                cg.clip()
                fill(bounds, reverse ? dark : paper)
                for i in words.indices where boxes[i].intersects(lamp) {
                    draw(i, in: boxes[i], color: reverse ? ground : dark)
                }
            }
        }
    }

    func tide() {
        let amplitude: CGFloat = verticalScript ? 0.15 : 0.10
        let space: CGFloat = verticalScript ? 0.14 : 0.24
        // Keep annotated words and Latin intact; unannotated kana can ride individually.
        // Reserve the rotated ink envelope, including the 8% swell and a lane
        // between waves for the ball to travel over the reading rails.
        let counts = words.map { verticalScript ? $0.contourCount : 1 }
        let tilt = words.indices.map { i -> CGFloat in
            let width = words[i].width / (100 * CGFloat(counts[i]))
            return min(verticalScript ? 0.19 : 0.11, 0.21 / max(0.01, width))
        }
        let widths = words.indices.map { i -> CGFloat in
            let pad = words[i].height * tilt[i] * CGFloat(counts[i])
            return 1.08 * (words[i].width + pad) / 100
        }
        let depths = words.indices.map { i -> CGFloat in
            let pad = words[i].width * tilt[i] / CGFloat(counts[i])
            return 1.08 * (words[i].height + pad) / 100
        }
        let lane = 0.30 + 2 * amplitude
        let plan = arcRows(widths: widths, heights: depths.map { $0 + lane }, space: space,
                           gap: 0, height: h, cap: short * 0.32 * amp)
        let s = plan.size, n = plan.groups.count
        guard s > 0 else { return plain() }
        let free = max(0, h - plan.heights.reduce(0, +) * s)
        let spread = n > 1 ? free * 0.5 / CGFloat(n - 1) : 0
        var y = n > 1 ? free * 0.25 : free * 0.5
        let align: [CGFloat] = [0.2, 0.8, 0.4]
        let colors: [UIColor] = switch groundRole {
        case .mid: [ground, deep, dark, hot, paper]
        case .deep: [ground, mid, dark, hot, paper]
        case .paper: [ground, arcMix(ground, hot, 0.42), hot, deep, dark]
        case .hot: [ground, arcMix(hot, paper, 0.30), paper, deep, dark]
        default: [ground, deep, mid, hot, paper]
        }
        let frequency = 2 * CGFloat.pi / max(w * 0.62, 4 * s)
        let radius = 0.115 * s
        let solo = edge?.x == w && artBounds.maxX > w
        for (j, row) in plan.groups.enumerated() {
            let bottom = y + plan.heights[j] * s
            let baseline = bottom - amplitude * s
            let shift = CGFloat(j) * 2.1 + CGFloat(lineIndex % 31) * 1.31
            func wave(_ x: CGFloat) -> CGFloat {
                baseline + amplitude * s * sin(x * frequency + shift)
            }
            func slope(_ x: CGFloat) -> CGFloat {
                amplitude * s * frequency * cos(x * frequency + shift)
            }
            if let edge { edge.add(colors[j + 1], top: wave(edge.x), slope: slope(edge.x)) }
            let samples = max(40, min(256, Int(artBounds.width / 3)))
            var path = [CGPoint(x: artBounds.minX, y: h)]
            for k in 0...samples {
                let x = artBounds.minX + CGFloat(k) * artBounds.width / CGFloat(samples)
                path.append(CGPoint(x: x, y: wave(x)))
            }
            path.append(CGPoint(x: artBounds.maxX, y: h))
            polygon(path, colors[j + 1])
            // Even when a single wave spans both pages, all ink and the
            // bouncing mark stay inside the original word rectangle.
            if solo { cg.saveGState(); cg.clip(to: bounds) }
            defer { if solo { cg.restoreGState() } }
            var x = (w - plan.widths[j] * s) * align[j % align.count]
            var previous: CGPoint?
            for i in row {
                let minimum = i == active ? (words[i].reading == nil ? 3.4 : 4.5) : words[i].past ? 5.6 : 4.5
                let tone = legible(i == active ? hot : arcInk(i, on: colors[j]), on: colors[j], minimum: minimum)
                let count = CGFloat(counts[i]), pitch = widths[i] * s / count
                let scale = i == active ? 1 + 0.08 * arcOut((elapsed + 0.02) / 0.15) : 1
                let width = words[i].width * s * scale / (100 * count)
                let height = words[i].height * s * scale / 100
                var top = bottom
                for k in 0..<counts[i] {
                    let cx = x + (CGFloat(k) + 0.5) * pitch
                    let angle = atan(slope(cx)) * (verticalScript ? 0.8 : 0.7)
                    let turn = min(tilt[i], max(-tilt[i], angle))
                    let cy = wave(cx) - s * (0.05 + depths[i] / 2)
                    let box = CGRect(x: cx - width / 2, y: cy - height / 2, width: width, height: height)
                    draw(i, in: box, color: tone, angle: turn * 180 / .pi, glyph: counts[i] > 1 ? k : nil)
                    top = min(top, cy - (height * cos(turn) + width * abs(sin(turn))) / 2)
                }
                let center = min(w - radius, max(radius, x + pitch * count / 2))
                let rest = CGPoint(x: center, y: top - radius - 0.01 * s)
                if i == active {
                    let from = previous ?? CGPoint(x: center, y: rest.y - 5 * radius)
                    let t = min(1, (elapsed + 0.05) / 0.2)
                    let ease = t * t * (3 - 2 * t)
                    let bx = from.x + (center - from.x) * ease
                    let by = from.y + (rest.y - from.y) * t - sin(.pi * t) * radius * 1.6
                    let limit = y + radius
                    let safeY = abs(bx - center) + radius <= pitch * count / 2 ? min(rest.y, by) : limit
                    oval(arcDisc(bx, max(limit, safeY), radius), tone)
                }
                previous = words[i].past ? rest : nil
                x += pitch * count + space * s
            }
            y = bottom + spread
        }
    }

    func beads() {
        let n = words.count
        guard n <= 96 else { return plain() }
        let durations = words.map { min(1.2, max(0.12, $0.duration)) }
        let longest = durations.max() ?? 1
        let fat = durations.map { 0.62 + 0.55 * sqrt($0 / longest) }
        let diameters = words.indices.map { i in
            hypot(words[i].width, words[i].height) * fat[i] * 1.22 / 100
        }
        // For a given size, a row costs the diameter of its largest disc. Find
        // the least-height ordered partition, rather than enumerating 2^n cuts.
        let gap: CGFloat = 0.12
        var groups = [Range<Int>]()
        var low: CGFloat = 0, high = short / max(0.001, diameters.max() ?? 1)
        for _ in 0..<15 {
            let k = (low + high) / 2
            var heights = [CGFloat](repeating: .infinity, count: n + 1)
            var cuts = [Int](repeating: 0, count: n + 1)
            heights[0] = 0
            for end in 1...n where !words.joinsLeft(at: end) {
                var length: CGFloat = -gap, depth: CGFloat = 0
                for start in stride(from: end - 1, through: 0, by: -1) {
                    length += diameters[start] + gap
                    if length * k > w * 0.985 { break }
                    depth = max(depth, diameters[start])
                    if heights[start] + depth < heights[end] {
                        cuts[end] = start
                        heights[end] = heights[start] + depth
                    }
                }
            }
            if heights[n] * k <= h {
                low = k
                groups.removeAll(keepingCapacity: true)
                var end = n
                while end > 0 {
                    groups.append(cuts[end]..<end)
                    end = cuts[end]
                }
            } else { high = k }
        }
        guard low > 0 else { return plain() }
        let k = low * (0.9 + 0.1 * amp)
        groups.reverse()
        let depths = groups.map { (diameters[$0].max() ?? 0) * k }
        let single = groups.count == 1
        var y = single ? 0 : (h - depths.reduce(0, +)) * 0.5
        var centers = [CGPoint](repeating: .zero, count: n)
        for (j, row) in groups.enumerated() {
            let count = CGFloat(row.count - 1)
            let free = w - (diameters[row].reduce(0, +) + gap * count) * k
            let extra = count == 0 ? 0 : min(free / count, k * 0.5)
            var x = (free - extra * count) * (single ? 0.5 : j.isMultiple(of: 2) ? 0.25 : 0.75)
            let height = single ? h : depths[j]
            for (p, i) in row.enumerated() {
                let d = diameters[i] * k
                let swing = (height - d) * (single ? 0.4 : 0.475)
                let cy = y + height / 2 + (p.isMultiple(of: 2) ? -swing : swing)
                centers[i] = CGPoint(x: x + d / 2, y: cy)
                x += d + gap * k + extra
            }
            y += height
        }
        let light = arcLight(ground) > arcLight(ink)
        let waiting = light ? arcMix(ground, sig, 0.34) : t2
        let finished: UIColor = switch groundRole {
        case .paper: deep
        case .hot: paper
        case .mid: dark
        default: mid
        }
        let pop = arcOut((elapsed + 0.03) / 0.14) + 0.5 * sin(.pi * min(1, elapsed / 0.24))
        for i in words.indices {
            let center = centers[i], live = active == i
            let scale = live ? 1 + 0.07 * pop : 1
            let surface = live ? sig : words[i].past ? finished : waiting
            // Reserve the full pop (7% plus the half-hop overshoot), so a
            // long cue can't cover the next short word or clip at the edge.
            let radius = diameters[i] * k * scale / (2 * 1.105)
            oval(arcDisc(center.x, center.y, radius), surface)
            let width = words[i].width * k * fat[i] * scale / 100
            let height = words[i].height * k * fat[i] * scale / 100
            let box = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
            let tone = live ? onSig : legible(arcInk(i, on: surface), on: surface, minimum: words[i].past ? 5.6 : 4.5)
            draw(i, in: box, color: tone)
        }
    }
}
