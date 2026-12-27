import CoreText
import UIKit

extension PosterSceneArt {
    func hill() {
        let crest = point(0.48, 0.73)
        let radius = max(short, bounds.width * bounds.width / (1.8 * short))
        let center = CGPoint(x: crest.x, y: crest.y + radius)
        disc(wash, at: center, radius: radius)
        disc(detail, at: center, radius: radius - short * 0.06)
        disc(wash, at: center, radius: radius - short * 0.07)
    }
}

@MainActor extension PosterPairDrawing {
    /// Every row, including its reading rail, goes around the same centre.
    /// The radius uses the reserved ink box, never the current font weight.
    private struct FilmHill {
        let center: CGPoint
        let originY: CGFloat

        init(first: Row, last: Row, rows: [Row], horizontal: CGRect) {
            let cx = first.box.midX, zone = first.zone
            let head = first.top - zone.minY
            let maxLift = max(0, head - first.size * 0.1)
            let radius = first.hillRadius ?? (first.box.width * 1.6 + first.box.height * 0.6)
            var y = first.baseline + radius
            // Flatten only as much as the space requires. The outside of a
            // reading fans out, and the inside of the final row drops down.
            var extent: CGFloat = 0
            for row in rows {
                y = max(y, row.bottom + max(row.size * 3.5, row.box.width * 0.7))
                let below = zone.maxY + maxLift - row.bottom - row.size * 0.2
                for word in row.words {
                    let q = word.frame, rise = row.baseline - q.minY
                    let left = max(0, cx - q.minX), right = max(0, q.maxX - cx)
                    let span = max(left, right)
                    let roomL = max(0.5, q.minX - horizontal.minX), roomR = max(0.5, horizontal.maxX - q.maxX)
                    let lateral = rise * max(left / roomL, right / roomR)
                    let vertical = span * span / (2 * max(0.5, below))
                    y = max(y, row.baseline + max(lateral, vertical))
                    if row.index == last.index { extent = max(extent, span) }
                }
            }
            let drop = (y - last.bottom) * (1 - cos(extent / (y - last.baseline)))
            let foot = zone.maxY - last.bottom - drop
            center = CGPoint(x: cx, y: y - min(maxLift, max(0, last.size * 0.19 - foot)))
            originY = y
        }

        func angle(_ x: CGFloat, row: Row) -> CGFloat {
            (x - center.x) / (originY - row.baseline)
        }

        func point(_ angle: CGFloat, y: CGFloat) -> CGPoint {
            let radius = originY - y
            return CGPoint(x: center.x + radius * sin(angle), y: center.y - radius * cos(angle))
        }

        func arc(_ cg: CGContext, y: CGFloat, from a: CGFloat, to b: CGFloat, ink: Ink, width: CGFloat) {
            guard b > a, y < originY else { return }
            cg.addArc(center: center, radius: originY - y,
                      startAngle: a - .pi / 2, endAngle: b - .pi / 2, clockwise: false)
            cg.setStrokeColor(ink.uiColor.cgColor)
            cg.setLineWidth(width)
            cg.setLineCap(.butt)
            cg.strokePath()
        }
    }

    /// Bend the typography only. The contours underneath it are independent
    /// of page breaks, word widths, advances and the current mark.
    func hillLyrics(_ cg: CGContext, time: Double) {
        let rows = layout.rows
        let pages = layout.book ? [rows.filter { !$0.next }, rows.filter(\.next)] : [rows]
        for sheet in pages {
            guard let first = sheet.first, let last = sheet.last else { continue }
            let target = first.next ? layout.nextTarget : layout.firstTarget
            let horizontal = layout.book ? (target ?? first.zone) : first.zone
            let hill = FilmHill(first: first, last: last, rows: sheet, horizontal: horizontal)
            cg.saveGState()
            cg.clip(to: first.zone)
            for row in sheet {
                let color = tone(on: inks.t2, next: row.next)
                for word in row.words {
                    let alpha = opacity(word, row: row, time: time)
                    guard alpha > 0 else { continue }
                    cg.saveGState()
                    cg.setAlpha(alpha)
                    filmHillWord(cg, hill: hill, row: row, word: word, color: color, time: time)
                    cg.restoreGState()
                }
            }
            cg.restoreGState()
        }
    }

    /// Like paint, except each shaped glyph takes its own tangent and the
    /// trace follows the concentric baseline rather than a straight chord.
    private func filmHillWord(_ cg: CGContext, hill: FilmHill, row: Row, word: Word,
                              color: Tone, time: Double) {
        let cue = mark(word, row: row, time: time)
        if let cue {
            // Work in the same angular coordinates as the lettering. Draw a
            // complete guide first, then reveal a fixed heavier arc up to the
            // sampled angle. Never rebuild a partial Bezier as the tip moves.
            let y = row.bottom + row.size * 0.11
            let weight = max(2.5, row.size * 0.08)
            if let dash = dashRange(cue) {
                hill.arc(cg, y: y, from: hill.angle(dash.lowerBound, row: row),
                         to: hill.angle(dash.upperBound, row: row), ink: color.full, width: max(2.5, row.size * 0.06))
            } else if cue.beat != nil {
                let a = hill.angle(cue.left, row: row), b = hill.angle(cue.right, row: row)
                let radius = hill.originY - y
                if let fraction = cue.progress, radius > 0, b > a {
                    hill.arc(cg, y: y, from: a, to: b, ink: sleeveLead(ink: color.onLive), width: weight / 1.5)
                    if fraction > 0 {
                        // Render the stroke on the same small surface at each
                        // sample. Intersecting a moving clip with an antialiased
                        // stroke can round off *already* printed pixels again.
                        let left = hill.point(a, y: y), right = hill.point(b, y: y)
                        let apex = hill.point(min(b, max(a, 0)), y: y)
                        let tile = CGRect(x: left.x, y: apex.y, width: right.x - left.x,
                                          height: max(left.y, right.y) - apex.y)
                            .insetBy(dx: -weight - 1, dy: -weight - 1).integral
                        cg.saveGState()
                        cg.beginTransparencyLayer(in: tile, auxiliaryInfo: nil)
                        hill.arc(cg, y: y, from: a, to: b, ink: color.onLive, width: weight)
                        let slope = tan(a + fraction * (b - a))
                        let x = { (v: CGFloat) in hill.center.x + (hill.center.y - v) * slope }
                        let top = tile.minY - 1, bottom = tile.maxY + 1
                        cg.setBlendMode(.destinationOut)
                        cg.setFillColor(UIColor.black.cgColor)
                        cg.move(to: CGPoint(x: x(top), y: top))
                        cg.addLine(to: CGPoint(x: max(tile.maxX + 1, x(top)), y: top))
                        cg.addLine(to: CGPoint(x: max(tile.maxX + 1, x(bottom)), y: bottom))
                        cg.addLine(to: CGPoint(x: x(bottom), y: bottom))
                        cg.closePath()
                        cg.fillPath()
                        cg.endTransparencyLayer()
                        cg.restoreGState()
                    }
                } else {
                    hill.arc(cg, y: y, from: a, to: b, ink: color.onLive, width: weight)
                }
            } else {
                let half = min(cue.width * 0.24, row.size * 0.35)
                let center = (row.first + row.last) / 2
                hill.arc(cg, y: y, from: hill.angle(center - half, row: row),
                         to: hill.angle(center + half, row: row), ink: color.onLive, width: weight)
            }
        }
        var index = 0
        for part in word.group.parts {
            let active = !steadyType && cue?.beat != nil && part.beat == cue?.beat
            let done = !steadyType && !row.next && (part.beat?.end ?? .infinity) <= time
            let ink = active ? color.onLive : (done ? color.sung : color.waiting)
            cg.setFillColor(ink.uiColor.cgColor)
            let x = word.baseX + part.x * row.size
            filmCurve(cg, hill: hill, row: row, line: active ? part.bold : part.plain,
                      x: x, baseline: row.baseline, size: row.size)
            if part.note != nil, index < word.notes.count, index < word.readings.count {
                let box = word.notes[index], note = word.readings[index]
                let scale = row.ruby / PosterPairText.em
                filmCurve(cg, hill: hill, row: row, line: note, x: box.minX - note.bounds.minX * scale,
                          baseline: box.minY + note.bounds.maxY * scale, size: row.ruby)
                index += 1
            }
            if done {
                let a = hill.angle(x, row: row), b = hill.angle(x + part.width * row.size, row: row)
                hill.arc(cg, y: row.bottom + row.size * 0.1, from: a, to: b,
                         ink: color.rule, width: min(1.5, max(1, row.size * 0.016)))
            }
        }
    }

    /// Keep Core Text's advances, ligatures, per-run fallback fonts and ruby
    /// tracking. No reshaping or substring measurement takes place on a tick.
    private func filmCurve(_ cg: CGContext, hill: FilmHill, row: Row, line: PosterPairText.Glyphs,
                           x: CGFloat, baseline: CGFloat, size: CGFloat) {
        let scale = size / PosterPairText.em
        func tangent(at anchor: CGFloat) {
            let angle = hill.angle(x + anchor * scale, row: row)
            let position = hill.point(angle, y: baseline)
            cg.translateBy(x: position.x, y: position.y)
            cg.rotate(by: angle)
        }
        guard CTLineGetGlyphCount(line.line) > 1, let runs = CTLineGetGlyphRuns(line.line) as? [CTRun] else {
            cg.saveGState()
            tangent(at: line.advance / 2)
            line.draw(in: cg, at: -line.advance * scale / 2, baseline: 0, size: size)
            cg.restoreGState()
            return
        }
        var anchor: CGFloat = 0
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let face = attributes[kCTFontAttributeName] as? UIFont
            let range = CFRange(location: 0, length: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetPositions(run, range, &positions)
            CTRunGetAdvances(run, range, &advances)
            CTRunGetGlyphs(run, range, &glyphs)
            for i in 0..<count {
                let point = positions[i], width = advances[i].width
                if width > 0 { anchor = point.x + width / 2 }
                cg.saveGState()
                tangent(at: anchor)
                cg.scaleBy(x: scale, y: -scale)
                cg.textMatrix = .identity
                if let face {
                    var glyph = glyphs[i]
                    var offset = CGPoint(x: point.x - anchor, y: point.y)
                    cg.textPosition = .zero
                    CTFontDrawGlyphs(face as CTFont, &glyph, &offset, 1, cg)
                } else {
                    cg.textPosition = CGPoint(x: -anchor, y: 0)
                    CTRunDraw(run, cg, CFRange(location: i, length: 1))
                }
                cg.restoreGState()
            }
        }
    }
}
