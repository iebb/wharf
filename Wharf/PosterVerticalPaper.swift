import UIKit

extension PosterVertical {
    /// Both orientations use one quiet wash. Proof the ink and readings
    /// against the less favourable of the solid grid rules and that wash.
    func manuscriptPaper(_ inks: LyricMVInks) -> (tint: Ink, rule: Ink, proof: Ink) {
        let pale = inks.ground.isPale
        let mix = inks.ground.mixed(with: inks.sig, amount: pale ? 0.065 : 0.22)
        let tint = abs(mix.luminance - inks.ground.luminance) <= (pale ? 0.09 : 0.065) ? mix : inks.t2
        let rule = inks.ground.adjusted(toward: inks.ink, against: inks.ground, minimum: 1.7)
        let proof = tint.contrast(with: inks.ground) > rule.contrast(with: inks.ground) ? tint : rule
        return (tint, rule, proof)
    }

    /// The same rectangular cut as block/plateMark, but the impression has
    /// to go down before the ruling. Only the rails and type go on top.
    private func tintRows(_ cg: CGContext, drawing: PosterPairDrawing, time: Double, tint: Ink) {
        for row in drawing.layout.rows where !row.next {
            for word in row.words {
                guard let cue = drawing.mark(word, row: row, time: time),
                      let fraction = cue.progress, fraction > 0 else { continue }
                let edge = PosterPairDrawing.Rail(theme: 5, size: row.size).resting
                let box = word.frame.insetBy(dx: 0, dy: -max(0.06 * row.size, edge / 2 + 0.5))
                let left = cue.whole ? box.minX : cue.left
                let width = cue.whole ? box.width : cue.width
                let wash = CGRect(x: left, y: box.minY, width: width * fraction, height: box.height)
                cg.setFillColor(tint.uiColor.cgColor)
                cg.fill(wash.intersection(box).intersection(row.zone))
            }
        }
    }

    func drawGrid(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing, time: Double) {
        let inks = drawing.inks
        if let grid {
            let paper = manuscriptPaper(inks)
            tintRows(cg, drawing: drawing, time: time, tint: paper.tint)
            cg.setStrokeColor(paper.rule.uiColor.cgColor)
            cg.setLineWidth(1.25)
            cg.beginPath()
            let step = grid.stride, square = grid.square
            var x = grid.left + floor((bounds.minX - grid.left) / step) * step
            while x < bounds.maxX {
                cg.addRect(CGRect(x: x, y: 0, width: square, height: grid.box.height))
                for i in 1..<grid.rows {
                    let y = CGFloat(i) * square
                    cg.move(to: CGPoint(x: x, y: y))
                    cg.addLine(to: CGPoint(x: x + square, y: y))
                }
                x += step
            }
            cg.strokePath()

            // The unobstructed footer stays on plain paper.
            for row in drawing.layout.rows {
                let tone = drawing.tone(on: row.next ? inks.ground : paper.proof, next: row.next)
                cg.saveGState()
                cg.clip(to: row.zone)
                for word in row.words {
                    drawing.paint(cg, row: row, word: word, tone: tone, time: time)
                }
                cg.restoreGState()
            }
            return
        }
        cg.setFillColor(inks.t1.uiColor.cgColor)
        guard let first = columns.first else { return }
        let s = first.size, square = s * style.pitch
        let rail = columns.flatMap(\.words).map(\.rail).max() ?? 0
        let period = s + max(0.56 * s, rail + 0.03 * s)
        // Continue the ruling right through the empty space and out to the
        // bleed. The facing page has its own independently centred anchor.
        func rulePage(_ anchor: Column, _ page: CGRect) {
            cg.saveGState()
            cg.clip(to: page)
            let base = anchor.frame.midX - square / 2 + gridShift
            let left = base + floor((page.minX - base) / period) * period
            let top = anchor.frame.minY + floor((page.minY - anchor.frame.minY) / square) * square
            var x = left
            while x < page.maxX {
                cg.fill(CGRect(x: x, y: page.minY, width: 1.25, height: page.height))
                cg.fill(CGRect(x: x + square, y: page.minY, width: 1.25, height: page.height))
                var y = top
                while y < page.maxY {
                    cg.fill(CGRect(x: x, y: y, width: square, height: 1.25))
                    y += square
                }
                x += period
            }
            cg.restoreGState()
        }
        rulePage(first, book ? firstBox : bounds)
        if book { rulePage(columns.first(where: \.next) ?? first, nextBox) }
    }

    func frontPage(_ cg: CGContext, drawing: PosterPairDrawing) {
        let inks = drawing.inks
        if let picture = drawing.layout.pictureRect { drawing.coverPlate(cg, in: picture) }
        for (current, following) in zip(columns, columns.dropFirst()) where current.box == following.box {
            let divider = current.next != following.next
            let trace = current.next ? 0 : 0.16 * current.size
            let gap = current.frame.minX - trace - following.right
            guard gap > 1 else { continue }
            let w = min(gap - 1, divider ? 2.5 : 1.25)
            let x = following.right + gap / 2
            cg.setFillColor((divider ? inks.t2 : inks.t1).uiColor.cgColor)
            cg.fill(CGRect(x: x - w / 2, y: current.box.minY, width: w, height: current.box.height))
        }
    }
}
