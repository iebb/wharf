import UIKit

/// Illustration has no clock, lyrics, page number, cover or signal ink. Its
/// coordinates are fractions of the whole lyric surface, not a line's box.
@MainActor struct PosterSceneArt {
    let cg: CGContext
    let bounds: CGRect
    let ground, wash, detail: CGColor
    var short: CGFloat { min(bounds.width, bounds.height) }

    init(_ cg: CGContext, bounds: CGRect, inks: LyricMVInks) {
        self.cg = cg
        self.bounds = bounds
        ground = inks.ground.uiColor.cgColor
        wash = inks.t1.uiColor.cgColor
        detail = inks.t2.uiColor.cgColor
    }

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
    }

    func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(origin: point(x, y), size: CGSize(width: width * bounds.width, height: height * bounds.height))
    }

    func polygon(_ ink: CGColor, _ points: CGPoint...) {
        cg.addLines(between: points)
        cg.closePath()
        cg.setFillColor(ink)
        cg.fillPath()
    }

    func disc(_ ink: CGColor, at center: CGPoint, radius r: CGFloat) {
        cg.setFillColor(ink)
        cg.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
    }
}

@MainActor extension PosterPairDrawing {
    /// A complete slip, tile or cloth sits beneath both waiting and sung ink.
    /// It is independent of time, letter opacity and the current highlight.
    func drawMatte(_ cg: CGContext, row: Row, word: Word) {
        guard let sheet = motifPlate(row: row, word: word) else { return }
        cg.setFillColor(inks.t2.uiColor.cgColor)
        cg.addPath(sheet.path)
        cg.fillPath()
    }

    private func papers(_ cg: CGContext, row: Row) {
        switch theme {
        case 2, 3, 4, 9, 10, 11, 16, 17, 24: break
        default: return
        }
        if theme == 16 {
            // String only the gaps. No stroke passes through a glyph, and no
            // long thread appears or disappears with a change in line length.
            for (a, b) in zip(row.words, row.words.dropFirst()) {
                let arm = min(row.size * 0.6, b.frame.minX - a.frame.maxX)
                guard arm > 0 else { continue }
                let x = (a.frame.maxX + b.frame.minX - arm) / 2
                cg.setFillColor(inks.t2.uiColor.cgColor)
                cg.fill(CGRect(x: x, y: row.mid - 0.65, width: arm, height: 1.3))
            }
        }
        for word in row.words { drawMatte(cg, row: row, word: word) }
    }

    /// Print the entire quiet illustration before any glyphs. The two passes
    /// share neither a mask nor a transform. Only the lettering sees time.
    func illustratedScene(_ cg: CGContext, bounds: CGRect, time: Double, art: (PosterSceneArt) -> Void) {
        guard !bounds.isEmpty else { return }
        cg.saveGState()
        cg.clip(to: bounds)
        cg.saveGState()
        art(PosterSceneArt(cg, bounds: bounds, inks: inks))
        cg.restoreGState()

        if theme == 7 {
            hillLyrics(cg, time: time)
        } else {
            for row in layout.rows {
                cg.saveGState()
                cg.clip(to: row.zone)
                // Proof the text against the lightest wash, including where
                // an unbroken shape crosses a reading or the sung rule.
                papers(cg, row: row)
                let color = tone(on: inks.t2, next: row.next)
                for word in row.words { paint(cg, row: row, word: word, tone: color, time: time) }
                cg.restoreGState()
            }
        }
        cg.restoreGState()
    }

    func film(_ cg: CGContext, bounds: CGRect, time: Double, cut _: CGFloat = 1) {
        illustratedScene(cg, bounds: bounds, time: time) { art in
            switch theme {
            case 1: art.horizon()
            case 6: art.stairs()
            case 7: art.hill()
            case 8: art.spotlight()
            case 9: art.skyline()
            case 15: art.weight()
            default: break
            }
        }
    }
}

private extension PosterSceneArt {
    func horizon() {
        let sun = point(0.74, 0.55)
        let r = min(26, short * 0.065)
        // A small setting sun and two reflections, entirely inside the lyrics.
        disc(detail, at: sun, radius: r)
        cg.setStrokeColor(detail)
        cg.setLineWidth(r * 0.1)
        for i in 1...5 {
            let angle = CGFloat(i) * .pi / 6
            let dx = cos(angle) * r, dy = sin(angle) * r
            cg.move(to: CGPoint(x: sun.x + 1.25 * dx, y: sun.y - 1.25 * dy))
            cg.addLine(to: CGPoint(x: sun.x + 1.55 * dx, y: sun.y - 1.55 * dy))
        }
        cg.strokePath()
        cg.setFillColor(wash)
        cg.fill(rect(0, 0.55, 1, 0.45))
        cg.setFillColor(detail)
        cg.fill(CGRect(x: sun.x - 0.9 * r, y: sun.y + 0.2 * r, width: 1.8 * r, height: r * 0.12))
        cg.fill(CGRect(x: sun.x - 0.5 * r, y: sun.y + 0.5 * r, width: r, height: r * 0.08))
    }

    func stairs() {
        let tread = bounds.width * 0.17, riser = bounds.height * 0.128
        for i in 1...5 {
            let x = bounds.maxX - CGFloat(6 - i) * tread
            let y = bounds.maxY - CGFloat(i) * riser
            cg.setFillColor(wash)
            cg.fill(CGRect(x: x, y: y, width: tread, height: bounds.maxY - y))
            cg.setFillColor(detail)
            cg.fill(CGRect(x: x, y: y, width: tread, height: riser * 0.13))
        }
    }

    func spotlight() {
        let pool = rect(0.35, 0.74, 0.44, 0.13)
        polygon(wash, point(0.13, 0), point(0.18, 0),
                CGPoint(x: pool.maxX, y: pool.midY), CGPoint(x: pool.minX, y: pool.midY))
        cg.setFillColor(detail)
        cg.fillEllipse(in: pool)
    }

    func weight() {
        polygon(wash, point(0.82, 0), point(1, 0), point(1, 1), point(0.48, 1))
        polygon(detail, point(0.78, 0), point(0.79, 0), point(0.45, 1), point(0.44, 1))
    }
}
