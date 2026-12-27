import UIKit

extension PosterVertical {
    typealias Ink = PosterPairDrawing.Ink
    typealias Tone = PosterPairDrawing.Tone

    func draw(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing, time: Double) {
        cg.saveGState()
        cg.clip(to: bounds)
        defer { cg.restoreGState() }
        switch style {
        case .noren:
            drawCloths(cg, bounds: bounds, drawing: drawing, time: time)
            return
        case .manuscript:
            drawGrid(cg, bounds: bounds, drawing: drawing)
            if firstTimed && !drawing.quiet { stamps(cg, bounds: bounds, drawing: drawing, time: time) }
        case .front:
            frontPage(cg, bounds: bounds, drawing: drawing, time: time)
        }
        let inks = drawing.inks
        let base = drawing.tone(on: inks.ground, signal: inks.sig, next: false)
        let preview = drawing.tone(on: inks.ground, next: true)
        let finished = style == .manuscript ? drawing.tone(on: inks.t1, next: false) : base
        for column in columns where !column.next || drawing.exit == nil {
            for word in column.words {
                // These two pages type the preview one entire word at a time.
                if column.next, drawing.reveal?.opacity(word.group.index, at: time) == 0 { continue }
                let beat = column.next || drawing.quiet ? nil : word.live(at: time)
                let complete = !column.next && (word.group.end ?? .infinity) <= time
                let tone = column.next ? preview : complete ? finished : base
                if complete && style == .manuscript {
                    cg.setFillColor(tone.ground.uiColor.cgColor)
                    cg.beginPath()
                    cg.addPath(marker(word, age: 0, still: true, phase: 0))
                    cg.fillPath()
                }
                let full = !column.next && !firstTimed && !drawing.quiet
                typeset(cg, word: word, tone: tone, next: column.next, time: time, live: beat, full: full)
                if let beat, let start = word.group.start {
                    // The moving edge may cross a letter. Reverse just the
                    // covered ink; all readings stay on the original paper.
                    cg.saveGState()
                    cg.beginPath()
                    cg.addPath(marker(word, age: time - start, still: drawing.reduced, phase: drawing.layout.phase))
                    cg.clip()
                    cg.setFillColor(tone.live.uiColor.cgColor)
                    cg.fill(bounds)
                    typeset(cg, word: word, tone: tone, next: false, time: time, live: beat, full: true, reversed: true)
                    cg.restoreGState()
                }
            }
        }
    }

    func typeset(_ cg: CGContext, word: Word, tone: Tone, next: Bool, time: Double,
                 live: PosterPairText.Beat?, full: Bool, reversed: Bool = false) {
        for part in word.parts {
            let active = live != nil && live == part.beat
            let done = !next && (part.beat?.end ?? .infinity) <= time
            let foreground: Ink
            if reversed { foreground = tone.onLive }
            else if full || live != nil { foreground = tone.full }
            else if done { foreground = style == .noren ? tone.waiting : tone.sung }
            else { foreground = tone.waiting }
            cg.setFillColor(foreground.uiColor.cgColor)
            for letter in part.letters { glyph(cg, letter, heavy: active) }
            if !reversed || style == .noren {
                for letter in part.notes { glyph(cg, letter, heavy: false) }
            }
            if done && style != .manuscript {
                let s = part.frame.width, w = max(1.75, s * 0.034)
                cg.setFillColor((reversed ? tone.onLive : tone.rule).uiColor.cgColor)
                cg.fill(CGRect(x: part.frame.minX - 0.072 * s - w, y: part.frame.minY + 0.06 * s,
                               width: w, height: part.frame.height - 0.12 * s))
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

    private func marker(_ word: Word, age: Double, still: Bool, phase: Int) -> CGPath {
        let path = CGMutablePath()
        if style == .manuscript {
            var i = 0
            for part in word.parts {
                for letter in part.letters {
                    if still || age >= Double(i) * 0.04 - 0.02 {
                        let r = letter.frame
                        path.addRect(CGRect(x: r.midX - r.height / 2 + gridShift + 1, y: r.minY + 1,
                                            width: r.height - 1, height: r.height - 1))
                    }
                    i += 1
                }
            }
        } else {
            let s = word.frame.width
            let r = word.frame.insetBy(dx: -0.05 * s, dy: -0.01 * s)
            let amount: CGFloat = still ? 1 : PosterPairDrawing.out(CGFloat((age + 0.03) / 0.16))
            func jitter(_ i: Int) -> CGFloat { (Self.seed(word.group.index * 5 + i + phase) - 0.5) * s * 0.05 }
            path.move(to: CGPoint(x: r.minX + jitter(1), y: r.minY + jitter(2) * amount))
            path.addLine(to: CGPoint(x: r.maxX + jitter(3), y: r.minY + jitter(4) * amount))
            path.addLine(to: CGPoint(x: r.maxX + jitter(5), y: r.minY + (r.height + jitter(6)) * amount))
            path.addLine(to: CGPoint(x: r.minX + jitter(7), y: r.minY + (r.height + jitter(8)) * amount))
            path.closeSubpath()
        }
        return path
    }
}
