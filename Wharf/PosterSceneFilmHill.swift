import CoreText
import UIKit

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

        func band(_ cg: CGContext, top: CGFloat, ink: Ink) {
            let r = originY - top
            guard r > 0 else { return }
            cg.setFillColor(ink.uiColor.cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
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

    func filmHill(_ cg: CGContext, rows: [Row], time: Double) {
        guard let first = rows.first, let last = rows.last else { return }
        let target = first.next ? layout.nextTarget : layout.firstTarget
        let horizontal = layout.book ? (target ?? first.zone) : first.zone
        let hill = FilmHill(first: first, last: last, rows: rows, horizontal: horizontal)
        let colors = rows.enumerated().map { i, row in
            tone(on: i.isMultiple(of: 2) ? inks.t2 : inks.t1, next: row.next)
        }
        for (row, color) in zip(rows, colors) {
            hill.band(cg, top: row.top - row.size * 0.26, ink: color.ground)
        }
        // The lower hill is scenery, not a second singing mark. Keep the
        // signal ink exclusive to the active arc and travelling contours.
        hill.band(cg, top: last.bottom + last.size * 0.34, ink: inks.ground)
        let glow = inks.sig.separated(from: inks.ground, by: inks.groundRole == .paper ? 3.6 : 4.6)
        filmMoves(rows, time: time, base: 0.56, extra: 0.6) { row, origin, p in
            let middle = hill.angle(origin.midX, row: row)
            let reach = row.zone.width * 0.62 / (hill.originY - row.baseline)
            let following = rows.first { $0.index > row.index }
            let room = following.map { $0.top - row.bottom } ?? row.size
            let count = room > row.size * 0.74 ? 3 : (room > row.size * 0.58 ? 2 : 1)
            // Here the knockout is radial. Stop before the next reading's
            // outer radius, even when that row wraps farther around the hill.
            let clearance = following.map { $0.size * 0.14 } ?? 0
            let stroke = row.size * 0.055
            for k in 0..<count {
                let i = CGFloat(k), offset = row.size * (0.3 + i * 0.13)
                guard offset + stroke / 2 + clearance <= room else { break }
                let front = Self.out(p * 1.2 - i * 0.09) * reach
                let tail = Self.filmEase(p * 1.5 - 0.5 - i * 0.04) * reach
                guard front - tail > 0.004 else { continue }
                let ink = k.isMultiple(of: 2) ? glow : inks.ink
                hill.arc(cg, y: row.bottom + offset, from: middle + tail, to: middle + front, ink: ink, width: stroke)
                hill.arc(cg, y: row.bottom + offset, from: middle - front, to: middle - tail, ink: ink, width: stroke)
            }
        }
        for (row, color) in zip(rows, colors) where !row.next || exit == nil {
            for word in row.words {
                let alpha = opacity(word, row: row, time: time)
                guard alpha > 0 else { continue }
                let live = lit(word, row: row, time: time)
                cg.saveGState()
                cg.setAlpha(alpha)
                if live {
                    let a = hill.angle(word.frame.minX - 0.03 * row.size, row: row)
                    let b = hill.angle(word.frame.maxX + 0.03 * row.size, row: row)
                    hill.arc(cg, y: row.bottom + row.size * 0.13, from: a, to: b, ink: glow, width: row.size * 0.11)
                }
                filmHillWord(cg, hill: hill, row: row, word: word, color: color, live: live, time: time)
                cg.restoreGState()
            }
        }
    }

    /// Like paint, except each shaped glyph takes its own tangent and the
    /// trace follows the concentric baseline rather than a straight chord.
    private func filmHillWord(_ cg: CGContext, hill: FilmHill, row: Row, word: Word,
                              color: Tone, live: Bool, time: Double) {
        let whole = !row.next && !quiet && !layout.firstTimed
        var index = 0
        for part in word.group.parts {
            let active = live && (part.beat.map { $0.start <= time && time < $0.end } ?? false)
            let done = !row.next && (part.beat?.end ?? .infinity) <= time
            let ink = live ? color.onLive : (whole ? color.full : (done ? color.sung : color.waiting))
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
                         ink: live ? color.onLive : color.rule, width: max(1.75, row.size * 0.034))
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
