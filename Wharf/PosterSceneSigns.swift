import UIKit

@MainActor extension PosterPairDrawing {
    func signs(_ cg: CGContext, bounds: CGRect, time: Double, cut: CGFloat) {
        guard !bounds.isEmpty else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: bounds)
        let moves = signMoves(at: time)
        switch theme {
        case 12: pixelField(cg, bounds: bounds, moves: moves)
        case 17: rollGrid(cg, bounds: bounds)
        case 18: highway(cg, bounds: bounds, moves: moves)
        case 22: matchFrame(cg, bounds: bounds)
        default: break
        }
        for row in layout.rows where !(row.next && exit != nil) {
            cg.saveGState()
            cg.clip(to: row.zone)
            switch theme {
            case 2: trailBand(cg, row: row, time: time, moves: moves)
            case 12: pixelWords(cg, row: row, time: time)
            case 16: stringBeads(cg, row: row, time: time, moves: moves)
            case 17: rollNotes(cg, row: row, time: time)
            case 18: roadSigns(cg, row: row, time: time)
            case 22: matchStrikes(cg, row: row, time: time, moves: moves)
            default: break
            }
            cg.restoreGState()
        }
    }

    private var signsMoving: Bool { layout.firstTimed && !reduced && !quiet && exit == nil }

    private struct SignBeat {
        let row, index: Int
        let start, end: Double
    }

    private struct SignMove {
        let first, last, current: SignBeat
        let p, big: CGFloat
    }

    /// These gestures group across row breaks. Trail stays on the first row;
    /// Pixel and Matchbox follow the most recent onset, not the end of the run.
    private func signMoves(at time: Double) -> [SignMove] {
        guard signsMoving else { return [] }
        let duration: (base: Double, extra: Double)
        switch theme {
        case 2: duration = (0.46, 0.5)
        case 12: duration = (0.30, 0.16)
        case 16: duration = (0.62, 0.4)
        case 18: duration = (0.50, 0.5)
        case 22: duration = (0.40, 0.3)
        default: return [] // Piano Roll uses each note's own duration.
        }
        var beats = [SignBeat]()
        for (r, row) in layout.rows.enumerated() where !row.next {
            for (i, word) in row.words.enumerated() {
                guard let start = word.group.start, let end = word.group.end else { continue }
                beats.append(SignBeat(row: r, index: i, start: start, end: end))
            }
        }
        var result = [SignMove]()
        var i = 0
        while i < beats.count, beats[i].start <= time {
            let first = beats[i]
            var current = first
            while i + 1 < beats.count, beats[i + 1].start <= (beats[i].start + 0.27).nextUp {
                i += 1
                if beats[i].start <= time { current = beats[i] }
            }
            let last = beats[i]
            let span = max(0, last.start - first.start)
            let big = min(1, max((last.end - last.start - 0.45) / 0.7, span / 0.8))
            let p = (time - first.start) / (duration.base + span + duration.extra * big)
            if p < 1 {
                result.append(SignMove(first: first, last: last, current: current, p: CGFloat(p), big: CGFloat(big)))
            }
            i += 1
        }
        return Array(result.suffix(theme == 16 ? 9 : 2))
    }

    private func signEase(_ p: CGFloat) -> CGFloat {
        let k = min(1, max(0, p))
        return k * k * (3 - 2 * k)
    }

    // Bare lettering has no adjustable plate behind it. If the ground is
    // already close to the contrast floor, keep that exact surface for proof.
    private func signBare(next: Bool) -> Tone {
        let color = tone(on: inks.ground, next: next)
        guard color.ground != inks.ground else { return color }
        return Tone(inks: inks, surface: inks.ground, signal: inks.sig, route: false, next: next, plainSignal: true)
    }

    private func signSignal(on ground: Ink) -> Ink {
        inks.sig.contrast(with: ground) >= 1.5 ? inks.sig : tone(on: ground, next: false).full
    }

    private func signBar(_ cg: CGContext, _ a: CGFloat, _ b: CGFloat, _ y: CGFloat, _ h: CGFloat) {
        guard b - a > 0.5 else { return }
        cg.fill(CGRect(x: a, y: y - h / 2, width: b - a, height: h))
    }

    private func signDot(_ cg: CGContext, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
        cg.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }

    /// Intersect the exclusions separately: adjacent Japanese words can have
    /// overlapping margins; a single even-odd mask would reopen their overlap.
    private func signClearance(_ cg: CGContext, in area: CGRect) {
        cg.clip(to: area)
        for row in layout.rows {
            let m = row.size * 0.10
            for word in row.words {
                var rect = word.frame.insetBy(dx: -m, dy: -m)
                rect.size.height += 0.2 * m
                guard rect.intersects(area) else { continue }
                cg.addRect(area)
                cg.addPath(CGPath(roundedRect: rect, cornerWidth: m, cornerHeight: m, transform: nil))
                cg.clip(using: .evenOdd)
            }
        }
    }

    /// Print the two inks against their actual surfaces. The growing edge
    /// steps around a reading in the air above the main letters, never through
    /// its strokes. Both impressions use the exact same baseline and weights.
    private func signWipe(_ cg: CGContext, row: Row, word: Word, time: Double, plate: CGRect,
                          width: CGFloat, radius: CGFloat = 0, base: Tone, reversed: Tone) {
        let partial = width < plate.width
        // Pixel ends above the trace. Leave any earlier subpart's rule in
        // the ground's ink even once the moving block has filled the word.
        let trace = theme == 12 && word.group.parts.contains { ($0.beat?.end ?? .infinity) <= time }
        if partial || trace {
            paint(cg, row: row, word: word, tone: base, time: time, underline: theme != 2)
        }
        cg.saveGState()
        if trace { cg.clip(to: plate) }
        if partial {
            let x = plate.minX + width
            let reading = word.notes.reduce(CGRect.null) { $0.union($1) }
            let margin = row.size * 0.06
            if !reading.isNull, x > reading.minX - margin, x < reading.maxX + margin {
                let topEdge = x < reading.midX ? reading.minX - margin : reading.maxX + margin
                let y = (reading.maxY + row.inkTop) / 2
                cg.addRect(CGRect(x: plate.minX, y: plate.minY, width: max(0, topEdge - plate.minX), height: y - plate.minY))
                cg.addRect(CGRect(x: plate.minX, y: y, width: width, height: plate.maxY - y))
                cg.clip()
            } else {
                cg.clip(to: CGRect(x: plate.minX, y: plate.minY, width: width, height: plate.height))
            }
        }
        cg.setFillColor(reversed.live.uiColor.cgColor)
        if radius > 0 {
            cg.addPath(CGPath(roundedRect: plate, cornerWidth: radius, cornerHeight: radius, transform: nil))
            cg.fillPath()
        } else {
            cg.fill(plate)
        }
        paint(cg, row: row, word: word, tone: reversed, time: time, underline: theme != 2)
        cg.restoreGState()
    }

    // MARK: - 2 · Trail

    private func trailBand(_ cg: CGContext, row: Row, time: Double, moves: [SignMove]) {
        let s = row.size, zone = row.zone
        let band = CGRect(x: zone.minX, y: row.top - 0.2 * s, width: zone.width, height: row.bottom - row.top + 0.4 * s)
        func boundary(_ i: Int) -> CGFloat {
            if i == 0 { return zone.minX }
            if i == row.words.count { return zone.maxX }
            return (row.words[i - 1].frame.maxX + row.words[i].frame.minX) / 2
        }
        let color = tone(on: row.next ? inks.t1 : inks.t2, signal: signSignal(on: inks.t2), next: row.next)
        let waiting = signBare(next: false)
        let whole = row.next || (!quiet && !layout.firstTimed)
        cg.setFillColor(color.ground.uiColor.cgColor)
        if whole { cg.fill(band) }
        for (i, word) in row.words.enumerated() {
            let active = lit(word, row: row, time: time)
            let filled = active || sung(word, row: row, time: time)
            let x = boundary(i)
            let segment = CGRect(x: x, y: band.minY, width: boundary(i + 1) - x, height: band.height)
            if filled && !whole {
                cg.setFillColor(color.ground.uiColor.cgColor)
                cg.fill(segment)
            }
            if active, let start = word.group.start {
                let progress = signsMoving ? Self.out(CGFloat((time - start + 0.03) / 0.15)) : 1
                signWipe(cg, row: row, word: word, time: time, plate: segment, width: segment.width * progress,
                         base: tone(on: color.ground, next: false), reversed: color)
            } else {
                paint(cg, row: row, word: word, tone: filled || whole ? color : waiting, time: time, underline: false)
            }
        }
        cg.setFillColor(signSignal(on: inks.ground).uiColor.cgColor)
        let thickness = s * 0.085
        for move in moves where move.first.row == row.index {
            let left = boundary(move.first.index)
            let right = boundary((move.last.row == row.index ? move.last.index : move.first.index) + 1)
            let head = Self.out(move.p * 1.1), tail = signEase(move.p * 1.5 - 0.5)
            let forward = zone.maxX + 9 - left, backward = right - zone.minX + 9
            signBar(cg, left + forward * tail, left + forward * head, band.minY - thickness, thickness)
            signBar(cg, right - backward * head, right - backward * tail, band.maxY + thickness, thickness)
        }
    }

    // MARK: - 12 · Pixel

    /// A single 32 × 32 separation follows the jacket through line changes.
    /// Keep only its five-level screen, not a strong reference to the image.
    @MainActor private final class PixelScreen {
        private static var last: PixelScreen?
        private weak var source: UIImage?
        let tiles: [Int]?
        let focus: CGPoint

        static func screen(_ image: UIImage?) -> PixelScreen? {
            guard let image else { return nil }
            if let last, last.source === image { return last }
            last = PixelScreen(image)
            return last
        }

        private init?(_ image: UIImage) {
            let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                                         space: space, bitmapInfo: format),
                  let pixels = bitmap.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
            bitmap.translateBy(x: 0, y: 32)
            bitmap.scaleBy(x: 1, y: -1)
            bitmap.interpolationQuality = .high
            UIGraphicsPushContext(bitmap)
            image.draw(in: CGRect(x: 0, y: 0, width: 32, height: 32))
            UIGraphicsPopContext()
            var levels = [Int](), x = 0, y = 0, weight = 0
            withExtendedLifetime(bitmap) {
                for i in 0..<1024 {
                    let p = pixels[i]
                    let red = Int((p >> 16) & 255), green = Int((p >> 8) & 255), blue = Int(p & 255)
                    levels.append((8 * red + 9 * green + 3 * blue) / 20)
                    let chroma = max(red, green, blue) - min(red, green, blue)
                    x += (i % 32) * chroma
                    y += (i / 32) * chroma
                    weight += chroma
                }
            }
            let sorted = levels.sorted(), lo = sorted[30], hi = sorted[993]
            tiles = hi > lo ? levels.map { min(4, max(0, ($0 - lo) * 5 / (hi - lo + 1))) } : nil
            focus = weight == 0 ? CGPoint(x: 16, y: 13) : CGPoint(x: CGFloat(x) / CGFloat(weight), y: CGFloat(y) / CGFloat(weight))
            source = image
        }
    }

    private func pixelField(_ cg: CGContext, bounds: CGRect, moves: [SignMove]) {
        let screen = PixelScreen.screen(picture)
        let focus = screen?.focus ?? CGPoint(x: 16, y: 12.8)
        let unit = max(1, (min(bounds.width, bounds.height) / 17).rounded())
        let nx = Int(ceil(bounds.width / unit)), ny = Int(ceil(bounds.height / unit))
        let offsetX = max(0, Int((focus.x - CGFloat(nx) * 0.62).rounded()))
        let offsetY = max(0, min(32 - ny, Int((focus.y - CGFloat(ny) * 0.5).rounded())))
        let light = inks.groundRole == .paper ? inks.ground : inks.paper
        let bright = inks.groundRole == .hot ? light.mixed(with: inks.hot, amount: 0.15) : inks.hot
        let colors = [inks.dark, inks.deep, inks.mid, bright, light]
        let paints = colors.map { $0.mixed(with: inks.ground, amount: 0.25).uiColor.cgColor }
        let reserve = layout.rows.flatMap { row in
            row.words.map { $0.frame.insetBy(dx: -0.30 * row.size, dy: -0.26 * row.size) }
        }
        cg.saveGState()
        cg.setShouldAntialias(false)
        for j in 0..<ny {
            for i in 0..<nx {
                let seed = sin(Double(i * 31 + j * 17 + 5) * 127.1 + 311.7) * 43758.5453
                guard seed - floor(seed) <= Double(i) / Double(nx) * 1.9 - 0.55 else { continue }
                let tile = CGRect(x: bounds.minX + CGFloat(i) * unit, y: bounds.maxY - CGFloat(ny - j) * unit,
                                  width: unit, height: unit)
                guard !reserve.contains(where: { $0.intersects(tile) }) else { continue }
                if layout.book, !layout.rows.contains(where: { $0.zone.minX <= tile.minX && $0.zone.maxX >= tile.maxX }) { continue }
                let x = min(31, offsetX + i), y = min(31, offsetY + j)
                let disc = (x - 15) * (x - 15) + (y - 13) * (y - 13) < 60
                let index = screen?.tiles?[y * 32 + x] ?? (disc ? 3 : (y > 20 ? 1 : 0))
                if colors[index] != inks.ground {
                    cg.setFillColor(paints[index])
                    cg.fill(tile)
                }
            }
        }
        cg.restoreGState()
        let signal = signSignal(on: inks.ground)
        let trail = inks.ground.mixed(with: inks.ink, amount: 0.34)
        for move in moves {
            let row = layout.rows[move.current.row]
            let block = pixelBlock(row, row.words[move.current.index])
            let u = max(4, (row.size * 0.13).rounded())
            let phase = min(3, Int(move.p * 4))
            let outer = CGFloat(phase) * u
            let area = block.insetBy(dx: -4 * u, dy: -4 * u).intersection(row.zone)
            cg.saveGState()
            signClearance(cg, in: area)
            for k in 0...min(phase, 2) where phase < 3 || k > 0 {
                let d = outer - CGFloat(k) * u
                cg.setFillColor((k == 0 ? signal : trail).uiColor.cgColor)
                for x in [block.minX - u - d, block.maxX + d] {
                    for y in [block.minY - u - d, block.maxY + d] {
                        cg.fill(CGRect(x: x, y: y, width: u, height: u))
                    }
                }
            }
            let middle = (block.midX / u).rounded() * u
            cg.setFillColor(signal.uiColor.cgColor)
            for x in [middle - 2 * u, middle + 2 * u] {
                for y in [block.minY - u - outer, block.maxY + outer] {
                    cg.fill(CGRect(x: x, y: y, width: u, height: u))
                }
            }
            cg.restoreGState()
        }
    }

    private func pixelBlock(_ row: Row, _ word: Word) -> CGRect {
        word.frame.insetBy(dx: -row.size * 0.06, dy: -row.size * 0.08)
    }

    private func pixelWords(_ cg: CGContext, row: Row, time: Double) {
        let base = signBare(next: row.next)
        for word in row.words {
            if lit(word, row: row, time: time), let start = word.group.start {
                let block = pixelBlock(row, word)
                let step = signsMoving ? min(4, 1 + floor((time - start + 0.01) / 0.03)) : 4
                let reverse = tone(on: inks.ground, signal: signSignal(on: inks.ground), next: false)
                signWipe(cg, row: row, word: word, time: time, plate: block,
                         width: block.width * CGFloat(step) / 4, base: base, reversed: reverse)
            } else {
                paint(cg, row: row, word: word, tone: base, time: time)
            }
        }
    }

    // MARK: - 16 · Beads

    private func stringBeads(_ cg: CGContext, row: Row, time: Double, moves: [SignMove]) {
        guard let first = row.words.first, let last = row.words.last else { return }
        let s = row.size, zone = row.zone
        let top = row.words.map(\.frame.minY).min() ?? row.top
        let height = row.bottom - top + 0.32 * s, y = (top + row.bottom) / 2
        let string = row.next ? inks.t2 : inks.ground.mixed(with: inks.ink, amount: 0.4)
        cg.setFillColor(string.uiColor.cgColor)
        signBar(cg, zone.minX, zone.maxX, y, 0.04 * s)
        let bead = inks.groundRole == .paper ? inks.ground.mixed(with: inks.hot, amount: 0.3) : inks.t2
        let ground = row.next ? bead.mixed(with: inks.ground, amount: 0.5) : bead
        let signal = signSignal(on: ground)
        let normal = tone(on: ground, signal: signal, next: row.next)
        let played = tone(on: normal.washed, signal: signal, next: row.next)
        for word in row.words {
            let color = sung(word, row: row, time: time) ? played : normal
            let fill = lit(word, row: row, time: time) ? normal.live : color.ground
            let width = max(word.frame.width + 0.6 * s, min(height, word.frame.width + 0.78 * s))
            let box = CGRect(x: word.frame.midX - width / 2, y: y - height / 2, width: width, height: height)
            // With a tall reading, ease the corners just enough to enclose
            // even the top-left stroke of an annotation flush with its base.
            let dx = (width - word.frame.width) / 2, dy = 0.16 * s
            let radius = min(height / 2, width / 2, dx + dy + sqrt(2 * dx * dy))
            let alpha = opacity(word, row: row, time: time)
            cg.setFillColor(inks.ground.mixed(with: fill, amount: Double(alpha)).uiColor.cgColor)
            cg.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
            cg.fillPath()
            paint(cg, row: row, word: word, tone: color, time: time)
        }
        guard !row.next else { return }
        let radius = s * 0.13
        var x0 = max(zone.minX + radius * 1.6, first.frame.minX - 0.62 * s)
        var x1 = min(zone.maxX - radius * 1.6, last.frame.maxX + 0.62 * s)
        if let move = moves.last(where: { $0.first.row == row.index }) {
            let swing = sin(.pi * move.p) * (1 - 0.35 * move.p) * s * (0.75 + 0.5 * move.big)
            if row.words[move.first.index].group.index.isMultiple(of: 2) {
                x1 += min(swing, zone.maxX + radius - x1)
            } else {
                x0 -= min(swing, x0 - zone.minX + radius)
            }
        }
        cg.setFillColor(signSignal(on: inks.ground).uiColor.cgColor)
        for x in [x0, x1] {
            cg.saveGState()
            signClearance(cg, in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            signDot(cg, x, y, radius)
            cg.restoreGState()
        }
    }

    // MARK: - 17 · Piano Roll

    private func rollGrid(_ cg: CGContext, bounds: CGRect) {
        let spacing = min(bounds.width, bounds.height) / 9
        cg.setFillColor(inks.t1.uiColor.cgColor)
        var x = bounds.minX + spacing
        while x < bounds.maxX {
            cg.fill(CGRect(x: x, y: bounds.minY, width: 1.5, height: bounds.height))
            x += spacing
        }
    }

    private func rollNotes(_ cg: CGContext, row: Row, time: Double) {
        let rows = layout.rows, i = row.index, s = row.size
        let previous = i > 0 && rows[i - 1].zone == row.zone ? rows[i - 1] : nil
        let following = i + 1 < rows.count && rows[i + 1].zone == row.zone ? rows[i + 1] : nil
        let y0 = previous.map { ($0.bottom + row.top) / 2 } ?? row.zone.minY
        let y1 = following.map { (row.bottom + $0.top) / 2 } ?? row.zone.maxY
        let floor = following.map { next in
            (next.words.contains(where: { !$0.notes.isEmpty }) ? next.top : next.inkTop) - next.size * 0.10
        } ?? row.zone.maxY
        let color = tone(on: row.next ? inks.t1 : inks.t2, signal: signSignal(on: inks.t2), next: row.next)
        let glow = inks.sig.contrast(with: inks.ground) >= 3.6 ? inks.sig : inks.now
        for word in row.words {
            let note = CGRect(x: word.frame.minX - s * 0.1, y: row.top - s * 0.13,
                              width: word.frame.width + s * 0.2, height: row.bottom - row.top + s * 0.28)
            let radius = min(14, note.height * 0.14)
            let alpha = opacity(word, row: row, time: time)
            cg.setFillColor(inks.ground.mixed(with: color.ground, amount: Double(alpha)).uiColor.cgColor)
            cg.addPath(CGPath(roundedRect: note, cornerWidth: radius, cornerHeight: radius, transform: nil))
            cg.fillPath()
            let age = time - (word.group.start ?? .infinity)
            let duration = (word.group.end ?? 0) - (word.group.start ?? 0)
            let progress = signsMoving ? CGFloat(min(1, max(0, (age + 0.04) / max(0.12, duration * 0.92)))) : 1
            let active = lit(word, row: row, time: time)
            let initial = min(note.width * 0.30, s * 0.35)
            let width = initial + (note.width - initial) * progress
            if active {
                signWipe(cg, row: row, word: word, time: time, plate: note, width: width, radius: radius,
                         base: tone(on: color.ground, next: false), reversed: color)
            } else {
                paint(cg, row: row, word: word, tone: color, time: time)
            }
            guard signsMoving, !row.next, age >= 0, age < duration + 0.26 else { continue }
            cg.setFillColor(glow.uiColor.cgColor)
            if active {
                let head = CGRect(x: note.minX + width - 1.5, y: y0, width: 3, height: y1 - y0)
                cg.saveGState()
                signClearance(cg, in: head)
                cg.fill(head)
                cg.restoreGState()
            }
            let top = row.bottom + 0.22 * s
            let count = min(3, Int((floor - top) / (s * 0.12)))
            guard count > 0 else { continue }
            let tail = signEase(CGFloat((age - duration) / 0.26))
            cg.saveGState()
            signClearance(cg, in: CGRect(x: note.minX, y: top, width: note.width, height: 0.36 * s))
            let offsets: [CGFloat] = [0.12, 0.34, 0.02]
            let lengths: [CGFloat] = [0.50, 0.58, 0.74]
            for k in 0..<count {
                let position = (k + word.group.index) % 3
                let start = note.minX + note.width * offsets[position]
                let length = note.width * lengths[position]
                let pitch = CGFloat((2 * k + word.group.index) % 3)
                signBar(cg, start + length * tail, start + length * progress, top + s * (0.045 + 0.12 * pitch), 0.07 * s)
            }
            cg.restoreGState()
        }
    }

    // MARK: - 18 · Road

    private var roadGrounds: (road: Ink, land: Ink) {
        let road = inks.groundRole == .paper || inks.groundRole == .night ? inks.deep : inks.dark
        let land: Ink = switch inks.groundRole {
        case .mid: inks.deep
        case .deep: inks.dark.mixed(with: inks.deep, amount: 0.5)
        case .hot: inks.deep.mixed(with: inks.dark, amount: 0.4)
        default: inks.dark
        }
        return (road, land)
    }

    private func highway(_ cg: CGContext, bounds: CGRect, moves: [SignMove]) {
        let (road, land) = roadGrounds
        let h = bounds.height, vanishingY = bounds.minY - h * 0.5
        func at(_ lane: CGFloat, _ y: CGFloat) -> CGFloat {
            bounds.midX + lane * bounds.width * 0.5 * (y - vanishingY) / (bounds.maxY - vanishingY)
        }
        func strip(_ center: CGFloat, _ radius: CGFloat, _ y0: CGFloat, _ y1: CGFloat) {
            cg.move(to: CGPoint(x: at(center - radius, y0), y: y0))
            cg.addLine(to: CGPoint(x: at(center + radius, y0), y: y0))
            cg.addLine(to: CGPoint(x: at(center + radius, y1), y: y1))
            cg.addLine(to: CGPoint(x: at(center - radius, y1), y: y1))
            cg.closePath()
            cg.fillPath()
        }
        cg.setFillColor(land.uiColor.cgColor)
        cg.fill(bounds)
        cg.setFillColor(road.uiColor.cgColor)
        strip(0, 1.02, bounds.minY, bounds.maxY)
        let rows = layout.rows.sorted { $0.top < $1.top }
        cg.setFillColor(inks.hot.uiColor.cgColor)
        for lane: CGFloat in [-0.965, 0.965] {
            var y = bounds.minY
            for row in rows {
                guard let first = row.words.first, let last = row.words.last else { continue }
                let a = row.top - 0.14 * row.size, b = row.bottom + 0.2 * row.size
                let x0 = at(lane, a), x1 = at(lane, b)
                guard max(x0, x1) > first.frame.minX - 0.3 * row.size,
                      min(x0, x1) < last.frame.maxX + 0.3 * row.size else { continue }
                if a - y > 4 { strip(lane, 0.009, y, a) }
                y = max(y, b)
            }
            if bounds.maxY - y > 4 { strip(lane, 0.009, y, bounds.maxY) }
        }
        var gaps = [(CGFloat, CGFloat)]()
        if !layout.book {
            var top = bounds.minY
            for row in rows {
                if row.top - top > 14 { gaps.append((top, row.top)) }
                top = row.bottom
            }
            if bounds.maxY - top > 14 { gaps.append((top, bounds.maxY)) }
            // The shoulders already skip whole occupied rows. Only the
            // narrow centre lane needs a cutout for the moving marks.
            cg.saveGState()
            let lane = CGRect(x: bounds.midX - bounds.width * 0.01, y: bounds.minY,
                              width: bounds.width * 0.02, height: h)
            signClearance(cg, in: lane)
            cg.setFillColor(road.mixed(with: inks.paper, amount: 0.3).uiColor.cgColor)
            for (a, b) in gaps {
                let inset = (b - a) * 0.24
                strip(0, 0.011, a + inset, b - inset)
            }
            cg.setFillColor(inks.paper.uiColor.cgColor)
            let n = CGFloat(gaps.count)
            for move in moves {
                for (i, gap) in gaps.enumerated() {
                    let (a, b) = gap
                    let u = move.p * 1.5 * n - CGFloat(i) * 0.45 * n / max(1, n - 1)
                    let length = (b - a) * 0.52
                    let edge = a + (b - a + length) * signEase(u)
                    let y0 = max(a + 3, edge - length), y1 = min(b - 3, edge)
                    if y1 - y0 > 2 && u < 1 { strip(0, 0.022 * 0.62, y0, y1) }
                }
            }
            cg.restoreGState()
        }
        cg.setFillColor(inks.paper.uiColor.cgColor)
        for move in moves {
            let p = move.p, count = 3 + Int((2 * move.big).rounded())
            for lane: CGFloat in [-0.72, 0.72] {
                for k in 0..<count {
                    let u = min(1, max(0, CGFloat(k) / CGFloat(count) + p * 1.15 - 0.12))
                    let y0 = bounds.minY + h * u * u
                    let y1 = min(bounds.maxY, y0 + h * (0.05 + 0.26 * u * u) * (1 - p * 0.6))
                    guard u > 0, y1 > y0 + 1 else { continue }
                    let x0 = at(lane, y0), x1 = at(lane, y1)
                    let busy = rows.contains { row in
                        guard let first = row.words.first, let last = row.words.last else { return false }
                        let q = row.size * 0.16
                        return y1 > row.top - q && y0 < row.bottom + q * 1.4 &&
                            max(x0, x1) > first.frame.minX - q * 2 && min(x0, x1) < last.frame.maxX + q * 2
                    }
                    if !busy { strip(lane, 0.022 * (1 - p * p * p * p), y0, y1) }
                }
            }
        }
    }

    /// Use the actual side bearings of both cuts to taper the sign, leaving
    /// room even when a reading is wider than its base or kana has no gap.
    private func roadInk(_ word: Word, size: CGFloat) -> CGRect {
        var bounds = word.notes.reduce(CGRect.null) { $0.union($1) }
        for part in word.group.parts {
            let glyphs = part.plain.bounds.union(part.bold.bounds)
            let x = word.baseX + size * (part.x + glyphs.minX / PosterPairText.em)
            let width = size * glyphs.width / PosterPairText.em
            bounds = bounds.union(CGRect(x: x, y: word.frame.minY, width: width, height: word.frame.height))
        }
        return bounds.isNull ? word.frame : bounds
    }

    private func roadSigns(_ cg: CGContext, row: Row, time: Double) {
        let (road, land) = roadGrounds
        // Both surfaces are dark. Proof all unplated words on the brighter
        // of the two, including those that straddle a shoulder.
        let surface = road.contrast(with: .blackPoint) > land.contrast(with: .blackPoint) ? road : land
        let color = tone(on: surface, signal: inks.hot, next: row.next)
        let s = row.size
        for (i, word) in row.words.enumerated() where lit(word, row: row, time: time) {
            let box = word.frame.insetBy(dx: -0.10 * s, dy: -0.10 * s)
            let flare = box.height * 0.08
            let ink = roadInk(word, size: s)
            let topLeft = min(box.minX + flare, ink.minX - s * 0.06)
            let topRight = max(box.maxX - flare, ink.maxX + s * 0.06)
            var left = box.minX - flare, right = box.maxX + flare
            if i > 0 { left = max(left, roadInk(row.words[i - 1], size: s).maxX + 0.02 * s) }
            if i + 1 < row.words.count { right = min(right, roadInk(row.words[i + 1], size: s).minX - 0.02 * s) }
            cg.setFillColor(color.live.uiColor.cgColor)
            cg.move(to: CGPoint(x: topLeft, y: box.minY))
            cg.addLine(to: CGPoint(x: topRight, y: box.minY))
            cg.addLine(to: CGPoint(x: right, y: box.maxY))
            cg.addLine(to: CGPoint(x: left, y: box.maxY))
            cg.closePath()
            cg.fillPath()
        }
        for word in row.words { paint(cg, row: row, word: word, tone: color, time: time) }
    }

    // MARK: - 22 · Matchbox

    private func matchFrame(_ cg: CGContext, bounds: CGRect) {
        cg.setStrokeColor(inks.ink.uiColor.cgColor)
        cg.setFillColor(inks.ink.uiColor.cgColor)
        var previous: CGRect?
        for row in layout.rows where previous != row.zone {
            previous = row.zone
            // Undo the typesetter's 8.5% inset on each side. One frame on
            // each page of a book, never a rule across the hinge.
            let pad = min(row.box.width, row.box.height) * 0.085 / 0.83
            let frame = row.box.insetBy(dx: -pad, dy: -pad).intersection(row.zone.insetBy(dx: 6, dy: 4))
            let side = min(frame.width, frame.height)
            let weight = max(4, side * 0.016), radius = side * 0.07
            guard !frame.isEmpty, side > weight * 6 else { continue }
            cg.saveGState()
            let insetToRule = weight * 2.1 + 1
            let safe = frame.insetBy(dx: insetToRule, dy: insetToRule)
            if layout.rows.contains(where: { r in
                let m = r.size * 0.1
                return r.zone == row.zone && r.words.contains { !safe.contains($0.frame.insetBy(dx: -m, dy: -m)) }
            }) {
                signClearance(cg, in: frame)
            }
            for inset in [weight / 2, weight * 2.1] {
                let r = frame.insetBy(dx: inset, dy: inset)
                cg.setLineWidth(inset < weight ? weight : 1.25)
                cg.move(to: CGPoint(x: r.minX + radius, y: r.minY))
                cg.addArc(center: CGPoint(x: r.maxX, y: r.minY), radius: radius, startAngle: .pi, endAngle: .pi / 2, clockwise: true)
                cg.addArc(center: CGPoint(x: r.maxX, y: r.maxY), radius: radius, startAngle: -.pi / 2, endAngle: -.pi, clockwise: true)
                cg.addArc(center: CGPoint(x: r.minX, y: r.maxY), radius: radius, startAngle: 0, endAngle: -.pi / 2, clockwise: true)
                cg.addArc(center: CGPoint(x: r.minX, y: r.minY), radius: radius, startAngle: .pi / 2, endAngle: 0, clockwise: true)
                cg.closePath()
                cg.strokePath()
            }
            cg.restoreGState()
        }
        guard !layout.book, let last = layout.rows.last(where: { !$0.next }), let next = layout.rows.first(where: \.next) else { return }
        let y = (last.bottom + next.top) / 2 + last.size * 0.08, box = last.box
        let radius = min(bounds.width, bounds.height) * 0.011
        for f: CGFloat in [0.1, 0.58] {
            let start = box.minX + box.width * f
            signBar(cg, start, start + box.width * 0.32, y, 1.25)
        }
        for j: CGFloat in [-1, 0, 1] { signDot(cg, box.midX + j * 3.6 * radius, y, radius) }
    }

    private func matchCenter(_ word: Word, row: Row, time: Double) -> CGFloat {
        let parts = word.group.parts
        guard let beat = parts.lazy.compactMap(\.beat).first(where: { $0.start <= time && time < $0.end }),
              beat.start != word.group.start,
              let first = parts.first(where: { $0.beat == beat }), let last = parts.last(where: { $0.beat == beat })
        else { return word.frame.midX }
        return word.baseX + (first.x + last.x + last.width) * row.size / 2
    }

    private func matchStrikes(_ cg: CGContext, row: Row, time: Double, moves: [SignMove]) {
        let s = row.size, y = row.bottom + row.size * 0.15
        let color = signBare(next: row.next)
        let signal = signSignal(on: inks.ground)
        cg.setFillColor(signal.uiColor.cgColor)
        for move in moves where move.current.row == row.index {
            let x = matchCenter(row.words[move.current.index], row: row, time: time)
            var limit = row.zone.maxY
            if row.index + 1 < layout.rows.count {
                let next = layout.rows[row.index + 1]
                if next.zone == row.zone {
                    limit = (next.words.contains(where: { !$0.notes.isEmpty }) ? next.top : next.inkTop) - 0.1 * next.size
                    if next.next && !layout.book { limit = min(limit, (row.bottom + next.top) / 2 + 0.02 * s) }
                }
            }
            let head = Self.out(move.p * 1.3), tail = signEase(move.p * 1.6 - 0.6)
            for i in 0..<9 {
                let angle = CGFloat.pi * (0.06 + 0.88 * CGFloat(i) / 8)
                let dx = cos(angle), dy = sin(angle)
                let reach = s * (i.isMultiple(of: 2) ? 0.85 : 1.25) * (1 + 0.4 * move.big)
                let length = min(reach, (limit - y - s * 0.04) / max(0.12, dy))
                let a = 0.24 * s + (length - 0.24 * s) * tail
                let b = 0.24 * s + (length - 0.24 * s) * head
                guard length > 0.34 * s, b - a > 2 else { continue }
                let w = 0.035 * s * (1 - 0.5 * tail)
                cg.move(to: CGPoint(x: x + dx * b, y: y + dy * b))
                cg.addLine(to: CGPoint(x: x + dx * a - dy * w, y: y + dy * a + dx * w))
                cg.addLine(to: CGPoint(x: x + dx * a + dy * w, y: y + dy * a - dx * w))
                cg.closePath()
            }
            cg.fillPath()
        }
        for word in row.words {
            if lit(word, row: row, time: time), let start = word.group.start {
                let x = matchCenter(word, row: row, time: time)
                let settle = signsMoving ? 0.72 + 0.28 * Self.out(CGFloat((time - start + 0.02) / 0.12)) : 1
                let g = s * 0.13 * settle
                cg.setFillColor(signal.uiColor.cgColor)
                if x - 2 * g - word.frame.minX > 2 { signBar(cg, word.frame.minX, x - 2 * g, y, s * 0.07) }
                if word.frame.maxX - x - 2 * g > 2 { signBar(cg, x + 2 * g, word.frame.maxX, y, s * 0.07) }
                cg.move(to: CGPoint(x: x - 1.5 * g, y: y))
                cg.addLine(to: CGPoint(x: x, y: y - g))
                cg.addLine(to: CGPoint(x: x + 1.5 * g, y: y))
                cg.addLine(to: CGPoint(x: x, y: y + g))
                cg.closePath()
                cg.fillPath()
            }
            paint(cg, row: row, word: word, tone: color, time: time)
        }
    }
}
