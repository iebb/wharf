import UIKit

extension MVPrint {
    // MARK: Trail

    func trail() {
        let area = bounds.insetBy(dx: w * 0.04, dy: h * 0.05)
        let space: CGFloat = verticalScript ? 0.06 : 0.27
        let groups = rows(in: area, gap: 0.3, space: space, fill: true)
        let frames = bandFrames(groups, area, gap: 0.3, space: space, cap: h * 0.62 * amp,
                                alignment: [0, 1], spread: 0.7, independent: true)
        let strips = groups.map { bandUnion($0, frames) }
        var top: CGFloat = 0
        for (j, row) in groups.enumerated() {
            let bottom = j + 1 < strips.count ? (strips[j].maxY + strips[j + 1].minY) / 2 : h
            var left: CGFloat = 0
            for (k, i) in row.enumerated() {
                let box = frames[i]
                let right = k + 1 < row.count ? (box.maxX + frames[row[k + 1]].minX) / 2 : w
                var piece = toSides(CGRect(x: left, y: top, width: right - left, height: bottom - top))
                if words[i].past || whole {
                    fill(piece.insetBy(dx: -0.25, dy: -0.25), t2)
                    draw(i, in: box, color: legible(color(i), on: t2, minimum: 5.6))
                } else {
                    draw(i, in: box, color: color(i))
                    if i == active {
                        piece.size.width *= bandPhase(0.15)
                        scoped {
                            cg.clip(to: piece)
                            fill(piece, sig)
                            draw(i, in: box, color: onSig)
                        }
                    }
                }
                left = right
            }
            top = bottom
        }
    }

    // MARK: Mosaic

    func mosaic() {
        let groups = bandTileRows()
        let weights = groups.indices.map { 1 + (seed($0) - 0.5) * 0.22 }
        let unit = h / weights.reduce(0, +)
        let colors: [UIColor] = switch groundRole {
        case .hot: [hot, bandMix(hot, paper, 0.42), bandMix(hot, paper, 0.2)]
        case .paper: [ground, bandMix(ground, hot, 0.3), bandMix(ground, dark, 0.1)]
        default: [dark, deep, mid]
        }
        var boxes = [CGRect](repeating: .zero, count: words.count)
        var inks = [UIColor](repeating: ink, count: words.count)
        var highlight = CGRect.zero
        var x: CGFloat = 0, y: CGFloat = 0, number = lineIndex
        for (j, row) in groups.enumerated() {
            let height = weights[j] * unit
            let need = row.reduce(CGFloat.zero) { $0 + words[$1].width / 100 + 0.5 }
            let ruby = row.contains { words[$0].reading != nil }
            let tallest = row.reduce(CGFloat.zero) { max($0, words[$1].height / 100) }
            let s = min(w / need, height * (ruby ? 0.58 : 0.76), height / (tallest + 0.29)) * (0.94 + 0.06 * amp)
            let extra = max(0, w - need * s)
            let spare = extra > height * 0.5 && row.count < 3 ? min(extra * 0.8, height * 1.1) : 0
            let add = (extra - spare) / CGFloat(row.count)
            x = 0
            func tile(_ width: CGFloat) -> (CGRect, UIColor) {
                let rect = toSides(CGRect(x: x, y: y, width: width, height: height))
                let tone = colors[number % colors.count]
                fill(rect.insetBy(dx: -0.25, dy: -0.25), tone)
                x += width
                number += 1
                return (rect, tone)
            }
            func shape() {
                let (rect, tone) = tile(spare)
                let size = min(rect.width, height)
                let paint = bandMix(tone, groundRole == .paper ? hot : ink, 0.84)
                let l = rect.midX - size / 2, r = l + size, b = rect.maxY
                switch j % 3 {
                case 0:
                    let square = CGRect(x: l, y: b - size, width: size, height: size)
                    bandQuarter(x: l, y: b, radius: size, rect: square, color: paint)
                case 1:
                    let radius = size * 0.36
                    oval(CGRect(x: rect.midX - radius, y: rect.midY - radius,
                                width: 2 * radius, height: 2 * radius), paint)
                default:
                    polygon([CGPoint(x: l, y: b), CGPoint(x: r, y: b - size), CGPoint(x: r, y: b)], paint)
                }
            }
            if spare > 0 && !j.isMultiple(of: 2) { shape() }
            for (k, i) in row.enumerated() {
                let width = words[i].width * s / 100, letterH = words[i].height * s / 100
                // The corner, tile and live bleed share the art edge; the word stays on its original rail.
                let wordX = x + 0.25 * s
                let (rect, tone) = tile(width + 0.5 * s + add)
                var surface = tone
                if k % 2 == j % 2 {
                    surface = bandMix(tone, ink, 0.1)
                    bandQuarter(x: rect.maxX, y: y, radius: min(rect.width, height) * 0.8, rect: rect, color: surface)
                }
                boxes[i] = CGRect(x: wordX, y: rect.midY - letterH / 2, width: width, height: letterH)
                inks[i] = bandInk(i, on: surface)
                if i == active { highlight = rect }
            }
            if spare > 0 && j.isMultiple(of: 2) { shape() }
            y += height
        }
        if let active {
            // A tall reading on the next row can leave less room than the nominal 9pt bleed.
            var bleed = 9 * bandPhase(0.14)
            for i in words.indices where i != active {
                let dx = max(highlight.minX - boxes[i].maxX, boxes[i].minX - highlight.maxX)
                let dy = max(highlight.minY - boxes[i].maxY, boxes[i].minY - highlight.maxY)
                bleed = min(bleed, max(0, max(dx, dy) - 0.5))
            }
            fill(highlight.insetBy(dx: -bleed, dy: -bleed), sig)
            inks[active] = onSig
        }
        for i in words.indices { draw(i, in: boxes[i], color: inks[i]) }
    }

    private func bandQuarter(x: CGFloat, y: CGFloat, radius: CGFloat, rect: CGRect, color: UIColor) {
        scoped {
            cg.clip(to: rect)
            oval(CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius), color)
        }
    }

    // Keep the smallest tile readable, then prefer arrangements with more large tiles.
    private func bandTileRows() -> [[Int]] {
        var best = [Array(words.indices)], score: CGFloat = -1
        func consider(_ candidate: [[Int]]) {
            let height = h / CGFloat(candidate.count)
            var minimum = CGFloat.greatestFiniteMagnitude, total: CGFloat = 0
            for row in candidate {
                let need = row.reduce(CGFloat.zero) { $0 + words[$1].width / 100 + 0.5 }
                let ruby = row.contains { words[$0].reading != nil }
                let size = min(w / need, height * (ruby ? 0.58 : 0.74) / 0.92)
                minimum = min(minimum, size)
                total += size
            }
            let value = minimum * (candidate.count > 1 ? 2.3 : 2) + total / CGFloat(candidate.count)
            if value > score { best = candidate; score = value }
        }
        let edges = words.breakEdges
        let count = edges.count - 1
        guard count > 0 else { return [] }
        if count <= 7 {
            for breaks in 0..<(1 << (count - 1)) where breaks.nonzeroBitCount < 5 {
                var candidate = [[Int]](), first = 0
                for i in 0..<count where i == count - 1 || breaks & (1 << i) != 0 {
                    candidate.append(Array(first..<edges[i + 1]))
                    first = edges[i + 1]
                }
                consider(candidate)
            }
        } else {
            for count in 1...5 { consider(rows(in: bounds, count: count, space: 0.5)) }
        }
        return best
    }

    // MARK: Tape

    func tape() {
        let area = bounds.insetBy(dx: w * 0.04, dy: h * (w > h * 1.2 ? 0.10 : 0.15))
        let space: CGFloat = verticalScript ? 0.18 : 0.34
        var groups = rows(in: area, maxRows: 4, gap: 0.9, space: space)
        if groups.count == 1 && words.count > 1 { groups = rows(in: area, count: 2, gap: 0.9, space: space) }
        let boxes = bandFrames(groups, area, gap: 0.9, space: space, cap: short * 0.34 * amp,
                               alignment: [0.1, 0.9, 0.3], spread: 0.55)
        let s = bandSize(0, boxes[0])
        let colors: [UIColor] = switch groundRole {
        case .hot: [dark, paper, deep]
        case .paper: [dark, hot, deep]
        case .deep: [paper, hot, mid]
        default: [paper, hot, deep]
        }
        let tones = groups.indices.map { colors[(lineIndex + $0) % colors.count] }
        let strips = groups.map { bandUnion($0, boxes) }
        var angles = [CGFloat]()
        for (j, strip) in strips.enumerated() {
            let above = j == 0 ? strip.minY * 2 : strip.minY - strips[j - 1].maxY
            let below = j + 1 == strips.count ? (h - strip.maxY) * 2 : strips[j + 1].minY - strip.maxY
            let clearance = min(above, below) - 0.28 * s
            let limit = atan(max(0, clearance) / w)
            let tilt = min((6.5 - CGFloat(j)) * .pi / 180, .pi / 60 + atan(s * 0.5 / w), limit)
            angles.append((lineIndex + j).isMultiple(of: 2) ? -tilt : tilt)
            scoped {
                bandTurn(x: w / 2, y: strip.midY, radians: angles[j])
                fill(CGRect(x: artBounds.minX - short, y: strip.minY - 0.22 * s, width: artBounds.width + 2 * short,
                            height: strip.height + 0.44 * s), tones[j])
            }
        }
        for (j, row) in groups.enumerated() {
            let strip = strips[j], tone = tones[j]
            scoped {
                bandTurn(x: w / 2, y: strip.midY, radians: angles[j])
                for (k, i) in row.enumerated() {
                    if i == active {
                        let left = k == 0 ? artBounds.minX - short : boxes[row[k - 1]].maxX + space * s * 0.1
                        let right = k == row.count - 1 ? artBounds.maxX + short : boxes[row[k + 1]].minX - space * s * 0.1
                        let patch = CGRect(x: boxes[i].minX, y: strip.minY, width: boxes[i].width, height: strip.height)
                        scoped {
                            cg.clip(to: CGRect(x: left, y: strip.minY - 0.26 * s, width: right - left,
                                               height: strip.height + 0.52 * s))
                            bandPatch(patch, s, angle: angles[j], paint: bandInk(i, on: tone))
                        }
                        draw(i, in: boxes[i], color: tone)
                    } else {
                        draw(i, in: boxes[i], color: bandInk(i, on: tone))
                    }
                }
            }
        }
    }

    private func bandPatch(_ box: CGRect, _ size: CGFloat, angle: CGFloat, paint: UIColor) {
        cg.translateBy(x: box.midX, y: box.midY)
        let scale = 1.16 - 0.16 * phase(0.13)
        cg.scaleBy(x: scale, y: scale)
        let turn = min(2.5 * .pi / 180, atan(size * 0.26 / max(box.width, box.height)))
        cg.rotate(by: angle < 0 ? turn : -turn)
        let width = box.width + size * 0.3, height = box.height + size * 0.3
        var corners = [CGPoint]()
        for side: CGFloat in [1, -1] {
            for i in 0...7 {
                let edge = width / 2 + (i.isMultiple(of: 2) ? 0 : 0.06 * size)
                corners.append(CGPoint(x: side * edge, y: side * (CGFloat(i) / 7 - 0.5) * height))
            }
        }
        polygon(corners, paint)
    }

    // MARK: Paper

    func paperCuts() {
        let area = bounds.insetBy(dx: w * 0.085, dy: h * 0.1)
        let space: CGFloat = verticalScript ? 0.58 : 0.62
        let gap: CGFloat = 0.66
        let groups = rows(in: area, gap: gap, space: space)
        let boxes = bandFrames(groups, area, gap: gap, space: space, cap: short * 0.36 * amp,
                               alignment: [0.35, 0.7, 0.45], spread: 0.3)
        let s = bandSize(0, boxes[0])
        // On an accent ground use three dark stocks; only the live cut is light.
        let litStock = groundRole == .hot ? paper : hot
        let litInk = groundRole == .hot ? dark : onSig
        let mark = bandSwatch(litStock)
        let useLight = mark.contrast(with: bandSwatch(paper)) > mark.contrast(with: bandSwatch(dark))
        let stock = useLight ? paper : dark
        let slips: [UIColor] = switch groundRole {
        case .hot: [dark, mid, deep]
        case .paper: [deep, mid, dark]
        default: [paper, groundRole == .night ? mid : dark, bandMix(paper, ground, 0.2)]
        }
        let tones = slips.map { mark.contrast(with: bandSwatch($0)) >= 1.9 ? $0 : stock }
        let span = min(artBounds.width, h)
        bandBlob(artBounds.maxX - span * 0.1, span * 0.3, span * 0.44, 1, t2)
        bandBlob(artBounds.minX + span * 0.02, h - span * 0.06, span * 0.4, 4, t1)
        var order = words.indices.filter { $0 != active }
        if let active { order.append(active) }
        // Reserve the greater of the tilted and enlarged footprints before playback.
        // Each slip can borrow 45% of each gutter, leaving ground even at full size.
        let px = 0.13 * s, py = 0.14 * s, jitter = 0.05 * s
        var turns = [CGFloat](), fitScale: CGFloat = 1
        for (i, box) in boxes.enumerated() {
            let cutW = box.width + 2 * (px + jitter), cutH = box.height + 2 * (py + jitter)
            let tilt = min((2 + seed(i) * 3.4) * .pi / 180, atan(0.22 * s / cutW))
            turns.append(i.isMultiple(of: 2) ? -tilt : tilt)
            let roomW = min(box.width + 0.9 * space * s, 2 * min(box.midX, w - box.midX))
            let roomH = min(box.height + 0.9 * gap * s, 2 * min(box.midY, h - box.midY))
            let widest = max(1.1 * cutW, cutW + 1.1 * tilt * cutH)
            let tallest = max(1.1 * cutH, cutH + 1.1 * tilt * cutW)
            fitScale = min(fitScale, roomW / widest, roomH / tallest)
        }
        for i in order {
            let box = boxes[i], lit = i == active
            let amount = lit ? bandPhase(0.15) : 0
            let scale = fitScale * (1 + 0.1 * amount)
            let tone = lit ? litStock : tones[(lineIndex + i) % tones.count]
            scoped {
                cg.translateBy(x: box.midX, y: box.midY)
                cg.rotate(by: turns[i] * (1 - amount))
                cg.scaleBy(x: scale, y: scale)
                cg.translateBy(x: -box.midX, y: -box.midY)
                bandCutout(i, box, px: px, py: py, jitter: jitter, tone: tone)
                draw(i, in: box, color: lit ? litInk : bandInk(i, on: tone))
            }
        }
    }

    private func bandCutout(_ index: Int, _ box: CGRect, px: CGFloat, py: CGFloat, jitter limit: CGFloat, tone: UIColor) {
        func jitter(_ k: Int) -> CGFloat { (seed(index * 11 + k) * 2 - 1) * limit }
        let l = box.minX, r = box.maxX, a = box.minY, b = box.maxY
        let points = [
            CGPoint(x: l - px + jitter(1), y: a - py + jitter(2)),
            CGPoint(x: l + box.width * 0.45, y: a - py * 0.9 + jitter(3) * 0.6),
            CGPoint(x: r + px + jitter(4), y: a - py + jitter(5)),
            CGPoint(x: r + px * 0.9 + jitter(6), y: a + box.height * 0.55),
            CGPoint(x: r + px + jitter(7), y: b + py + jitter(8)),
            CGPoint(x: box.midX, y: b + py * 0.85 + jitter(9) * 0.6),
            CGPoint(x: l - px + jitter(10), y: b + py + jitter(11)),
            CGPoint(x: l - px * 0.85 + jitter(12), y: a + box.height * 0.45)
        ]
        polygon(points, tone)
    }

    private func bandBlob(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ key: Int, _ tone: UIColor) {
        var nodes = [CGPoint]()
        for i in 0..<7 {
            let a = CGFloat(i) * 2 * .pi / 7 + CGFloat(key)
            let radius = r * (0.72 + seed(key * 9 + i) * 0.5)
            nodes.append(CGPoint(x: x + radius * cos(a), y: y + radius * sin(a)))
        }
        let path = CGMutablePath()
        path.move(to: bandBetween(nodes[6], nodes[0], 0.5))
        for i in nodes.indices {
            path.addQuadCurve(to: bandBetween(nodes[i], nodes[(i + 1) % 7], 0.5), control: nodes[i])
        }
        path.closeSubpath()
        scoped {
            cg.addPath(path)
            cg.setFillColor(tone.cgColor)
            cg.fillPath()
        }
    }

    // MARK: Panels

    func panels() {
        // Derive contiguous phrases from the measured words (no phrase metadata on a print word).
        let count = min(6, max(3, (words.count + 2) / 3 + 1), words.count)
        let units = rows(in: bounds, count: count)
        guard !units.isEmpty else { return }
        let gutter = short * 0.028
        let area = artBounds.inset(by: UIEdgeInsets(top: gutter * 0.4, left: 7, bottom: gutter * 0.4, right: 9))
        let tones = [deep, mid, dark]
        func split(_ box: [CGPoint], _ range: Range<Int>, _ stacked: Bool, _ depth: Int) {
            let p = box[0], q = box[1], s = box[2], t = box[3]
            if range.count == 1 {
                let j = range.lowerBound, phrase = units[j]
                let lit = active.map { phrase.contains($0) } ?? false
                let tone = lit ? sig : tones[(lineIndex + j) % tones.count]
                polygon(box, tone)
                let left = max(p.x, t.x), right = min(q.x, s.x)
                let top = max(p.y, q.y), bottom = min(s.y, t.y)
                let inside = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                let wordArea = inside.intersection(bounds)
                if !wordArea.isEmpty { bandPanelWords(phrase, wordArea, tone) }
                return
            }
            let cut = range.lowerBound + (depth.isMultiple(of: 2) ? range.count / 2 : 1)
            let a = range.lowerBound..<cut, b = cut..<range.upperBound
            func cost(_ part: Range<Int>) -> CGFloat {
                var sum = 0.9 * CGFloat(part.count)
                for j in part {
                    for i in units[j] { sum += verticalScript ? CGFloat(words[i].glyphs) : words[i].width / 100 }
                }
                return sum
            }
            let share = cost(a) / cost(range)
            let ratio = min(0.68, max(0.3, stacked ? sqrt(share * 0.5) * 0.5 + share * 0.5 + 0.08 : share))
            let length = stacked ? min(t.y - p.y, s.y - q.y) : min(q.x - p.x, s.x - t.x)
            let lean = min(0.09, short * 0.055 / length) * (depth.isMultiple(of: 2) ? -1 : 1)
            let gap = min(0.05, gutter / (2 * length))
            func near(_ d: CGFloat) -> CGPoint { bandBetween(p, stacked ? t : q, ratio + lean + d) }
            func far(_ d: CGFloat) -> CGPoint { bandBetween(stacked ? q : t, s, ratio - lean + d) }
            if stacked {
                split([p, q, far(-gap), near(-gap)], a, false, depth + 1)
                split([near(gap), far(gap), s, t], b, false, depth + 1)
            } else {
                split([p, near(-gap), far(-gap), t], a, true, depth + 1)
                split([near(gap), q, s, far(gap)], b, true, depth + 1)
            }
        }
        split([CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.minY),
               CGPoint(x: area.maxX, y: area.maxY), CGPoint(x: area.minX, y: area.maxY)],
              units.indices, !(w > h * 1.2 && units.count < 3), 0)
    }

    private func bandPanelWords(_ phrase: [Int], _ area: CGRect, _ tone: UIColor) {
        let gap: CGFloat = verticalScript ? 0.02 : 0.24
        let inset = min(area.width, area.height) * 0.075
        let box = area.insetBy(dx: inset, dy: inset)
        let angle: CGFloat = -.pi / 60
        let rotation = min(area.width / (box.width + box.height * abs(angle)),
                           area.height / (box.height + box.width * abs(angle)), 1)
        // Fit each word including the reading at its largest size before choosing breaks.
        let growth: CGFloat = phrase.count > 1 ? 0.15 : 0.07
        let reserved = (1 + growth) / 100
        var low: CGFloat = 0, high = short * 0.5
        var lines = [phrase]
        func width(_ i: Int) -> CGFloat { words[i].width * reserved }
        func height(_ row: [Int]) -> CGFloat { row.reduce(CGFloat.zero) { max($0, words[$1].height * reserved) } }
        // Wrap joined runs together, but retain the individual word slots and cues.
        var runs = [[Int]]()
        for i in phrase {
            if runs.isEmpty || !words.joinsLeft(at: i) { runs.append([]) }
            runs[runs.count - 1].append(i)
        }
        let lengths = runs.map { run in
            run.reduce(CGFloat.zero) { $0 + width($1) } + gap * CGFloat(run.count - 1)
        }
        for _ in 0..<18 {
            let size = (low + high) / 2
            var candidate = [[Int]](), row = [Int]()
            var length: CGFloat = 0, tallest: CGFloat = 0
            for (run, span) in zip(runs, lengths) {
                if !row.isEmpty && (length + gap + span) * size > box.width {
                    candidate.append(row)
                    row = []
                    length = 0
                }
                length += (row.isEmpty ? 0 : gap) + span
                tallest = max(tallest, length)
                row.append(contentsOf: run)
            }
            candidate.append(row)
            let total = candidate.reduce(CGFloat.zero) { $0 + height($1) } + 0.12 * CGFloat(candidate.count - 1)
            if total * size <= box.height && tallest * size <= box.width { low = size; lines = candidate }
            else { high = size }
        }
        let total = lines.reduce(CGFloat.zero) { $0 + height($1) } + 0.12 * CGFloat(lines.count - 1)
        var y = box.midY - total * low / 2
        scoped {
            cg.translateBy(x: box.midX, y: box.midY)
            cg.rotate(by: angle)
            cg.scaleBy(x: rotation, y: rotation)
            cg.translateBy(x: -box.midX, y: -box.midY)
            for row in lines {
                let length = row.reduce(CGFloat.zero) { $0 + width($1) } + gap * CGFloat(row.count - 1)
                let rowHeight = height(row) * low
                var x = box.midX - length * low / 2
                for i in row {
                    let scale = low * (i == active ? 1 + growth * bandPhase(0.14) : 1) / 100
                    let dx = words[i].width * scale, dy = words[i].height * scale
                    let rect = CGRect(x: x + (width(i) * low - dx) / 2, y: y + (rowHeight - dy) / 2,
                                      width: dx, height: dy)
                    draw(i, in: rect, color: i == active ? onSig : bandInk(i, on: tone))
                    x += (width(i) + gap) * low
                }
                y += rowHeight + 0.12 * low
            }
        }
    }

    // MARK: Shared geometry and local inks

    private func bandPhase(_ duration: CGFloat) -> CGFloat {
        let remaining = 1 - min(1, (elapsed + 0.03) / duration)
        return reduced ? 1 : 1 - remaining * remaining * remaining
    }

    private func bandBetween(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    private func bandTurn(x: CGFloat, y: CGFloat, radians: CGFloat) {
        cg.translateBy(x: x, y: y)
        cg.rotate(by: radians)
        cg.translateBy(x: -x, y: -y)
    }

    private func bandUnion(_ row: [Int], _ frames: [CGRect]) -> CGRect {
        row.reduce(CGRect.null) { $0.union(frames[$1]) }
    }

    private func bandSize(_ i: Int, _ rect: CGRect) -> CGFloat {
        rect.width * 100 / max(0.001, words[i].width)
    }

    private func bandFrames(_ groups: [[Int]], _ area: CGRect, gap: CGFloat, space: CGFloat,
                            cap: CGFloat, alignment: [CGFloat], spread: CGFloat, independent: Bool = false) -> [CGRect] {
        var boxes = fit(groups, in: area, gap: gap, space: space, fill: independent)
        let strips = groups.map { bandUnion($0, boxes) }
        let scales = groups.map { min(1, cap / bandSize($0[0], boxes[$0[0]])) }
        let sizes = groups.map { min(cap, bandSize($0[0], boxes[$0[0]])) }
        let spacing = gap * min(sizes.min() ?? 0, independent ? area.width / 3 : cap)
        let height = strips.indices.reduce(CGFloat.zero) { $0 + strips[$1].height * scales[$1] }
        let spare = max(0, area.height - height - spacing * CGFloat(groups.count - 1))
        let extra = groups.count == 1 ? 0 : spare * spread / CGFloat(groups.count - 1)
        var y = area.minY + spare * (groups.count == 1 ? 1 : 1 - spread) / 2
        for (j, row) in groups.enumerated() {
            let strip = strips[j], scale = scales[j]
            let x = area.minX + (area.width - strip.width * scale) * alignment[j % alignment.count]
            for i in row {
                let box = boxes[i]
                boxes[i] = CGRect(x: x + (box.minX - strip.minX) * scale, y: y + (box.minY - strip.minY) * scale,
                                  width: box.width * scale, height: box.height * scale)
            }
            y += strip.height * scale + spacing + extra
        }
        return boxes
    }

    private func bandSwatch(_ tone: UIColor) -> LyricMVPalette.Swatch {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        tone.getRed(&r, green: &g, blue: &b, alpha: &a)
        return .init(red: Double(r), green: Double(g), blue: Double(b))
    }

    private func bandMix(_ a: UIColor, _ b: UIColor, _ amount: Double) -> UIColor {
        bandSwatch(a).mixed(with: bandSwatch(b), amount: amount).uiColor
    }

    private func bandInk(_ i: Int, on tone: UIColor) -> UIColor {
        let surface = bandSwatch(tone)
        let foreground = bandSwatch(paper).contrast(with: surface) > bandSwatch(dark).contrast(with: surface) ? paper : dark
        let minimum = words[i].past || whole ? 5.6 : 4.5
        let pen = legible(foreground, on: tone, minimum: minimum)
        if i == active || whole || highContrast { return pen }
        let full = bandSwatch(pen)
        var low = 0.0, high = 0.62
        for _ in 0..<6 {
            let mid = (low + high) / 2
            if full.mixed(with: surface, amount: mid).contrast(with: surface) >= minimum { low = mid }
            else { high = mid }
        }
        return full.mixed(with: surface, amount: low).uiColor
    }
}
