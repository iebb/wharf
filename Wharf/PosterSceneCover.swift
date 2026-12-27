import UIKit

@MainActor extension PosterPairDrawing {
    func coverArt(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: bounds)
        let signal: Ink?
        switch theme {
        case 13:
            coverFrontPage(cg, bounds: bounds, time: time)
            signal = inks.sig
        case 19:
            if let rect = layout.pictureRect {
                coverRecord(cg, sleeve: rect, bounds: bounds, time: time)
                coverClearance(cg, time: time)
                coverPlate(cg, in: rect, time: time)
            }
            signal = nil
        case 20:
            coverBlinds(cg, bounds: bounds, time: time)
            coverClearance(cg, time: time)
            signal = nil
        case 21:
            if coverMotion {
                coverLight(cg, time: time)
                coverClearance(cg, time: time)
            }
            signal = inks.groundRole == .paper ? inks.dark : inks.deep
        default: return
        }

        let current = tone(on: inks.ground, signal: signal, next: false)
        let following = tone(on: inks.ground, next: true)
        for row in layout.rows where !(row.next && exit != nil) {
            let color = row.next ? following : current
            cg.saveGState()
            cg.clip(to: row.zone)
            for (index, word) in row.words.enumerated() {
                cg.saveGState()
                if lit(word, row: row, time: time) {
                    switch theme {
                    case 13: coverReverse(cg, row: row, index: index, color: color, time: time)
                    case 19: coverRules(cg, row: row, word: word, ink: color.rule)
                    case 21: coverWindow(cg, row: row, word: word, color: color)
                    default: break
                    }
                }
                paint(cg, row: row, word: word, tone: color, time: time)
                cg.restoreGState()
            }
            cg.restoreGState()
        }
    }

    // Shared with the vertical Front Page. The press, rules and column ink
    // belong to the typesetter; the crop remains still through every beat.
    func coverPlate(_ cg: CGContext, in rect: CGRect, time: Double) {
        let stock = theme == 19 && inks.ground == inks.dark ? inks.deep : inks.dark
        let disc = theme == 19 ? inks.paper : inks.ground
        coverPicture(cg, in: rect, stock: stock, disc: disc)
    }

    private func coverPicture(_ cg: CGContext, in rect: CGRect, stock: Ink, disc: Ink, alpha: CGFloat = 1) {
        guard !rect.isEmpty else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: rect)
        cg.setFillColor(stock.uiColor.cgColor)
        cg.fill(rect)
        guard let picture, !picture.isSymbolImage, picture.size.width > 0, picture.size.height > 0 else {
            let r = min(rect.width, rect.height) * 0.42
            let y = rect.minY + rect.height * 0.62
            cg.setFillColor(disc.uiColor.cgColor)
            cg.fillEllipse(in: CGRect(x: rect.midX - r, y: y - r, width: 2 * r, height: 2 * r))
            return
        }
        // Use the prepared thumbnail directly. UIImage takes care of its
        // orientation; no offscreen bitmap or filter is made while singing.
        let scale = max(rect.width / picture.size.width, rect.height / picture.size.height) * 1.02
        let w = picture.size.width * scale, h = picture.size.height * scale
        UIGraphicsPushContext(cg)
        picture.draw(in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h),
                     blendMode: .normal, alpha: alpha)
        UIGraphicsPopContext()
    }

    private var coverMotion: Bool { layout.firstTimed && !quiet && !reduced && exit == nil }

    // Knock the ground back out of the decoration before printing. Overlapping
    // clearances form a union, including between unspaced Japanese words.
    private func coverClearance(_ cg: CGContext, time: Double) {
        cg.beginPath()
        for row in layout.rows where !(row.next && exit != nil) {
            let air = row.size * 0.10
            for word in row.words where opacity(word, row: row, time: time) > 0 {
                var box = word.frame.insetBy(dx: -air, dy: -air)
                box.size.height += air * 0.2
                cg.addPath(CGPath(roundedRect: box, cornerWidth: air, cornerHeight: air, transform: nil))
            }
        }
        cg.setFillColor(inks.ground.uiColor.cgColor)
        cg.fillPath()
    }

    private struct CoverWave {
        let row: Row
        let x, progress, strength: CGFloat
    }

    // A fast run can cross a wrap. Keep its initial pulse and the hold of
    // its final word, but don't move to the new row until that word starts.
    private func coverWaves(at time: Double, base: Double, extra: Double) -> [CoverWave] {
        guard coverMotion else { return [] }
        var runs = [(row: Row, first: Run, last: Run)]()
        for row in layout.rows where !row.next {
            for run in Self.runs(row) {
                if let prev = runs.last, run.start <= (prev.last.start + prev.last.span + 0.27).nextUp {
                    runs.removeLast()
                    runs.append((run.start <= time ? row : prev.row, prev.first, run))
                } else {
                    runs.append((row, run, run))
                }
            }
        }
        var result = [CoverWave]()
        for (row, first, last) in runs.reversed() where first.start <= time {
            let span = last.start + last.span - first.start
            let strength = max(last.hold, min(1, span / 0.8))
            let p = (time - first.start) / (base + span + extra * strength)
            if p < 1 {
                result.append(CoverWave(row: row, x: first.origin.midX, progress: CGFloat(p), strength: CGFloat(strength)))
                if result.count == 2 { break }
            }
        }
        return result
    }

    // MARK: - 13 · Front Page (horizontal)

    private func coverFrontPage(_ cg: CGContext, bounds: CGRect, time: Double) {
        if let picture = layout.pictureRect { coverPlate(cg, in: picture, time: time) }
        if !layout.book, let first = layout.rows.first {
            let picture = layout.pictureRect ?? first.box
            let outer = picture.union(first.box)
            let room = first.top - first.size * 0.10 - bounds.minY
            let unit = min(1, max(0, room / 9))
            cg.setFillColor(inks.ground.uiColor.cgColor)
            cg.fill(CGRect(x: outer.minX, y: bounds.minY, width: outer.width, height: 9 * unit))
            cg.setFillColor(inks.ink.uiColor.cgColor)
            cg.fill(CGRect(x: outer.minX, y: bounds.minY, width: outer.width, height: 5 * unit))
            cg.fill(CGRect(x: outer.minX, y: bounds.minY + 7 * unit, width: outer.width, height: 1.25 * unit))
        }
        let hair = inks.ground.mixed(with: inks.ink, amount: 0.5)
        for (row, next) in zip(layout.rows, layout.rows.dropFirst()) where row.zone == next.zone {
            let split = row.next != next.next
            let y = (row.bottom + next.top) / 2
            cg.setFillColor((split ? inks.ink : hair).uiColor.cgColor)
            cg.fill(CGRect(x: row.box.minX, y: y, width: row.box.width, height: split ? 2.5 : 1.25))
        }
        for wave in coverWaves(at: time, base: 0.60, extra: 0.70) {
            let row = wave.row, s = row.size, p = wave.progress
            let top = row.bottom + s * 0.16
            let next = layout.rows.dropFirst(row.index + 1).first { $0.zone == row.zone }
            let bottom = next.map { (row.bottom + $0.top) / 2 - 3 } ?? row.zone.maxY
            let pitch = s * 0.15, height = min(bottom - top, s * 0.62)
            guard height >= pitch else { continue }
            let reach = max(wave.x - row.box.minX, row.box.maxX - wave.x) * Self.out(p) * 1.15
            cg.saveGState()
            cg.clip(to: CGRect(x: row.box.minX, y: top, width: row.box.width, height: height))
            cg.beginPath()
            for i in 0..<Int(height / pitch) {
                let y = top + (CGFloat(i) + 0.6) * pitch
                var x = row.box.minX + (i.isMultiple(of: 2) ? pitch / 2 : pitch)
                while x < row.box.maxX {
                    let distance = abs(abs(x - wave.x) - reach) / (s * (0.9 + wave.strength))
                    let r = pitch * 0.56 * max(0, 1 - distance) * (1 - p * p * p) * (1 - 0.22 * CGFloat(i))
                    if r > 0.7 { cg.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)) }
                    x += pitch
                }
            }
            cg.setFillColor(inks.sig.uiColor.cgColor)
            cg.fillPath()
            cg.restoreGState()
        }
    }

    private func coverReverse(_ cg: CGContext, row: Row, index: Int, color: Tone, time: Double) {
        let word = row.words[index], s = row.size
        var plate = word.frame.insetBy(dx: -s * 0.06, dy: -s * 0.06)
        if word.group.parts.count > 1 { plate.size.height += max(1.75, s * 0.034) + s * 0.06 }
        let left = index == 0 ? row.zone.minX : row.words[index - 1].frame.maxX
        let right = index + 1 == row.words.count ? row.zone.maxX : row.words[index + 1].frame.minX
        let age = time - (word.group.start ?? time)
        // Reverse both sides of the moving edge, never sweep through ruby.
        let k = coverMotion && word.notes.isEmpty ? Self.out(CGFloat((age + 0.03) / 0.16)) : 1
        if k < 1 { paint(cg, row: row, word: word, tone: tone(on: inks.ground, next: false), time: time) }
        func jitter(_ n: Int) -> CGFloat {
            let seed = Double(word.group.index * 5 + n) + Double(layout.phase)
            let x = sin(seed * 127.1 + 311.7) * 43758.5453
            return CGFloat(x - floor(x) - 0.5) * s * 0.05
        }
        cg.beginPath()
        for corner in 0..<4 {
            let dx: CGFloat = corner == 1 || corner == 2 ? plate.width : 0
            let x = plate.minX + (dx + jitter(corner * 2 + 1)) * k
            let y = (corner < 2 ? plate.minY : plate.maxY) + jitter(corner * 2 + 2)
            let point = CGPoint(x: max(left, min(right, x)), y: y)
            if corner == 0 { cg.move(to: point) } else { cg.addLine(to: point) }
        }
        cg.closePath()
        cg.clip()
        cg.setFillColor(color.live.uiColor.cgColor)
        cg.fill(row.zone)
    }

    // MARK: - 19 · Sleeve

    private func coverRecord(_ cg: CGContext, sleeve: CGRect, bounds: CGRect, time: Double) {
        guard let row = layout.rows.first, !sleeve.isEmpty else { return }
        let side = sleeve.maxX <= row.box.minX || sleeve.minX >= row.box.maxX
        let x = side ? (row.box.minX > sleeve.minX ? sleeve.maxX : sleeve.minX) : sleeve.midX
        let y = side ? sleeve.midY : sleeve.maxY
        let r = side ? min(sleeve.height * 0.46, bounds.width * 0.30) : min(sleeve.width * 0.42, bounds.height * 0.24)
        var angle = CGFloat(layout.phase)
        if layout.firstTimed && !reduced && exit == nil {
            for line in layout.rows where !line.next {
                for word in line.words {
                    guard let start = word.group.start, start <= time else { continue }
                    // A held page retains the finished turns, not a rewind.
                    let t = quiet ? 1 : min(1, CGFloat((time - start) / 0.42))
                    angle += CGFloat.pi / 2 * t * t * (3 - 2 * t)
                }
            }
        }
        // The opaque sleeve hides the other half. Two annular cutouts and a
        // central label let the stock show through as the record turns.
        cg.saveGState()
        cg.clip(to: row.zone)
        cg.translateBy(x: x, y: y)
        cg.rotate(by: angle)
        cg.beginPath()
        for radius in [r, 0.30 * r] {
            cg.addEllipse(in: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
        }
        for a in [CGFloat.zero, CGFloat.pi] {
            let inner = r * 0.42, outer = r * 0.92
            cg.move(to: CGPoint(x: inner * cos(a), y: inner * sin(a)))
            cg.addArc(center: .zero, radius: outer, startAngle: a, endAngle: a + 0.7, clockwise: false)
            cg.addArc(center: .zero, radius: inner, startAngle: a + 0.7, endAngle: a, clockwise: true)
            cg.closePath()
        }
        let end: Ink = inks.groundRole == .paper ? .paperWhite : .blackPoint
        let vinyl = inks.ground.mixed(with: end, amount: 0.34)
        let fill = vinyl.contrast(with: inks.ground) > 1.04 ? vinyl : inks.t1
        cg.setFillColor(fill.uiColor.cgColor)
        cg.fillPath(using: .evenOdd)
        cg.restoreGState()
    }

    private func coverRules(_ cg: CGContext, row: Row, word: Word, ink: Ink) {
        let s = row.size, box = word.frame
        cg.setFillColor(ink.uiColor.cgColor)
        for y in [box.minY - s * 0.17, row.bottom + s * 0.12] {
            cg.fill(CGRect(x: box.minX, y: y, width: box.width, height: s * 0.055))
        }
    }

    // MARK: - 20 · Blinds

    private func coverBlinds(_ cg: CGContext, bounds: CGRect, time: Double) {
        let waves = coverWaves(at: time, base: 0.62, extra: 0.60)
        let r = min(bounds.width, bounds.height) * 0.42
        let x = bounds.minX + bounds.width * 0.52 - r
        let y = bounds.minY + bounds.height * 0.45 - r
        let pitch = r / 7
        cg.saveGState()
        cg.beginPath()
        cg.addEllipse(in: CGRect(x: x, y: y, width: 2 * r, height: 2 * r))
        cg.clip()
        for i in 0..<14 {
            let u = CGFloat(i) / 14
            var tilt = 0.72 - 0.42 * u
            for wave in waves { tilt += 0.62 * max(0, 1 - abs(u - (wave.progress * 1.5 - 0.25)) * 3.4) }
            cg.addRect(CGRect(x: x, y: y + CGFloat(i) * pitch, width: 2 * r, height: pitch * min(1.02, tilt)))
        }
        cg.setFillColor(inks.t1.uiColor.cgColor)
        cg.fillPath()
        cg.restoreGState()
    }

    // MARK: - 21 · Window

    private func coverPane(row: Row, word: Word) -> CGRect {
        var box = word.frame.insetBy(dx: -0.12 * row.size, dy: -0.15 * row.size)
        if word.group.parts.count > 1 {
            // A completed sub-beat can already have an underline inside the
            // lit window. Reserve it from the start, above the lower rail.
            box.size.height += max(1.75, row.size * 0.034) + row.size * 0.04
        }
        return box
    }

    private func coverWindow(_ cg: CGContext, row: Row, word: Word, color: Tone) {
        let box = coverPane(row: row, word: word)
        // Even a white pixel in the jacket must leave enough contrast for
        // small readings. Limit the photo's opacity against the actual plate.
        var alpha = 0.36
        let minimum = inks.highContrast ? 7.0 : 4.6
        while alpha > 0.01 && color.live.mixed(with: .paperWhite, amount: alpha).contrast(with: color.onLive) < minimum {
            alpha *= 0.8
        }
        let disc = color.live.mixed(with: .paperWhite, amount: alpha * 0.75)
        coverPicture(cg, in: box, stock: color.live, disc: disc, alpha: CGFloat(alpha))
        let width = min(row.size * 0.09, max(2.5, row.size * 0.035))
        let edge = inks.groundRole == .paper ? inks.dark : inks.paper
        cg.setStrokeColor(edge.uiColor.cgColor)
        cg.setLineWidth(width)
        cg.stroke(box.insetBy(dx: width / 2, dy: width / 2))
    }

    private func coverLight(_ cg: CGContext, time: Double) {
        let sunshine = inks.groundRole == .paper && inks.ground != .paperWhite
        cg.setFillColor((sunshine ? Ink.paperWhite : inks.t1).uiColor.cgColor)
        var next = Double.infinity
        for row in layout.rows.reversed() where !row.next {
            cg.saveGState()
            cg.clip(to: row.zone)
            cg.beginPath()
            for word in row.words.reversed() {
                guard let start = word.group.start, let end = word.group.end else { continue }
                let tail = next <= (start + 0.27).nextUp ? 0.10 : 0.30
                next = start
                guard time >= start, time < end + tail else { continue }
                let decay = CGFloat(max(0, (time - end) / tail))
                let k = Self.out(CGFloat((min(time, end) - start) / 0.22)) * (1 - decay * decay * (3 - 2 * decay))
                guard k >= 0.02 else { continue }
                let box = coverPane(row: row, word: word)
                let length = min(row.zone.maxY - box.maxY + 20, row.size * 3) * k
                let shift = (box.midX < row.zone.midX ? 0.7 : -0.7) * length
                func point(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
                    let dx = (u - 0.5) * box.width * (1 + 0.24 * v)
                    return CGPoint(x: box.midX + dx + shift * v, y: box.maxY + length * v)
                }
                for a in [CGFloat.zero, 0.52] {
                    cg.move(to: point(a, 0))
                    cg.addLine(to: point(a + 0.48, 0))
                    cg.addLine(to: point(a + 0.48, 1))
                    cg.addLine(to: point(a, 1))
                    cg.closePath()
                }
            }
            cg.fillPath()
            cg.restoreGState()
        }
    }
}
