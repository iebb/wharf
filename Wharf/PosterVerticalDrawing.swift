import UIKit

extension PosterVertical {
    typealias Ink = PosterPairDrawing.Ink

    /// One source occurrence can have several printed stems (ruby, suffix,
    /// column break). Spend its distance once, in reading order. Neither the
    /// reading rail nor empty squares between stems consume any of it.
    struct Stroke {
        struct Segment {
            let frame: CGRect
            let depth: CGFloat? // nil: steady marker; zero: exact onset
        }
        let beat: PosterPairText.Beat
        let segments: [Segment]

        init(beat: PosterPairText.Beat, frames: [CGRect], fraction: CGFloat?) {
            self.beat = beat
            let length = frames.reduce(CGFloat.zero) { $0 + $1.height }
            var offset: CGFloat = 0
            segments = frames.map { frame in
                let depth = fraction.map { min(frame.height, max(0, $0 * length - offset)) }
                offset += frame.height
                return Segment(frame: frame, depth: depth)
            }
        }
    }

    private func current(at time: Double, drawing: PosterPairDrawing) -> Bool {
        guard !drawing.quiet, time.isFinite, let start = drawing.page.current?.time else { return false }
        return start <= time && time < (drawing.page.next?.time ?? .infinity)
    }

    func stroke(at time: Double, drawing: PosterPairDrawing) -> Stroke? {
        guard firstTimed, current(at: time, drawing: drawing) else { return nil }
        var chosen: PosterPairText.Beat?
        var frames = [CGRect]()
        for column in columns where !column.next {
            for word in column.words {
                for part in word.parts {
                    guard let beat = part.beat, beat.start.isFinite, beat.end.isFinite,
                          beat.start <= time, time < beat.end, chosen == nil || chosen == beat else { continue }
                    chosen = beat
                    // A reading splits the typesetting, not the outline.
                    let box = part.frame
                    if let last = frames.last, last.minX == box.minX, abs(last.maxY - box.minY) < 0.001 {
                        frames[frames.count - 1] = last.union(box)
                    } else {
                        frames.append(box)
                    }
                }
            }
        }
        guard let chosen else { return nil }
        return Stroke(beat: chosen, frames: frames, fraction: drawing.progress(chosen, at: time))
    }

    func draw(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing, time: Double) {
        cg.saveGState()
        cg.clip(to: bounds)
        defer { cg.restoreGState() }
        let inks = drawing.inks
        let live = stroke(at: time, drawing: drawing)
        let surface: Ink
        var proof = inks.t2
        let steadyType = drawing.steadyType || (style == .noren && drawing.outline)
        func completed(_ part: Part) -> Bool {
            guard !steadyType, let beat = part.beat else { return false }
            return beat.start.isFinite && beat.end.isFinite && beat.start < beat.end && beat.end <= time
        }
        switch style {
        case .noren:
            drawCloths(cg, inks: inks)
            surface = inks.t2
        case .manuscript:
            // Horizontal manuscript rows and the footer print in drawGrid.
            guard !columns.isEmpty else {
                drawGrid(cg, bounds: bounds, drawing: drawing, time: time)
                return
            }
            let paper = manuscriptPaper(inks)
            surface = paper.tint
            if grid != nil { proof = paper.proof }
            cg.setFillColor(inks.t1.uiColor.cgColor)
            for column in columns where !column.next {
                for word in column.words {
                    for part in word.parts where completed(part) { cg.fill(squares(part.frame)) }
                }
            }
        case .front:
            frontPage(cg, drawing: drawing)
            // Proof the same low wash from the first moving frame. A still
            // cue keeps the original masthead tick and its original ink.
            surface = live?.segments.first?.depth == nil ? inks.ground : manuscriptPaper(inks).tint
        }
        if style != .noren {
            if let live {
                cg.setFillColor(surface.uiColor.cgColor)
                for segment in live.segments {
                    guard let depth = segment.depth, depth > 0 else { continue }
                    var box = style == .front ? frontFrame(segment.frame) : squares(segment.frame)
                    box.size.height = depth
                    cg.fill(box)
                }
            }
            if style == .manuscript { drawGrid(cg, bounds: bounds, drawing: drawing, time: time) }
        }
        let base = drawing.tone(on: proof, next: false)
        let preview = drawing.tone(on: proof, next: true)
        let preferred = style == .manuscript && grid != nil ? base.onLive : inks.sig
        let mark = drawing.printMark(preferred, on: [inks.ground, inks.t2, surface, proof])
        cg.setFillColor(mark.uiColor.cgColor)
        cg.setStrokeColor(mark.uiColor.cgColor)
        if let live, live.segments.count == 1, let box = live.segments.first?.frame,
           let range = drawing.dashRange(from: box.minY, length: box.height) {
            // Follow the stem from top to bottom. The reading is on the right;
            // use only the existing left rail, without shifting the characters.
            let edge = max(2.5, box.width * 0.06)
            let x = style == .manuscript ? squares(box).minX : box.minX - box.width * 0.11 - edge / 2
            cg.setFillColor(drawing.printMark(base.full, on: [inks.ground, inks.t2, surface, proof]).uiColor.cgColor)
            cg.fill(CGRect(x: x, y: range.lowerBound, width: edge, height: range.upperBound - range.lowerBound))
        } else if let live, style == .noren {
            for segment in live.segments { traceCloth(cg, segment: segment, tint: surface) }
        } else if let live {
            for (i, segment) in live.segments.enumerated() {
                trace(cg, frame: segment.frame, first: i == 0, depth: segment.depth)
            }
        } else if !firstTimed, current(at: time, drawing: drawing),
                  let first = columns.first(where: { !$0.next })?.words.first?.parts.first?.letters.first {
            // Only one steady line cue. Mark the head of the column, never
            // put a word-shaped box or timed fill on a line-only lyric.
            if style == .manuscript {
                let box = squares(first.frame)
                cg.fill(CGRect(x: box.minX, y: box.minY, width: box.width, height: min(4, box.width * 0.055)))
            } else {
                trace(cg, frame: first.frame, first: true, depth: nil)
            }
        }
        for column in columns where !column.next || drawing.exit == nil {
            let tone = column.next ? preview : base
            for word in column.words {
                // Only the single complete setting of the word (including
                // readings) takes the preview opacity. The print stays put.
                let alpha = column.next ? drawing.reveal?.opacity(word.group.index, at: time) ?? 1 : 1
                guard alpha > 0 else { continue }
                if alpha < 1 { cg.saveGState(); cg.setAlpha(alpha) }
                for part in word.parts {
                    let active = !steadyType && !column.next && live != nil && live?.beat == part.beat
                    let done = !column.next && completed(part)
                    let color = active ? mark : (done ? tone.sung : tone.waiting)
                    cg.setFillColor(color.uiColor.cgColor)
                    for letter in part.letters { glyph(cg, letter, heavy: active) }
                    for note in part.notes { glyph(cg, note, heavy: active) }
                    if done && style == .front { sungRule(cg, frame: part.frame) }
                }
                if alpha < 1 { cg.restoreGState() }
            }
        }
    }

    private func glyph(_ cg: CGContext, _ letter: Letter, heavy: Bool) {
        let run = heavy ? letter.bold : letter.plain
        let x = letter.frame.midX, y = letter.frame.midY
        if letter.turn {
            cg.saveGState()
            cg.translateBy(x: x, y: y)
            cg.rotate(by: .pi / 2)
            run.draw(in: cg, at: letter.offset.x, baseline: letter.offset.y, size: letter.size)
            cg.restoreGState()
        } else {
            run.draw(in: cg, at: x + letter.offset.x, baseline: y + letter.offset.y, size: letter.size)
        }
    }

    private func squares(_ frame: CGRect) -> CGRect {
        let side = grid?.square ?? (frame.width * style.pitch)
        return CGRect(x: frame.midX - side / 2 + gridShift, y: frame.minY, width: side, height: frame.height)
    }

    /// Use both sides of the square, never a crossbar through the writing.
    /// Measure just the active fragment's already-shaped ink. Each side has
    /// its own clearance so a wide character cannot weaken the opposite edge.
    private func travelledSides(_ cg: CGContext, frame: CGRect, box: CGRect, depth: CGFloat) {
        let target = min(8, max(5.5, box.width * 0.075))
        var left = target, right = target
        for column in columns where !column.next && column.frame.intersects(frame) {
            for word in column.words {
                for part in word.parts where frame.contains(CGPoint(x: part.frame.midX, y: part.frame.midY)) {
                    for letter in part.letters {
                        let ink = letter.bold.bounds, scale = letter.size / PosterPairText.em
                        let x = letter.frame.midX + (letter.turn ? -letter.offset.y : letter.offset.x)
                        let lo = x + (letter.turn ? ink.minY : ink.minX) * scale
                        let hi = x + (letter.turn ? ink.maxY : ink.maxX) * scale
                        left = min(left, lo - box.minX - 0.75)
                        right = min(right, box.maxX - hi - 0.75)
                    }
                }
            }
        }
        if left > 1 { cg.fill(CGRect(x: box.minX, y: box.minY, width: left, height: depth)) }
        if right > 1 { cg.fill(CGRect(x: box.maxX - right, y: box.minY, width: right, height: depth)) }
    }

    // Front Page has no grid: the right reading starts 0.13 em from
    // the stem, and the opposite column reserves 0.16 em for the mark.
    private func frontFrame(_ frame: CGRect) -> CGRect {
        frame.insetBy(dx: -0.10 * frame.width, dy: 0)
    }

    private func trace(_ cg: CGContext, frame: CGRect, first: Bool, depth: CGFloat?) {
        let s = frame.width
        if style == .front, let depth {
            let box = frontFrame(frame)
            // Centre each cap in the 0.04 em between consecutive em boxes.
            // The heavier sides occupy the gutter only, never the glyphs.
            let edge = min(1.5, max(1, s * 0.022), s * 0.04)
            cg.setLineWidth(edge)
            cg.stroke(box.insetBy(dx: edge / 2, dy: 0))
            if depth > 0 {
                let weight = min(5, s * 0.08)
                for x in [box.minX, box.maxX - weight] {
                    cg.fill(CGRect(x: x, y: box.minY, width: weight, height: depth))
                }
            }
            return
        }
        if style == .manuscript {
            let box = squares(frame)
            // A fixed hairline at onset, then a visibly heavier perimeter
            // only as far as the clock has travelled. Still cues stay unfilled.
            let edge: CGFloat = depth == nil ? max(2.5, s * 0.05) : 1
            cg.setLineWidth(edge)
            cg.stroke(box.insetBy(dx: edge / 2, dy: edge / 2))
            if let depth, depth > 0 {
                travelledSides(cg, frame: frame, box: box, depth: depth)
            }
            return
        }
        // The stationary masthead and line-only knot fit in the left gutter.
        if first {
            let x = frame.minX - s * 0.11, y = frame.minY + s * 0.22
            let w = min(9, 0.095 * s)
            if style == .noren {
                knot(cg, x: x, y: y, width: w)
            } else {
                cg.fill(CGRect(x: x - w / 2, y: y - 1.5 * w, width: w, height: 3 * w))
            }
        }
    }

    private func sungRule(_ cg: CGContext, frame q: CGRect) {
        let s = q.width, w = min(1.5, max(1, s * 0.016))
        cg.fill(CGRect(x: q.minX - 0.085 * s - w / 2, y: q.minY + 0.06 * s, width: w, height: q.height - 0.12 * s))
    }
}
