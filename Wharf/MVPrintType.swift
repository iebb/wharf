import CoreText
import UIKit

/// One authored occurrence. Copies for another playback position share the
/// shaped line, upright cut and any individual letters used by curved layouts.
@MainActor struct MVPrintWord {
    let text: String
    let reading: String?
    let width, height: CGFloat
    let glyphs: Int
    // A saved reading belongs to its entire source range. A word carrying
    // one travels as a single unit even on a curved baseline.
    var contourCount: Int { reading == nil ? max(1, glyphs) : 1 }
    var contourAdvances: [CGFloat] { reading == nil ? regular.advances : [width] }
    let duration, start, end: CGFloat
    let past: Bool
    fileprivate let regular: MVPrintCut
    fileprivate let black: MVPrintCut?

    init(text: String, reading: String?, font: UIFont, heavy: UIFont?, duration: CGFloat,
         start: CGFloat, end: CGFloat, past: Bool, minReading: CGFloat, theme: Int = 0) {
        self.text = text
        self.reading = reading
        self.glyphs = text.count
        self.duration = duration
        self.start = start
        self.end = end
        self.past = past
        // Reserve the actual reading face up front; it never changes on a beat.
        let annotation = MVPrintFonts.readingFace(theme: theme, text: reading ?? "", base: font)
        let regular = MVPrintCut(text, reading, font, minReading, annotation)
        let black = heavy.map { MVPrintCut(text, reading, $0, minReading, annotation) }
        self.regular = regular
        self.black = black
        // Weight fits its heaviest cut once. No adjacent word is displaced
        // when the light and black cuts exchange places.
        let size = (black ?? regular).line.size
        width = size.width
        height = size.height
    }

    private init(_ original: Self, past: Bool) {
        text = original.text
        reading = original.reading
        width = original.width
        height = original.height
        glyphs = original.glyphs
        duration = original.duration
        start = original.start
        end = original.end
        self.past = past
        regular = original.regular
        black = original.black
    }

    func withPast(_ past: Bool) -> Self { self.past == past ? self : Self(self, past: past) }
}

@MainActor extension MVPrint {
    func draw(_ index: Int, in rect: CGRect, color: UIColor, angle: CGFloat = 0,
              vertical: Bool = false, stretch: Bool = false, heavy: Bool = false, glyph: Int? = nil) {
        guard words.indices.contains(index), !rect.isEmpty, !rect.isInfinite, angle.isFinite else { return }
        let word = words[index]
        let cut = heavy ? (word.black ?? word.regular) : word.regular
        guard let stamp = cut.stamp(vertical: vertical, glyph: glyph) else { return }
        scoped {
            if angle != 0 {
                cg.translateBy(x: rect.midX, y: rect.midY)
                cg.rotate(by: angle * .pi / 180)
                cg.translateBy(x: -rect.midX, y: -rect.midY)
            }
            // A plate, lamp or moving edge supplies the right ink in each clipped
            // pass. Only replace accent lettering on the ground and its tints.
            var readingInk = color
            if active == index, word.reading != nil {
                let onGround = [6, 7, 19, 20, 21].contains(theme) || (theme == 14 && ink == paper)
                readingInk = (onGround && color != onSig ? ink : color).withAlphaComponent(1)
            }
            // Blinds clips the entire draw call. Fit inside its unslatted top band.
            let band: CGFloat? = theme == 20 ? min(rect.height * 0.42, max(14, 36 * rect.height / word.height)) : nil
            stamp.apply(to: cg, in: rect, stretch: stretch, ink: color.cgColor,
                        readingInk: readingInk.cgColor, clearBand: band)
        }
    }

    /// Position the letter's origin, not its ink bounds. A cell centers a
    /// standalone advance; a sector starts at the word's kerned pen position.
    func drawLetter(_ index: Int, glyph: Int, in rect: CGRect, em: CGFloat, color: UIColor, radians: CGFloat = 0) {
        let cut = words[index].regular
        guard let letter = cut.stamp(vertical: false, glyph: glyph), !rect.isEmpty else { return }
        let scale = em / cut.face.pointSize
        let baseline: CGFloat
        let width: CGFloat
        var rotation = radians
        if theme == 5 {
            // Center the Japanese ideographic em (88% above the baseline),
            // or the Latin face's ascent/descent, uniformly in every cell.
            baseline = verticalScript ? 0.38 * em : (cut.face.ascender + cut.face.descender) * scale / 2
            width = letter.main.advance * scale
            if verticalScript && MVPrintRail.sideways.contains(cut.letters[glyph]) { rotation = .pi / 2 }
        } else {
            baseline = cut.line.main.box.midY * scale
            width = rect.width
        }
        scoped {
            cg.translateBy(x: rect.midX, y: rect.midY)
            cg.rotate(by: rotation)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale, tx: -width / 2, ty: baseline)
            let ink = letter.main.box.applying(transform)
            letter.apply(to: cg, in: ink, stretch: false, ink: color.cgColor)
        }
    }

    func drawGutter(_ index: Int, in rect: CGRect, vertical: Bool, color: UIColor) {
        guard !rect.isEmpty, let note = words[index].regular.gutter(vertical: vertical) else { return }
        note.apply(to: cg, in: rect, stretch: false, ink: color.cgColor)
    }

    func mask(_ index: Int, in rect: CGRect, vertical: Bool = false, _ body: () -> Void) {
        guard words.indices.contains(index), !rect.isEmpty, !rect.isInfinite,
              let stamp = words[index].regular.stamp(vertical: vertical, glyph: nil) else { return }
        scoped {
            // The picture fills only the base letters, never the solid reading.
            stamp.apply(to: cg, in: rect, stretch: false, ink: nil)
            body()
        }
    }
}

@MainActor fileprivate final class MVPrintCut {
    private struct Part: Hashable {
        let vertical: Bool
        let glyph: Int?
    }

    let line: MVPrintStamp
    let letters: [Character]
    private let kana: String
    private var readings = [Bool: MVPrintStamp]()
    let face: UIFont
    private let annotation: UIFont
    private let minimum: CGFloat
    private var parts: [Part: MVPrintStamp] = [:]

    init(_ text: String, _ reading: String?, _ font: UIFont, _ minReading: CGFloat, _ annotation: UIFont) {
        letters = Array(text)
        kana = reading ?? ""
        face = font
        self.annotation = annotation
        minimum = minReading
        line = MVPrintStamp(text, reading ?? "", font: font, annotation: annotation, vertical: false, minimum: minReading)
    }

    // Kern in the actual display face, without ligatures across independently
    // rotated letters. Core Text indexes UTF-16, not Characters.
    lazy var advances: [CGFloat] = {
        let text = NSAttributedString(string: String(letters), attributes: [.font: face, .ligature: 0])
        let shaped = CTLineCreateWithAttributedString(text as CFAttributedString)
        var index = 0
        var x = CTLineGetOffsetForStringIndex(shaped, 0, nil)
        return letters.map { letter in
            index += letter.utf16.count
            let next = CTLineGetOffsetForStringIndex(shaped, index, nil)
            let advance = abs(next - x)
            x = next
            return advance
        }
    }()

    func gutter(vertical: Bool) -> MVPrintStamp? {
        guard !kana.isEmpty else { return nil }
        if let stamp = readings[vertical] { return stamp }
        let stamp = MVPrintStamp(kana, "", font: annotation, annotation: annotation, vertical: vertical, minimum: minimum)
        readings[vertical] = stamp
        return stamp
    }

    func stamp(vertical: Bool, glyph: Int?) -> MVPrintStamp? {
        if !vertical && glyph == nil { return line }
        let key = Part(vertical: vertical, glyph: glyph)
        if let stamp = parts[key] { return stamp }
        let text, reading: String
        if let glyph {
            guard letters.indices.contains(glyph) else { return nil }
            text = String(letters[glyph])
            // Manuscript cells contain base characters only. The entire
            // reading is set once in a separate gutter, never apportioned.
            reading = ""
        } else {
            text = String(letters)
            reading = kana
        }
        let stamp = MVPrintStamp(text, reading, font: face, annotation: annotation, vertical: vertical, minimum: minimum)
        parts[key] = stamp
        return stamp
    }
}

/// A complete shaped line in Core Text coordinates (positive y up). Use the
/// font of each *actual run*: fallback glyph IDs are local to that font.
@MainActor fileprivate struct MVPrintRail {
    static let sideways = "ー（）「」『』【】〈〉《》〔〕()[]…—〜～"
    let path: CGPath
    let box: CGRect
    let advance: CGFloat
    let bitmaps: [(CTLine, CGAffineTransform)]

    init(_ text: String, font: UIFont, vertical: Bool) {
        let ink = CGMutablePath()
        var raster: [(CTLine, CGAffineTransform)] = []
        var extent = CGRect.null
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]
        // Pixelify's fused “fl” reads as an A on the mosaic. Keep a pixel of
        // daylight between the two stems; other display faces keep shaping.
        if font.familyName == "Pixelify Sans" { attributes[.ligature] = 0 }
        var cursor: CGFloat = 0
        var advance: CGFloat = 0
        for token in vertical ? text.map({ String($0) }) : [text] {
            let string = NSAttributedString(string: token, attributes: attributes)
            let line = CTLineCreateWithAttributedString(string as CFAttributedString)
            if !vertical { advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }
            let outline = Self.outline(line)
            var bounds = outline?.boundingBoxOfPath ?? CTLineGetImageBounds(line, nil)
            if bounds.isEmpty || bounds.isInfinite {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
                bounds = CGRect(x: 0, y: -descent, width: max(1, advance), height: max(1, ascent + descent))
            }
            var transform = CGAffineTransform.identity
            if vertical {
                let sideways = Self.sideways.contains(token)
                let small = "ぁぃぅぇぉっゃゅょァィゥェォッャュョ".contains(token)
                let pitch = max(102, (sideways ? bounds.width : bounds.height) + 5)
                transform = CGAffineTransform(translationX: small ? 6 : 0, y: -cursor - pitch / 2 + (small ? 4 : 0))
                    .rotated(by: sideways ? -.pi / 2 : 0)
                    .translatedBy(x: -bounds.midX, y: -bounds.midY)
                cursor += pitch
            }
            if let outline { ink.addPath(outline, transform: transform) }
            else { raster.append((line, transform)) }
            extent = extent.union(bounds.applying(transform))
        }
        path = ink
        self.advance = advance
        bitmaps = raster
        box = extent.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 1) : extent
    }

    private static func outline(_ line: CTLine) -> CGPath? {
        let path = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let font = attributes[kCTFontAttributeName] as! CTFont
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var points = [CGPoint](repeating: .zero, count: count)
            let range = CFRange(location: 0, length: count)
            CTRunGetGlyphs(run, range, &glyphs)
            CTRunGetPositions(run, range, &points)
            let matrix = CTRunGetTextMatrix(run)
            for i in glyphs.indices {
                var t = matrix
                t.tx += points[i].x
                t.ty += points[i].y
                guard let glyph = CTFontCreatePathForGlyph(font, glyphs[i], &t) else {
                    // Bitmap-only emoji need the entire run drawn by Core Text.
                    // An ordinary space, on the other hand, has no ink.
                    if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) { return nil }
                    continue
                }
                path.addPath(glyph)
            }
        }
        return path.isEmpty ? nil : path
    }
}

/// One immutable pair of rails. Draw and mask share the same placement, down
/// to overhangs, counters, tiny kana and the reading's actual point-size floor.
@MainActor fileprivate final class MVPrintStamp {
    fileprivate let main: MVPrintRail
    private let note: MVPrintRail?
    private let vertical: Bool
    private let floorScale: CGFloat
    private let gap: CGFloat = 6
    private var bitmaps: [Int: (size: CGSize, stretch: Bool, image: CGImage)] = [:]

    init(_ text: String, _ reading: String, font: UIFont, annotation: UIFont, vertical: Bool, minimum: CGFloat) {
        self.vertical = vertical
        floorScale = max(12, minimum) / 100
        main = MVPrintRail(text, font: font, vertical: vertical)
        note = reading.isEmpty ? nil : MVPrintRail(reading, font: annotation, vertical: vertical)
    }

    var size: CGSize {
        guard let note else { return main.box.size }
        let ratio = max(0.27, floorScale)
        if vertical {
            return CGSize(width: main.box.width + gap + note.box.width * ratio,
                          height: max(main.box.height, note.box.height * ratio))
        }
        return CGSize(width: max(main.box.width, note.box.width * ratio),
                      height: main.box.height + gap + note.box.height * ratio)
    }

    private typealias Placement = (rail: MVPrintRail, transform: CGAffineTransform)

    private func placements(_ rect: CGRect, stretch: Bool, clearBand: CGFloat?) -> [Placement] {
        // Solve in along/across axes so both orientations fit the same way.
        func length(_ r: CGRect) -> CGFloat { vertical ? r.height : r.width }
        func depth(_ r: CGRect) -> CGFloat { vertical ? r.width : r.height }
        func place(_ rail: MVPrintRail, _ along: CGFloat, _ across: CGFloat, _ shift: CGFloat) -> Placement {
            let x = vertical ? across : along, y = vertical ? along : across
            return (rail, CGAffineTransform(a: x, b: 0, c: 0, d: -y,
                tx: rect.midX + (vertical ? shift : 0) - rail.box.midX * x,
                ty: rect.midY - (vertical ? 0 : shift) + rail.box.midY * y))
        }
        let width = length(rect), height = depth(rect)
        let span = length(main.box), cap = depth(main.box)
        let sx = width / span, sy = height / cap
        guard let note else {
            let s = min(sx, sy)
            return [place(main, stretch ? sx : s, stretch ? sy : s, 0)]
        }
        let run = length(note.box), rise = depth(note.box)
        func fit(_ ratio: CGFloat) -> CGFloat {
            min(width / max(span, run * ratio), height / (cap + gap + rise * ratio))
        }
        let ratio: CGFloat = fit(0.27) > 1.3 ? 0.20 : 0.27
        // The floor is in screen points, not a fraction of the fitted base.
        // Reclaim space from the base before ever crossing a cell boundary.
        let desired = max(floorScale, fit(ratio) * ratio)
        // A long reading can narrow along its run without also shrinking in
        // depth. Only an undersized cell or a hard clipping band limits depth.
        let available = clearBand ?? height
        let fitsFloor = floorScale * rise + 1 <= height
        let scale = min(desired, available / rise, fitsFloor ? desired : height / (rise + 0.65 * (cap + gap)))
        let room = (height - scale * rise) / (cap + gap)
        let across = stretch ? room : min(sx, room)
        let extra = scale * rise + gap * across
        let shift = max((cap + gap) * across / 2, height / 2 - available + scale * rise / 2)
        return [place(main, stretch ? sx : across, across, -extra / 2),
                place(note, min(scale, width / run), scale, shift)]
    }

    func apply(to cg: CGContext, in rect: CGRect, stretch: Bool, ink: CGColor?,
               readingInk: CGColor? = nil, clearBand: CGFloat? = nil) {
        let rails = placements(rect, stretch: stretch, clearBand: clearBand)
        for (index, placement) in rails.enumerated() {
            // A mask clips to the base only. The reading keeps its solid ink
            // even when Window prints the cover through the other rail.
            if index > 0 && ink == nil { break }
            let paint = index == 0 ? ink : (readingInk ?? ink)
            if !placement.rail.bitmaps.isEmpty {
                if paint != nil { cg.saveGState() }
                applyBitmap(to: cg, in: rect, stretch: stretch, index: index, placement: placement)
                if let paint {
                    cg.setFillColor(paint)
                    cg.fill(rect)
                    cg.restoreGState()
                }
                continue
            }
            cg.beginPath()
            cg.saveGState()
            cg.concatenate(placement.transform)
            cg.addPath(placement.rail.path)
            cg.restoreGState()
            if let paint { cg.setFillColor(paint); cg.fillPath() }
            else { cg.clip() }
        }
    }

    /// Only non-vector fallback runs take this path. Cache one alpha surface
    /// per rail for the current allocation, never one per colour or frame.
    private func applyBitmap(to cg: CGContext, in rect: CGRect, stretch: Bool, index: Int, placement: Placement) {
        if bitmaps[index]?.size != rect.size || bitmaps[index]?.stretch != stretch {
            let format = UIGraphicsImageRendererFormat()
            format.opaque = false
            format.scale = min(3, 2048 / max(rect.width, rect.height))
            guard min(rect.width, rect.height) * format.scale >= 1 else { cg.clip(to: .zero); return }
            let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
                let g = context.cgContext
                g.setFillColor(UIColor.white.cgColor)
                g.translateBy(x: -rect.minX, y: -rect.minY)
                g.concatenate(placement.transform)
                g.addPath(placement.rail.path)
                g.fillPath()
                for (line, origin) in placement.rail.bitmaps {
                    g.saveGState()
                    g.concatenate(origin)
                    g.textMatrix = .identity
                    g.textPosition = .zero
                    CTLineDraw(line, g)
                    g.restoreGState()
                }
            }
            bitmaps[index] = image.cgImage.map { (rect.size, stretch, $0) }
        }
        guard let image = bitmaps[index]?.image else { cg.clip(to: .zero); return }
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 2 * rect.midY)
        cg.concatenate(flip)
        cg.clip(to: rect, mask: image)
        cg.concatenate(flip)
    }
}
