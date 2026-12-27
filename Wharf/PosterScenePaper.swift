import UIKit

@MainActor
extension PosterPairDrawing {
    func paperArt(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        cg.saveGState()
        cg.clip(to: bounds)
        switch theme {
        case 3: paperMosaic(cg, time: time)
        case 4: paperTape(cg, time: time)
        case 5: paperManuscript(cg, time: time)
        case 10: paperScraps(cg, bounds: bounds, time: time)
        case 11: paperNoren(cg, time: time)
        case 24: paperPanels(cg, bounds: bounds, time: time)
        default: break
        }
        cg.restoreGState()
    }

    private var paperTimed: Bool { layout.firstTimed && !quiet && exit == nil }
    private var paperPhase: Int { max(0, layout.phase) }
    private var paperLight: Ink { inks.groundRole == .paper ? inks.ground : inks.paper }

    private func paperSeed(_ index: Int) -> CGFloat {
        let value = sin(Double(index) * 127.1 + 311.7) * 43758.5453
        return CGFloat(value - floor(value))
    }

    private func paperEase(_ fraction: Double) -> CGFloat {
        let p = CGFloat(min(1, max(0, fraction)))
        return p * p * (3 - 2 * p)
    }

    // Full-bleed tiles meet halfway between the measured edges, including
    // readings. Never pair the bottom of one leaf with the top of the other.
    private func paperNeighbor(_ row: Row, _ offset: Int) -> Row? {
        let i = row.index + offset
        guard layout.rows.indices.contains(i), layout.rows[i].zone == row.zone else { return nil }
        return layout.rows[i]
    }

    private func paperBand(_ row: Row) -> CGRect {
        let top = paperNeighbor(row, -1).map { ($0.bottom + row.top) / 2 } ?? row.zone.minY
        let bottom = paperNeighbor(row, 1).map { (row.bottom + $0.top) / 2 } ?? row.zone.maxY
        return CGRect(x: row.zone.minX, y: top, width: row.zone.width, height: bottom - top)
    }

    private func paperCell(_ row: Row, index: Int, band: CGRect) -> CGRect {
        let q = row.words[index].frame
        let left = index == 0 ? band.minX : (row.words[index - 1].frame.maxX + q.minX) / 2
        let right = index + 1 == row.words.count ? band.maxX : (row.words[index + 1].frame.minX + q.maxX) / 2
        return CGRect(x: left, y: band.minY, width: right - left, height: band.height)
    }

    private func paperPlate(_ word: Word, row: Row, color: Ink, signal: Ink, time: Double)
        -> (tone: Tone, fill: Ink, active: Bool) {
        let active = lit(word, row: row, time: time)
        // A finished tile retains a wash. Proof the ink against that wash,
        // not against the waiting tile or the page underneath it.
        let stock = sung(word, row: row, time: time) ? color.mixed(with: signal, amount: 0.30) : color
        let plan = tone(on: stock, signal: signal, next: row.next)
        return (plan, active ? plan.live : plan.ground, active)
    }

    private func paperTurn(_ cg: CGContext, angle: CGFloat, about point: CGPoint) {
        cg.translateBy(x: point.x, y: point.y)
        cg.rotate(by: angle)
        cg.translateBy(x: -point.x, y: -point.y)
    }

    // Tape and Panels form runs across wraps. The peel belongs to the first
    // word, while the focus rays follow only words that have already started.
    private struct PaperPulse {
        let first, current: Int
        let progress: Double
        let size: CGFloat
    }

    private func paperPulses(_ time: Double, base: Double, tail: Double) -> [PaperPulse] {
        guard paperTimed, !reduced else { return [] }
        var beats = [(index: Int, start: Double, end: Double)]()
        for row in layout.rows where !row.next {
            for word in row.words {
                if let start = word.group.start, let end = word.group.end {
                    beats.append((word.group.index, start, end))
                }
            }
        }
        var result = [PaperPulse]()
        var i = 0
        while i < beats.count, beats[i].start <= time {
            var last = i, current = i
            while last + 1 < beats.count, beats[last + 1].start <= (beats[last].start + 0.27).nextUp {
                last += 1
                if beats[last].start <= time { current = last }
            }
            let span = beats[last].start - beats[i].start
            let hold = (beats[last].end - beats[last].start - 0.45) / 0.7
            let size = min(1, max(0, hold, span / 0.8))
            let progress = (time - beats[i].start) / (base + span + size * tail)
            if progress < 1 {
                result.append(PaperPulse(first: beats[i].index, current: beats[current].index,
                                         progress: progress, size: CGFloat(size)))
            }
            i = last + 1
        }
        return Array(result.suffix(2))
    }

    // MARK: - Mosaic

    private func paperMosaic(_ cg: CGContext, time: Double) {
        let palette: [Ink] = switch inks.groundRole {
        case .hot: [inks.hot, inks.hot.mixed(with: paperLight, amount: 0.42), inks.hot.mixed(with: paperLight, amount: 0.2)]
        case .paper: [paperLight, paperLight.mixed(with: inks.hot, amount: 0.3), paperLight.mixed(with: inks.dark, amount: 0.1)]
        default: [inks.dark, inks.deep, inks.mid]
        }
        var turns: CGFloat = 0
        if paperTimed {
            for row in layout.rows where !row.next {
                for word in row.words {
                    guard let start = word.group.start, start <= time else { continue }
                    turns += reduced ? 1 : paperEase((time - start) / 0.34)
                }
            }
        }
        var n = paperPhase
        for row in layout.rows where !row.next || exit == nil {
            cg.saveGState()
            cg.clip(to: row.zone)
            let band = paperBand(row)
            for (index, word) in row.words.enumerated() {
                var cell = paperCell(row, index: index, band: band)
                let end = word.frame.maxX + 0.2 * row.size
                let spare = cell.maxX - end
                let separate = index + 1 == row.words.count && spare > band.height * 0.7
                if separate { cell.size.width = end - cell.minX }
                let raw = palette[n % 3]
                n += 1
                let color = row.next ? raw.mixed(with: inks.ground, amount: 0.5) : raw
                let plate = paperPlate(word, row: row, color: color, signal: inks.sig, time: time)
                cg.setFillColor(plate.fill.uiColor.cgColor)
                cg.fill(CGRect(x: cell.minX, y: cell.minY, width: cell.width + 0.5, height: cell.height + 0.5))
                if separate {
                    let empty = CGRect(x: end, y: band.minY, width: spare, height: band.height)
                    paperMotif(cg, in: empty, color: palette[n % 3], row: row, turns: turns)
                    n += 1
                }
                if paperTimed, !row.next, let start = word.group.start, start <= time {
                    let room = word.frame.minX - cell.minX + word.frame.minY - cell.minY - row.size * 0.15
                    let side = min(room, row.size * 0.55, cell.width, cell.height)
                    let k = side * (reduced ? 1 : Self.out(CGFloat((time - start) / 0.2)))
                    if k > 3 {
                        cg.move(to: cell.origin)
                        cg.addLine(to: CGPoint(x: cell.minX + k, y: cell.minY))
                        cg.addLine(to: CGPoint(x: cell.minX, y: cell.minY + k))
                        cg.setFillColor((plate.active ? plate.tone.ground : plate.tone.live).uiColor.cgColor)
                        cg.fillPath()
                    }
                }
                paint(cg, row: row, word: word, tone: plate.tone, time: time)
            }
            cg.restoreGState()
        }
    }

    private func paperMotif(_ cg: CGContext, in cell: CGRect, color: Ink, row: Row, turns: CGFloat) {
        let ground = row.next ? color.mixed(with: inks.ground, amount: 0.5) : color
        let accent = inks.groundRole == .paper ? inks.hot : inks.ink
        let figure = color.mixed(with: accent, amount: row.next ? 0.22 : 0.8)
        let side = min(cell.width, cell.height) * 0.92
        let kind = (paperPhase + row.index) % 3
        let center = kind == 1 ? CGPoint(x: cell.midX, y: cell.midY)
            : CGPoint(x: cell.minX + side / 2, y: cell.maxY - side / 2)
        cg.setFillColor(ground.uiColor.cgColor)
        cg.fill(CGRect(x: cell.minX, y: cell.minY, width: cell.width, height: cell.height + 0.5))
        cg.saveGState()
        cg.clip(to: cell)
        if !row.next { paperTurn(cg, angle: .pi * turns / 2, about: center) }
        let origin = CGPoint(x: cell.minX, y: cell.maxY)
        switch kind {
        case 0:
            cg.move(to: origin)
            cg.addArc(center: origin, radius: side, startAngle: -.pi / 2, endAngle: 0, clockwise: false)
        case 1:
            cg.addArc(center: center, radius: side * 0.38, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        default:
            cg.move(to: origin)
            cg.addLine(to: CGPoint(x: origin.x + side, y: origin.y - side))
            cg.addLine(to: CGPoint(x: origin.x + side, y: origin.y))
        }
        cg.setFillColor(figure.uiColor.cgColor)
        cg.fillPath()
        cg.restoreGState()
    }

    // MARK: - Tape

    private func paperTapeAngle(_ row: Row) -> CGFloat {
        let band = paperBand(row), cx = row.box.midX
        let lift = min(row.top - band.minY - row.size * 0.1, band.maxY - row.bottom - row.size * 0.17)
        let radius = max(cx - band.minX, band.maxX - cx, 1)
        let intended: CGFloat = (row.next ? 1.2 : 1.8) * CGFloat.pi / 180
        let slope = max(0, min(intended, lift / radius))
        return (paperPhase + row.index).isMultiple(of: 2) ? -slope : slope
    }

    private func paperTape(_ cg: CGContext, time: Double) {
        let palette: [Ink] = switch inks.groundRole {
        case .hot: [inks.dark, paperLight, inks.deep]
        case .paper: [inks.dark, inks.hot, inks.deep]
        default: [paperLight, inks.hot, inks.dark == inks.ground ? inks.mid : inks.dark]
        }
        let pulses = paperPulses(time, base: 0.5, tail: 0.7)
        for row in layout.rows where !row.next || exit == nil {
            let s = row.size, zone = row.zone
            let raw = palette[(paperPhase + row.index) % 3]
            let stock = row.next ? raw.mixed(with: inks.ground, amount: 0.66) : raw
            let reverse = tone(on: stock, next: row.next).full
            let plan = tone(on: stock, signal: reverse, next: row.next)
            cg.saveGState()
            cg.clip(to: zone)
            // This is a fixed printing angle, shared by the tape, letters and
            // readings. Only the separate strip in the gap travels.
            paperTurn(cg, angle: paperTapeAngle(row), about: CGPoint(x: row.box.midX, y: row.mid))
            cg.setFillColor(plan.ground.uiColor.cgColor)
            cg.fill(CGRect(x: zone.minX - 60, y: row.top - s * 0.2, width: zone.width + 120,
                           height: row.bottom - row.top + s * 0.4))
            for (i, word) in row.words.enumerated() {
                if lit(word, row: row, time: time) {
                    var frame = word.frame.insetBy(dx: 0, dy: -s * 0.1)
                    if word.group.parts.count > 1 { frame.size.height += max(1.75, s * 0.034) }
                    let left = i == 0 ? zone.minX : row.words[i - 1].frame.maxX
                    let right = i + 1 == row.words.count ? zone.maxX : row.words[i + 1].frame.minX
                    for side in 0...1 {
                        let x = side == 0 ? frame.maxX : frame.minX
                        let room = side == 0 ? right - x : x - left
                        let reach = max(0, min(s * 0.19, room - s * 0.055))
                        let notch = min(reach * 0.32, s * 0.06)
                        for j in 0...6 {
                            let distance = j.isMultiple(of: 2) ? reach - notch : reach
                            let v = CGFloat(side == 0 ? j : 6 - j) / 6
                            let p = CGPoint(x: x + (side == 0 ? distance : -distance), y: frame.minY + v * frame.height)
                            if side == 0 && j == 0 { cg.move(to: p) } else { cg.addLine(to: p) }
                        }
                    }
                    cg.setFillColor(plan.live.uiColor.cgColor)
                    cg.fillPath()
                }
                paint(cg, row: row, word: word, tone: plan, time: time)
            }
            cg.restoreGState()
        }
        for pulse in pulses {
            if let row = layout.rows.first(where: { !$0.next && $0.words.contains { $0.group.index == pulse.first } }) {
                paperPeel(cg, row: row, pulse: pulse)
            }
        }
    }

    private func paperPeel(_ cg: CGContext, row: Row, pulse: PaperPulse) {
        let zone = row.zone, s = row.size, next = paperNeighbor(row, 1)
        let low = row.bottom + s * 0.16
        let high = next.map { r in (r.words.map(\.frame.minY).min() ?? r.top) - r.size * 0.1 } ?? zone.maxY
        let height = min(s * 0.3, (high - low) * 0.42)
        let left = pulse.first.isMultiple(of: 2)
        let d: CGFloat = left ? 1 : -1
        let length = zone.width * (0.24 + 0.16 * paperSeed(pulse.first + paperPhase * 3) + 0.2 * pulse.size)
        let x = left ? zone.minX - 20 : zone.maxX + 20
        let front = x + d * (length + 20) * Self.out(CGFloat(pulse.progress * 1.7))
        let back = x + d * (length + 20) * paperEase(pulse.progress * 2.1 - 1.1)
        guard height > 0, abs(front - back) >= 3 else { return }
        func y(_ p: CGFloat) -> CGFloat { (low + high) / 2 - (p - x) * d * 0.05 }
        // Cut the peel to the space between the *rotated* edges, leaving
        // the sung rule above it and the tallest upcoming reading below it.
        func edge(_ row: Row, _ level: CGFloat, _ x: CGFloat) -> CGPoint {
            let angle = paperTapeAngle(row)
            let y = row.mid + (level - row.mid) / cos(angle) + (x - row.box.midX) * tan(angle)
            return CGPoint(x: x, y: y)
        }
        cg.saveGState()
        cg.clip(to: zone)
        let floor = max(low, row.bottom + s * 0.10 + max(1.75, s * 0.034))
        cg.move(to: edge(row, floor, zone.minX))
        cg.addLine(to: edge(row, floor, zone.maxX))
        for x in [zone.maxX, zone.minX] {
            cg.addLine(to: next.map { edge($0, high, x) } ?? CGPoint(x: x, y: high))
        }
        cg.clip()
        cg.move(to: CGPoint(x: back, y: y(back) - height / 2))
        for j in 0...5 {
            let tooth = j.isMultiple(of: 2) ? 0 : d * height * 0.16
            cg.addLine(to: CGPoint(x: front + tooth, y: y(front) + height * (CGFloat(j) / 5 - 0.5)))
        }
        cg.addLine(to: CGPoint(x: back, y: y(back) + height / 2))
        let color = inks.sig.contrast(with: inks.ground) > 1.8 ? inks.sig : inks.ink
        cg.setFillColor(color.uiColor.cgColor)
        cg.fillPath()
        cg.restoreGState()
    }

    // MARK: - Horizontal Manuscript

    private func paperManuscript(_ cg: CGContext, time: Double) {
        let light = inks.groundRole == .paper
        let rule = inks.ground.mixed(with: light ? inks.hot : inks.ink, amount: light ? 0.5 : 0.26)
        for row in layout.rows where !row.next || exit == nil {
            let waiting = tone(on: inks.ground, next: row.next)
            let marked = tone(on: inks.t1, signal: inks.sig, next: row.next)
            let pad = row.size * 0.08
            cg.saveGState()
            cg.clip(to: row.zone)
            cg.setFillColor(rule.uiColor.cgColor)
            cg.fill(CGRect(x: row.zone.minX, y: row.bottom + row.size * 0.1, width: row.zone.width, height: 1.25))
            for (index, word) in row.words.enumerated() {
                let limits = paperCell(row, index: index, band: row.zone)
                let block = word.frame.insetBy(dx: -pad, dy: -pad).intersection(limits)
                let active = lit(word, row: row, time: time)
                let done = sung(word, row: row, time: time)
                var mark = block
                if active, !reduced, word.notes.isEmpty, let start = word.group.start {
                    mark.size.width *= Self.out(CGFloat((time - start + 0.03) / 0.15))
                }
                if !done && waiting.ground != inks.ground {
                    cg.setFillColor(waiting.ground.uiColor.cgColor)
                    cg.fill(block)
                }
                if active || done {
                    cg.setFillColor((active ? marked.live : marked.ground).uiColor.cgColor)
                    cg.fill(mark)
                }
                if active && mark.width < block.width {
                    // The marker and the ink change at exactly the same edge.
                    // A block with ruby is struck whole, never through a note.
                    let edge = mark.maxX
                    cg.saveGState()
                    cg.clip(to: CGRect(x: edge, y: row.zone.minY, width: row.zone.maxX - edge, height: row.zone.height))
                    paint(cg, row: row, word: word, tone: waiting, time: time, underline: false)
                    cg.restoreGState()
                    cg.saveGState()
                    cg.clip(to: mark)
                    paint(cg, row: row, word: word, tone: marked, time: time, underline: false)
                    cg.restoreGState()
                } else {
                    paint(cg, row: row, word: word, tone: active || done ? marked : waiting, time: time, underline: false)
                }
            }
            cg.restoreGState()
        }
        if paperTimed { paperStamps(cg, time: time) }
    }

    private func paperStamps(_ cg: CGContext, time: Double) {
        let words = layout.rows.filter { !$0.next }.flatMap(\.words)
        guard let first = layout.rows.first, !words.isEmpty else { return }
        let zone = layout.book ? layout.rows.first(where: \.next)?.zone ?? first.zone : first.zone
        let occupied = layout.rows.flatMap { row in
            row.words.map { $0.frame.insetBy(dx: -row.size * 0.15, dy: -row.size * 0.15) }
        }
        // Reserve the entire sequence before its first strike, so a new stamp
        // can never shift the preceding ones or cover an arriving word.
        let scales: [CGFloat] = [0.30, 0.23, 0.17, 0.13]
        for scale in scales {
            let u = first.size * scale, step = u * 2.5
            let long = step * CGFloat(words.count), short = u * 2.4
            let margin = max(3, u * 0.7)
            let page = zone.insetBy(dx: margin, dy: margin)
            for horizontal in [true, false] {
                let w = horizontal ? long : short, h = horizontal ? short : long
                guard w <= page.width, h <= page.height else { continue }
                for x in [page.maxX - w, page.minX] {
                    for y in [page.maxY - h, page.minY] {
                        let area = CGRect(x: x, y: y, width: w, height: h).insetBy(dx: -u * 0.4, dy: -u * 0.4)
                        guard !occupied.contains(where: { $0.intersects(area) }) else { continue }
                        cg.saveGState()
                        cg.clip(to: zone)
                        cg.setFillColor(inks.sig.uiColor.cgColor)
                        cg.setStrokeColor(inks.sig.uiColor.cgColor)
                        cg.setLineWidth(max(1.5, u * 0.12))
                        for (j, word) in words.enumerated() {
                            guard let start = word.group.start, time >= start else { continue }
                            let p = reduced ? 1 : Self.out(CGFloat((time - start) / 0.15))
                            let offset = CGFloat(j) * step
                            let center = CGPoint(x: x + u * 1.2 + (horizontal ? offset : 0),
                                                 y: y + u * 1.2 + (horizontal ? 0 : offset))
                            paperSeal(cg, at: center, radius: u * (1.6 - 0.6 * p), kind: (paperPhase + j) % 4)
                        }
                        cg.restoreGState()
                        return
                    }
                }
            }
        }
    }

    private func paperSeal(_ cg: CGContext, at center: CGPoint, radius r: CGFloat, kind: Int) {
        let x = center.x, y = center.y, half = r * 1.3 / sqrt(CGFloat(2))
        cg.stroke(CGRect(x: x - half, y: y - half, width: half * 2, height: half * 2))
        switch kind {
        case 0: cg.fillEllipse(in: CGRect(x: x - r * 0.46, y: y - r * 0.46, width: r * 0.92, height: r * 0.92))
        case 1:
            cg.move(to: CGPoint(x: x - r * 0.58, y: y))
            cg.addLine(to: CGPoint(x: x, y: y - r * 0.58))
            cg.addLine(to: CGPoint(x: x + r * 0.58, y: y))
            cg.addLine(to: CGPoint(x: x, y: y + r * 0.58))
            cg.fillPath()
        case 2:
            cg.move(to: CGPoint(x: x, y: y - r * 0.52))
            cg.addLine(to: CGPoint(x: x + r * 0.52, y: y + r * 0.38))
            cg.addLine(to: CGPoint(x: x - r * 0.52, y: y + r * 0.38))
            cg.fillPath()
        default:
            cg.addArc(center: CGPoint(x: x, y: y + r * 0.22), radius: r * 0.54,
                      startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
            cg.fillPath()
        }
    }

    // Both the second sheet and the swinging lining go behind *all* the
    // foreground plates. Even a long held note cannot paint over a neighbour.
    private func paperBacking(_ cg: CGContext, time: Double,
                              draw: (Row, Word, Double, Double, CGFloat) -> Void) {
        guard paperTimed, !reduced else { return }
        var previous: Double?
        for row in layout.rows where !row.next {
            cg.saveGState()
            cg.clip(to: row.zone)
            for word in row.words {
                guard let start = word.group.start, start <= time, let end = word.group.end else { continue }
                let quick = previous.map { start <= ($0 + 0.27).nextUp } ?? false
                previous = start
                draw(row, word, time - start, end - start, quick ? 0.6 : 1)
            }
            cg.restoreGState()
        }
    }

    // MARK: - Paper

    private func paperScraps(_ cg: CGContext, bounds: CGRect, time: Double) {
        let palette: [Ink] = switch inks.groundRole {
        case .hot: [inks.dark, inks.mid, inks.deep]
        case .paper: [inks.deep, inks.mid, inks.dark]
        default: [paperLight, inks.groundRole == .night ? inks.mid : inks.dark,
                  paperLight.mixed(with: inks.ground, amount: 0.2)]
        }
        let side = min(bounds.width, bounds.height)
        let top = CGPoint(x: bounds.maxX - side * 0.1, y: bounds.minY + side * 0.3)
        let bottom = CGPoint(x: bounds.minX + side * 0.06, y: bounds.maxY - side * 0.06)
        paperCutout(cg, at: top, radius: side * 0.44, seed: paperPhase + 1, ink: inks.t2)
        paperCutout(cg, at: bottom, radius: side * 0.4, seed: paperPhase + 4, ink: inks.t1)
        let hot = inks.groundRole == .hot
        cg.setFillColor((hot ? inks.dark : paperLight).uiColor.cgColor)
        paperBacking(cg, time: time) { row, word, age, duration, scale in
            let out = Self.out(CGFloat(min(age, duration) / 0.13))
            let distance = out * (1 - paperEase((age - duration) / 0.22)) * scale
            if distance > 0.02 { paperLooseSheet(cg, row: row, word: word, distance: distance) }
        }
        var n = 0
        for row in layout.rows where !row.next || exit == nil {
            let band = paperBand(row)
            cg.saveGState()
            cg.clip(to: row.zone)
            for (i, word) in row.words.enumerated() {
                defer { n += 1 }
                let arrival = opacity(word, row: row, time: time)
                guard arrival > 0 else { continue }
                let raw = palette[(n + paperPhase) % 3]
                let color = row.next ? raw.mixed(with: inks.ground, amount: 0.62) : raw
                let plate = paperPlate(word, row: row, color: color, signal: hot ? inks.paper : inks.hot, time: time)
                let cell = paperCell(row, index: i, band: band)
                cg.saveGState()
                cg.setFillColor(inks.ground.mixed(with: plate.fill, amount: Double(arrival)).uiColor.cgColor)
                paperScrap(cg, frame: word.frame, size: row.size, index: n, cell: cell)
                paint(cg, row: row, word: word, tone: plate.tone, time: time)
                cg.restoreGState()
            }
            cg.restoreGState()
        }
    }

    private func paperCutout(_ cg: CGContext, at center: CGPoint, radius: CGFloat, seed: Int, ink: Ink) {
        var points = [CGPoint]()
        for i in 0..<7 {
            let a = CGFloat(i) * 2 * CGFloat.pi / 7 + CGFloat(seed)
            let r = radius * (0.72 + paperSeed(seed * 9 + i) * 0.5)
            points.append(CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r))
        }
        for i in 0...7 {
            let p = points[i % 7], q = points[(i + 1) % 7]
            let mid = CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2)
            if i == 0 { cg.move(to: mid) } else { cg.addQuadCurve(to: mid, control: p) }
        }
        cg.setFillColor(ink.uiColor.cgColor)
        cg.fillPath()
    }

    private func paperLooseSheet(_ cg: CGContext, row: Row, word: Word, distance: CGFloat) {
        let s = row.size, n = word.group.index
        let q = word.frame.insetBy(dx: -s * 0.15, dy: -s * 0.15)
        let d: CGFloat = n.isMultiple(of: 2) ? 1 : -1
        let x = q.midX + d * s * 0.26 * distance, y = q.midY + s * 0.2 * distance
        func offset(_ k: Int) -> CGFloat { (paperSeed(n * 7 + k) - 0.5) * s * 0.12 }
        let corners: [(CGFloat, CGFloat)] = [(-0.5, -0.5), (0.05, -0.52), (0.5, -0.5), (0.51, 0.04),
                                              (0.5, 0.5), (-0.04, 0.51), (-0.5, 0.5)]
        cg.saveGState()
        cg.translateBy(x: x, y: y)
        cg.rotate(by: d * (3 + 5 * distance) * .pi / 180)
        for (i, corner) in corners.enumerated() {
            let p = CGPoint(x: corner.0 * q.width + offset(i), y: corner.1 * q.height + offset(i + 9))
            if i == 0 { cg.move(to: p) } else { cg.addLine(to: p) }
        }
        cg.fillPath()
        cg.restoreGState()
    }

    private func paperScrap(_ cg: CGContext, frame: CGRect, size s: CGFloat, index n: Int, cell: CGRect) {
        let q = frame.insetBy(dx: -s * 0.15, dy: -s * 0.15)
        let sign: CGFloat = n.isMultiple(of: 2) ? -1 : 1
        let tilt = (1.2 + paperSeed(n + paperPhase) * 2) * CGFloat.pi / 180
        // Clamp the fixed tilt once against the reserved area, including the
        // underline even before the first word has started. Never tilt in time.
        let foot = frame.maxY + s * 0.10 + max(1.75, s * 0.034)
        let dx = min(q.minX - cell.minX, cell.maxX - q.maxX) - s * 0.05
        let dy = min(frame.minY - cell.minY - s * 0.08, cell.maxY - foot - s * 0.02)
        let angle = max(0, min(tilt, dx * 2 / max(1, q.height), dy * 2 / max(1, q.width)))
        paperTurn(cg, angle: angle * sign, about: CGPoint(x: q.midX, y: q.midY))
        func jitter(_ k: Int) -> CGFloat { (paperSeed(n * 11 + paperPhase * 3 + k) - 0.5) * s * 0.1 }
        cg.move(to: CGPoint(x: q.minX + jitter(1), y: q.minY + jitter(2)))
        cg.addLine(to: CGPoint(x: q.minX + q.width * 0.45, y: q.minY + jitter(3) * 0.6))
        cg.addLine(to: CGPoint(x: q.maxX + jitter(4), y: q.minY + jitter(5)))
        cg.addLine(to: CGPoint(x: q.maxX + jitter(6), y: q.minY + q.height * 0.55))
        cg.addLine(to: CGPoint(x: q.maxX + jitter(7), y: max(foot, q.maxY + jitter(8))))
        cg.addLine(to: CGPoint(x: q.midX, y: max(foot, q.maxY + jitter(9) * 0.6)))
        cg.addLine(to: CGPoint(x: q.minX + jitter(10), y: max(foot, q.maxY + jitter(11))))
        cg.addLine(to: CGPoint(x: q.minX + jitter(12), y: q.minY + q.height * 0.45))
        cg.fillPath()
    }

    // MARK: - Horizontal Noren

    private func paperNoren(_ cg: CGContext, time: Double) {
        let palette: [Ink] = switch inks.groundRole {
        case .hot, .paper: [inks.deep, inks.mid]
        case .night: [inks.mid, inks.deep]
        default: [inks.dark, inks.groundRole == .deep ? inks.mid : inks.deep]
        }
        let glow = inks.sig.contrast(with: inks.ground) >= 3.6 ? inks.sig : inks.now
        let lining = inks.groundRole == .hot ? paperLight : glow
        cg.setFillColor(lining.uiColor.cgColor)
        paperBacking(cg, time: time) { row, word, age, _, scale in
            guard age <= 1.05 else { return }
            let q = paperDrape(row, word: word, index: word.group.index)
            let swing = CGFloat(sin(age * 9.5) * exp(-3.4 * age)) * row.size * 0.62 * scale
            let fall = exp(-2.6 * age) * min(1, age / 0.06) * min(1, (1.1 - age) / 0.3)
            let drop = row.size * (0.12 + 0.26 * CGFloat(fall))
            paperCloth(cg, q, drop: drop, swing: swing)
        }
        var n = 0
        for row in layout.rows where !row.next || exit == nil {
            cg.saveGState()
            cg.clip(to: row.zone)
            for word in row.words {
                defer { n += 1 }
                let arrival = opacity(word, row: row, time: time)
                guard arrival > 0 else { continue }
                let raw = palette[(paperPhase + n) % 2]
                let color = row.next ? raw.mixed(with: inks.ground, amount: 0.5) : raw
                let plate = paperPlate(word, row: row, color: color, signal: inks.sig, time: time)
                let q = paperDrape(row, word: word, index: n)
                let age = time - (word.group.start ?? time)
                let growth = reduced ? 1 : Self.out(CGFloat((age + 0.03) / 0.15))
                cg.setFillColor(inks.ground.mixed(with: plate.fill, amount: Double(arrival)).uiColor.cgColor)
                paperCloth(cg, q, drop: plate.active ? row.size * 0.16 * growth : 0, swing: 0)
                paint(cg, row: row, word: word, tone: plate.tone, time: time)
            }
            let rod = row.next ? inks.ink.mixed(with: inks.ground, amount: 0.45) : inks.ink
            let height = max(4, row.size * 0.08)
            cg.setFillColor(rod.uiColor.cgColor)
            cg.fill(CGRect(x: row.zone.minX, y: paperRod(row) - height / 2, width: row.zone.width, height: height))
            cg.restoreGState()
        }
    }

    private func paperRod(_ row: Row) -> CGFloat {
        let rod = max(paperBand(row).minY + 2, row.top - row.size * 0.42)
        return min(rod, row.top - row.size * 0.10 - max(2, row.size * 0.04))
    }

    private func paperDrape(_ row: Row, word: Word, index: Int) -> CGRect {
        let q = word.frame.insetBy(dx: -row.size * 0.16, dy: 0)
        let y = paperRod(row)
        let hem = row.size * (0.2 + 0.16 * paperSeed(index + paperPhase))
        let rule = row.size * 0.10 + max(1.75, row.size * 0.034) + min(4.5, q.width * 0.03)
        return CGRect(x: q.minX, y: y, width: q.width, height: row.bottom - y + max(hem, rule))
    }

    private func paperCloth(_ cg: CGContext, _ q: CGRect, drop: CGFloat, swing: CGFloat) {
        let x = q.minX, y = q.minY, w = q.width, b = q.maxY + drop
        let mid = (y + b) / 2, lower = y + (b - y) * 0.8, hem = min(9, w * 0.06)
        cg.move(to: q.origin)
        cg.addLine(to: CGPoint(x: q.maxX, y: y))
        cg.addCurve(to: CGPoint(x: q.maxX + swing, y: b), control1: CGPoint(x: q.maxX, y: mid),
                    control2: CGPoint(x: q.maxX + swing / 2, y: lower))
        cg.addQuadCurve(to: CGPoint(x: q.midX + swing, y: b),
                        control: CGPoint(x: q.maxX + swing - w / 4, y: b + hem))
        cg.addQuadCurve(to: CGPoint(x: x + swing, y: b), control: CGPoint(x: x + swing + w / 4, y: b - hem))
        cg.addCurve(to: q.origin, control1: CGPoint(x: x + swing / 2, y: lower), control2: CGPoint(x: x, y: mid))
        cg.fillPath()
    }

    // MARK: - Panels

    private func paperPanels(_ cg: CGContext, bounds: CGRect, time: Double) {
        let palette = [inks.deep, inks.mid, inks.dark]
        let gutter = min(bounds.width, bounds.height) * 0.012
        let pulses = paperPulses(time, base: 0.42, tail: 0.45)
        var n = paperPhase
        for row in layout.rows where !row.next || exit == nil {
            cg.saveGState()
            cg.clip(to: row.zone)
            let band = paperBand(row)
            let top = paperNeighbor(row, -1) == nil ? 4 : gutter
            let bottom = paperNeighbor(row, 1) == nil ? 4 : gutter
            let y0 = min(band.minY + top, row.top - row.size * 0.08)
            let y1 = max(band.maxY - bottom, row.bottom + row.size * 0.10 + max(1.75, row.size * 0.034))
            for (index, word) in row.words.enumerated() {
                let cell = paperCell(row, index: index, band: band)
                let path = CGMutablePath()
                // Neighbours share the same skew. Limit the lean at close
                // joins, not the text, so no reading runs into a gutter.
                func edge(_ left: Bool) -> (CGFloat, CGFloat) {
                    let x = left ? cell.minX : cell.maxX
                    let distance = left ? word.frame.minX - x : x - word.frame.maxX
                    let outside = left ? index == 0 : index + 1 == row.words.count
                    let room = max(0, distance - row.size * 0.08)
                    let gap = min(room, outside ? 6 : gutter)
                    let lean = outside ? 0 : min(22, row.size * 0.22, room - gap)
                    let offset = row.index.isMultiple(of: 2) ? lean : -lean
                    let center = x + (left ? gap : -gap)
                    return (center + offset, center - offset)
                }
                let a = edge(true), b = edge(false)
                path.move(to: CGPoint(x: a.0, y: y0))
                path.addLine(to: CGPoint(x: b.0, y: y0))
                path.addLine(to: CGPoint(x: b.1, y: y1))
                path.addLine(to: CGPoint(x: a.1, y: y1))
                path.closeSubpath()
                let raw = palette[n % 3]
                n += 1
                let color = row.next ? raw.mixed(with: inks.ground, amount: 0.72) : raw
                let plate = paperPlate(word, row: row, color: color, signal: inks.hot, time: time)
                cg.addPath(path)
                cg.setFillColor(plate.fill.uiColor.cgColor)
                cg.fillPath()
                if !row.next, let pulse = pulses.first(where: { $0.current == word.group.index }) {
                    paperFocus(cg, row: row, word: word, cell: cell, path: path, progress: pulse.progress)
                }
                paint(cg, row: row, word: word, tone: plate.tone, time: time)
            }
            cg.restoreGState()
        }
    }

    private func paperFocus(_ cg: CGContext, row: Row, word: Word, cell: CGRect, path: CGPath, progress: Double) {
        let s = row.size, q = word.frame, j = word.group.index
        let x = q.midX, y = q.midY, rx = q.width / 2 + s * 0.1, ry = q.height / 2 + s * 0.04
        let extent = Self.out(CGFloat(progress * 2.4)) * (1 - paperEase(progress * 1.7 - 0.7))
        let x0 = max(cell.minX, row.zone.minX + 6), x1 = min(cell.maxX, row.zone.maxX - 6)
        cg.saveGState()
        cg.addPath(path)
        cg.clip()
        // The ellipse times the tips. A separate rounded knockout protects
        // rectangular words, ruby and rules even where the ellipse is narrow.
        let padding = s * 0.1
        var clear = q.insetBy(dx: -padding, dy: -padding)
        clear.size.height += max(1.75, s * 0.034)
        cg.addRect(row.zone)
        cg.addPath(CGPath(roundedRect: clear, cornerWidth: padding, cornerHeight: padding, transform: nil))
        cg.clip(using: .evenOdd)
        for i in 0..<30 {
            let a = (CGFloat(i) + 0.6 * paperSeed(i + j * 3)) * 2 * CGFloat.pi / 30
            let c = cos(a), d = sin(a)
            let horizontal = abs((c > 0 ? x1 : x0) - x) / max(0.000001, abs(c))
            let vertical = abs((d > 0 ? cell.maxY : cell.minY) - y) / max(0.000001, abs(d))
            let edge = min(horizontal, vertical)
            let radius = (1.02 + 0.3 * paperSeed(i * 5 + j)) / hypot(c / rx, d / ry)
            let tip = edge - (edge - radius) * extent
            guard edge - tip > 3 else { continue }
            let width = s * (0.03 + 0.05 * paperSeed(i * 3)) * (0.4 + 0.6 * extent)
            let bx = x + c * edge * 1.08, by = y + d * edge * 1.08
            cg.move(to: CGPoint(x: x + c * tip, y: y + d * tip))
            cg.addLine(to: CGPoint(x: bx - d * width, y: by + c * width))
            cg.addLine(to: CGPoint(x: bx + d * width, y: by - c * width))
            cg.closePath()
        }
        cg.setFillColor(inks.dark.uiColor.cgColor)
        cg.fillPath()
        cg.restoreGState()
    }
}
