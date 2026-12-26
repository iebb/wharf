import CoreText
import SwiftUI
import UIKit

/// Just the current phrase's ink. The seek button owns the spoken lyric.
struct LyricMVText: View {
    let lyric: LyricWordText
    let range: NSRange?
    let wholeLine: Bool
    let scale: CGFloat
    let fontSize: CGFloat
    let reduceMotion: Bool
    var groups: [NSRange] = []
    var stage: CGSize = .zero

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var cache = MVTypesetter()

    var body: some View {
        let poster = typeSize.isAccessibilitySize ? nil : cache.prepare(self)
        ViewThatFits(in: .horizontal) {
            if let poster, stage.width <= 0 || stage.width >= poster.minimumWidth {
                MVSurface(poster: poster, range: range, wholeLine: wholeLine,
                          scale: reduceMotion ? 1 : min(max(0.84, scale), MVPoster.peak))
                    .frame(minWidth: poster.minimumWidth, idealWidth: poster.minimumWidth)
            }
            // TextKit can break an oversized word and preserve contextual shaping.
            // If even a single attachment is too wide, retain the literal notation.
            if let poster, poster.rubyWidth > 0 {
                stationary(lyric).frame(minWidth: poster.rubyWidth, idealWidth: poster.rubyWidth)
                stationary(LyricWordText(lyric.source, showsReadings: false))
            } else {
                stationary(lyric)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func stationary(_ line: LyricWordText) -> some View {
        let active = wholeLine ? NSRange(location: 0, length: lyric.source.utf16.count) : range
        return LyricRubyText(line: line, range: active, ink: Color(MVPoster.paper), weight: .heavy,
                             selectable: false, scaledFontSize: fontSize, karaoke: true, centered: true)
    }
}

/// Keep original UTF-16 coordinates even when two canonically equivalent
/// spellings compare equal. Neither the current word nor its phase is a key.
@MainActor private final class MVTypesetter {
    private var lyric: LyricWordText?
    private var size: CGFloat = 0
    private var stage = CGSize.zero
    private var reduced = false
    private var groups = [NSRange]()
    private var prepared: MVPoster?

    func prepare(_ input: LyricMVText) -> MVPoster? {
        let line = input.lyric
        if size != input.fontSize || stage != input.stage || reduced != input.reduceMotion || groups != input.groups
            || lyric?.ruby != line.ruby || lyric?.source.utf8.elementsEqual(line.source.utf8) != true {
            lyric = line
            size = input.fontSize
            stage = input.stage
            reduced = input.reduceMotion
            groups = input.groups
            prepared = MVPoster(line, size: size, stage: stage, groups: groups, reduced: reduced)
        }
        return prepared
    }
}

@MainActor private final class MVPoster {
    nonisolated static let peak: CGFloat = 1.08
    static let sky = UIColor(red: 129/255, green: 230/255, blue: 1, alpha: 1)
    static let paper = UIColor(red: 1, green: 248/255, blue: 231/255, alpha: 1)
    private static let navy = UIColor(red: 9/255, green: 13/255, blue: 36/255, alpha: 1)
    private static let print = UIColor(red: 53/255, green: 88/255, blue: 189/255, alpha: 1)
    private static let blue = UIColor(red: 37/255, green: 108/255, blue: 240/255, alpha: 1)

    let lyric: LyricWordText
    let minimumWidth, rubyWidth: CGFloat
    private let stage: CGSize
    private let size, floorSize: CGFloat
    private let reduced, dense: Bool
    private let words: [Word]

    /// Shape once at 100 display points. Every measure (including overhangs,
    /// reading and print offsets) is in hundredths of an em until placement.
    private struct Ink {
        let line: CTLine
        let outline: CTLine?
        let width, origin, above, below: CGFloat
        let colorGlyph: Bool

        @MainActor init(_ text: String, font: UIFont, tracking: CGFloat = 0, japanese: Bool = false) {
            colorGlyph = text.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ]
            if japanese { attributes[NSAttributedString.Key(kCTLanguageAttributeName as String)] = "ja" }
            if !colorGlyph, tracking != 0, text.count > 1 { attributes[.kern] = tracking }
            let string = NSAttributedString(string: text, attributes: attributes)
            line = CTLineCreateWithAttributedString(string as CFAttributedString)
            // Core Text can reset CGContext's text mode while processing fallback
            // runs. Ask the typesetter for an explicit stroke-only pass, in % em.
            if colorGlyph || text.allSatisfy(\.isWhitespace) {
                outline = nil
            } else {
                attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = MVPoster.navy.cgColor
                attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = japanese ? 4.9 : 8.3
                let border = NSAttributedString(string: text, attributes: attributes)
                outline = CTLineCreateWithAttributedString(border as CFAttributedString)
            }
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let hasInk = !bounds.isEmpty && !bounds.isInfinite && bounds.minX.isFinite && bounds.minY.isFinite
            origin = hasInk ? max(0, -bounds.minX) : 0
            width = origin + (hasInk ? max(advance, bounds.maxX) : advance)
            above = hasInk ? max(0, bounds.maxY) : ascent
            below = hasInk ? max(0, -bounds.minY) : descent
        }
    }

    private struct Tile {
        let source: NSRange
        let base: Ink
        let ruby: Ink?
        let japanese: Bool
        var width: CGFloat { max(base.width, ruby?.width ?? 0) }
        var baseInset: CGFloat { (width - base.width) / 2 }
        var stroke: CGFloat { japanese ? 4.9 : 8.3 }
        func gap(_ ratio: CGFloat) -> CGFloat { min(4, max(2, stroke * ratio / 2 + 1)) }
        func above(_ ratio: CGFloat) -> CGFloat {
            guard let ruby else { return (base.above + stroke / 2) * ratio }
            return (base.above + ruby.above + ruby.below + 1) * ratio + gap(ratio)
        }
        var below: CGFloat { base.below + (japanese ? 8.7 : 11.4) }
    }

    private struct Word {
        let cue: NSRange?
        let space: CGFloat
        var tiles: [(ink: Tile, x: CGFloat)] = []
        var width: CGFloat = 0
        var annotated: Bool { tiles.contains { $0.ink.ruby != nil } }
    }

    init?(_ lyric: LyricWordText, size: CGFloat, stage: CGSize, groups: [NSRange], reduced: Bool) {
        guard size.isFinite, size > 0, !lyric.source.isEmpty, lyric.source.utf16.count <= 512,
              !lyric.source.contains(where: \.isNewline) else { return nil }
        self.lyric = lyric
        self.stage = stage
        self.size = size
        self.reduced = reduced
        floorSize = max(33, size * 0.8) // 0.37× ruby never goes below 12 pt.
        let cues = groups.compactMap { lyric.validatedRange($0) }
        guard let words = Self.words(in: lyric, cues: cues), !words.isEmpty else { return nil }
        self.words = words
        let advances = words.map { $0.width * Self.peak }
        let total = advances.reduce(0, +)
        dense = cues.count >= 5 || total > 1_050
        // Bound animated backing stores. Very long lyrics keep the requested
        // Dynamic Type size and static emphasis in the regular reader instead.
        minimumWidth = ceil((max(advances.max() ?? 0, total / 4) + 19) * floorSize / 100 + 4)
        let widest = words.flatMap(\.tiles).filter { $0.ink.ruby != nil }.map { $0.ink.width }.max() ?? 0
        rubyWidth = ceil(widest / 100 * size * 1.42)
    }

    /// Preserve contextual Latin shaping inside a word. Split only at Character
    /// boundaries, and never inside a validated reading or a timed occurrence.
    private static func words(in lyric: LyricWordText, cues: [NSRange]) -> [Word]? {
        let latin = UIFont.systemFont(ofSize: 100, weight: .black)
        let japanese = UIFont(name: "HiraginoSans-W7", size: 100) ?? latin
        let reading = UIFont(name: "HiraginoSans-W6", size: 37) ?? UIFont.systemFont(ofSize: 37, weight: .bold)
        let text = lyric.source
        let boundaries = Set(cues.flatMap { [$0.location, NSMaxRange($0)] } + lyric.ruby.map { $0.source.location })
        var spans = lyric.ruby[...]
        var index = text.startIndex, offset = 0
        var words = [Word]()
        var spaces: CGFloat = 0
        func isJapanese(_ c: Character) -> Bool {
            guard let u = c.unicodeScalars.first else { return false }
            return u.properties.isIdeographic || (0x3000...0x30FF).contains(u.value) || (0xFF01...0xFF9F).contains(u.value)
        }
        func isKanji(_ c: Character) -> Bool { c.unicodeScalars.first?.properties.isIdeographic == true }
        func isLetter(_ c: Character) -> Bool {
            !isJapanese(c) && (c.isLetter || c.isNumber || c == "'" || c == "’")
        }
        // Don't isolate joining or bidirectional glyphs: defer the entire
        // paragraph to the native reader for these scripts.
        if text.unicodeScalars.contains(where: { (0x0590...0x1CFF).contains($0.value) ||
            (0xFB1D...0xFEFC).contains($0.value) || $0.properties.isBidiControl }) { return nil }
        while index < text.endIndex {
            let c = text[index]
            let tile: Tile
            if let span = spans.first, span.source.location == offset {
                guard let all = Range(span.source, in: text), let base = Range(span.base, in: text),
                      span.reading.utf16.count <= 128 else { return nil }
                let ja = text[base].contains(where: isJapanese)
                let ink = Ink(String(text[base]), font: ja ? japanese : latin, tracking: ja ? 4 : -5, japanese: ja)
                tile = Tile(source: span.base, base: ink, ruby: Ink(span.reading, font: reading, japanese: true), japanese: ja)
                index = all.upperBound
                offset = NSMaxRange(span.source)
                spans.removeFirst()
            } else {
                let start = index, location = offset
                // Preserve a short literal aside, including its parentheses,
                // as one printable unit. Never join across a cue or reading.
                if c == "（" || c == "(",
                   let close = text[index...].prefix(10).firstIndex(of: c == "（" ? "）" : ")"),
                   !text[text.index(after: index)..<close].contains(where: { $0 == "（" || $0 == "(" }),
                   !boundaries.contains(where: { $0 > location && $0 < location + text[index...close].utf16.count }) {
                    offset += text[index...close].utf16.count
                    index = text.index(after: close)
                } else {
                    repeat {
                        offset += text[index].utf16.count
                        text.formIndex(after: &index)
                    } while index < text.endIndex && !boundaries.contains(offset) &&
                        ((isLetter(c) && isLetter(text[index])) || (isKanji(c) && isKanji(text[index])))
                }
                let ja = isJapanese(c) || text[start..<index].contains(where: isJapanese)
                let ink = Ink(String(text[start..<index]), font: ja ? japanese : latin,
                              tracking: isLetter(c) ? -5 : 0, japanese: ja)
                if c.isWhitespace { spaces += ink.width; continue }
                tile = Tile(source: NSRange(location: location, length: offset - location), base: ink, ruby: nil, japanese: ja)
            }
            let cue = cues.first { NSIntersectionRange($0, tile.source) == tile.source }
            let continues = cue != nil && cue == words.last?.cue
            let closing = cue == nil && "、。！？!?.,:;）」』】…".contains(c) && !words.isEmpty && spaces == 0
            if !continues && !closing {
                let natural: CGFloat = tile.japanese ? (cue == nil ? 4 : 9) : 0
                words.append(Word(cue: cue, space: max(natural, spaces)))
                spaces = 0
            }
            let last = words.count - 1
            var gap = words[last].tiles.isEmpty ? 0 : max(spaces, tile.japanese ? 4 : 0)
            if closing, words[last].cue != nil { gap += words[last].width * (Self.peak - 1) / 2 + 4 }
            let x = words[last].width + gap
            words[last].tiles.append((tile, x))
            words[last].width = x + tile.width
            spaces = 0
        }
        return words
    }

    private func advance(_ range: Range<Int>) -> CGFloat {
        words[range].reduce(CGFloat.zero) { $0 + $1.width + $1.space } - words[range.lowerBound].space
    }

    /// Pick breaks from the entire phrase, never from the *current* hit. Favor
    /// an isolated reading in the middle; otherwise balance lead, stamp, tail.
    private func composition(width: CGFloat) -> [Range<Int>]? {
        let n = words.count
        let full = advance(0..<n)
        if n == 1 || (full <= 425 && words.allSatisfy { $0.cue == nil && $0.space <= 4 && !$0.annotated }) {
            return [0..<n]
        }
        if n == 2 { return [0..<1, 1..<2] }
        guard n <= 18, full * floorSize / 100 < width * 2.7 else { return nil }
        var best = CGFloat.infinity
        var chosen: [Range<Int>]?
        for first in 1..<(n - 1) {
            for last in (first + 1)..<n {
                let slices = [0..<first, first..<last, last..<n]
                let widths = slices.map { advance($0) }
                guard let maximum = widths.max(), (maximum * Self.peak + 19) * floorSize / 100 + 4 <= width else { continue }
                let targets: [CGFloat] = [0.32, 0.30, 0.38]
                var cost: CGFloat = 0
                for i in slices.indices { cost += abs(widths[i] / full - targets[i]) }
                if words[first..<last].contains(where: \.annotated) { cost -= last == first + 1 ? 0.42 : 0.24 }
                if cost < best { best = cost; chosen = slices }
            }
        }
        return chosen
    }

    /// A short connecting particle is not a headline. Move only the break,
    /// never the occurrence, so each timed tile keeps its own rule and pulse.
    /// Leave already composed phrases intact (e.g. が渡る) and do not shrink
    /// the type to force a join when the preceding row has no room.
    private func keepingParticles(_ parts: [Range<Int>], width: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        for part in parts {
            let word = words[part.lowerBound]
            if part.count == 1, let previous = rows.last,
               word.tiles.count == 1, let tile = word.tiles.first?.ink, tile.ruby == nil,
               tile.japanese, tile.source.length == 1, word.space <= 9,
               words[previous.upperBound - 1].tiles.last?.ink.japanese == true,
               let range = Range(tile.source, in: lyric.source),
               let particle = lyric.source[range].first, "とをはがにのへでやもか".contains(particle) {
                let joined = previous.lowerBound..<part.upperBound
                if (advance(joined) * Self.peak + 19) * floorSize / 100 + 4 <= width {
                    rows[rows.count - 1] = joined
                    continue
                }
            }
            rows.append(part)
        }
        return rows
    }

    private struct Placed {
        let tile: Tile
        let x: CGFloat
    }

    private struct Row {
        let tiles: [Placed]
        let ratio, angle, baseline, ruleY, rule: CGFloat
        let box: CGSize
        var frame: CGRect
        var offset: CGFloat = 0
    }

    private struct Layout {
        let width: CGFloat
        let wholeLine: Bool
        let height: CGFloat
        let rows: [Row]
        let motion: Bool
    }

    /// Every slot includes its peak footprint, including reading, edge, print
    /// and one rule. The visual bounding box is then rotated, not just the base.
    private func row(_ range: Range<Int>, size: CGFloat, degrees: CGFloat, wholeLine: Bool) -> Row {
        let ratio = size / 100
        let peak = Self.peak
        let angle = degrees * .pi / 180
        let pad = size * 0.09 + 1
        var tiles = [Placed]()
        var advance: CGFloat = 0, above: CGFloat = 0, below: CGFloat = 0
        for i in range {
            let word = words[i]
            if i != range.lowerBound { advance += word.space * ratio }
            let w = word.width * ratio
            let left = advance + (wholeLine ? 0 : (peak - 1) * w / 2)
            for (tile, x) in word.tiles {
                tiles.append(Placed(tile: tile, x: left + x * ratio))
                above = max(above, tile.above(ratio))
                below = max(below, tile.below * ratio)
            }
            advance += w * (wholeLine ? 1 : peak)
        }
        let rule = max(3, size * 0.056)
        let ruleTop = above + below + 3
        let rest = ruleTop + rule + max(2, rule * 0.65)
        let height = rest * peak + 2
        let width = advance * (wholeLine ? peak : 1) + pad * 2
        let top = 1 + (peak - 1) * rest * 0.57
        let shift = (width - advance) / 2
        let box = CGSize(width: width, height: height)
        let extent = CGRect(origin: .zero, size: box).applying(CGAffineTransform(rotationAngle: angle))
        return Row(tiles: tiles.map { Placed(tile: $0.tile, x: $0.x + shift) }, ratio: ratio, angle: angle,
                   baseline: top + above, ruleY: top + ruleTop, rule: rule, box: box,
                   frame: CGRect(origin: .zero, size: CGSize(width: ceil(extent.width), height: ceil(extent.height))))
    }

    private func posterRows(width: CGFloat, wholeLine: Bool, height: CGFloat) -> [Row]? {
        guard let initial = composition(width: width) else { return nil }
        let parts = keepingParticles(initial, width: width)
        let n = parts.count
        let fonts: [CGFloat] = n == 1 ? [99] : n == 2 ? [60, 99] : [60, 99, 64]
        let targets: [CGFloat] = n == 1 ? [300] : n == 2 ? [274, 300] : [274, 300, 281]
        let tilts: [CGFloat] = n == 1 ? [0] : n == 2 ? [-6, 3] : [-6, -4, 3]
        let sizes = parts.indices.map { i -> CGFloat in
            let nominal = min(dense ? 65 : 99, fonts[i] * size / 39)
            let fit = width * targets[i] / 354 * 100 / max(1, advance(parts[i]))
            return max(floorSize, min(nominal, fit))
        }
        let fractions: [CGFloat] = [1, 0.94, 0.86, 0.76, 0.64, 0.5, 0]
        for fraction in fractions {
            var rows = [Row]()
            for i in parts.indices {
                let degrees = reduced || fraction < 0.6 ? 0 : tilts[i] * min(1, fraction + 0.1)
                let pointSize = max(floorSize, sizes[i] * fraction)
                let line = row(parts[i], size: pointSize, degrees: degrees, wholeLine: wholeLine)
                if line.frame.width > width { break }
                rows.append(line)
            }
            let used = rows.reduce(CGFloat.zero) { $0 + $1.frame.height }
            if rows.count == n && used + CGFloat(n - 1) * 8 + 4 <= height { return rows }
        }
        return nil
    }

    private func straightRows(width: CGFloat, wholeLine: Bool) -> [Row] {
        var rows = [Row]()
        var start = 0
        for i in words.indices where i > start {
            if (advance(start..<(i + 1)) * Self.peak + 19) * floorSize / 100 + 4 > width {
                rows.append(row(start..<i, size: floorSize, degrees: 0, wholeLine: wholeLine))
                start = i
            }
        }
        rows.append(row(start..<words.count, size: floorSize, degrees: 0, wholeLine: wholeLine))
        return rows
    }

    // ViewThatFits may probe ideal and offered widths on the same pass.
    private var layouts = [Layout]()

    func height(for width: CGFloat, wholeLine: Bool) -> CGFloat {
        layout(width: width, wholeLine: wholeLine).height
    }

    private func layout(width: CGFloat, wholeLine: Bool) -> Layout {
        if let cached = layouts.last(where: { abs($0.width - width) < 0.5 && $0.wholeLine == wholeLine }) { return cached }
        let available = stage.width > 0 ? min(stage.width, width) : width
        let height = stage.height > 0 ? stage.height : CGFloat.infinity
        let poster = posterRows(width: available, wholeLine: wholeLine, height: height)
        var rows = poster ?? straightRows(width: available, wholeLine: wholeLine)
        let used = rows.reduce(CGFloat.zero) { $0 + $1.frame.height }
        // A supplied stage already excludes the outer 16-pt spacers.
        let margin: CGFloat = poster == nil || stage.height > 0 ? 2 : 16
        let remaining = height - used - margin * 2
        let extra: CGFloat = rows.count == 3 && remaining > 22 ? 6 : 0
        let gap = max(8, min(24, (remaining - extra) / CGFloat(max(1, rows.count - 1))))
        var y = margin
        for i in rows.indices {
            if i > 0 { y += gap + (i == 2 ? extra : 0) }
            let sign: CGFloat = i == 0 ? -1 : (i == rows.count - 1 ? 1 : 0)
            let room = max(0, (available * 319 / 354 - rows[i].frame.width) / 2)
            if poster != nil, !reduced, rows.count > 1 {
                rows[i].offset = sign * min(50 * available / 354, room)
            }
            rows[i].frame.origin = CGPoint(x: (width - rows[i].frame.width) / 2 + rows[i].offset, y: y)
            y += rows[i].frame.height
        }
        let result = Layout(width: width, wholeLine: wholeLine, height: ceil(y + margin), rows: rows,
                            motion: !reduced && poster != nil)
        if layouts.count == 3 { layouts.removeFirst() }
        layouts.append(result)
        return result
    }

    func draw(in cg: CGContext, bounds: CGRect, dirty: CGRect, range: NSRange?, wholeLine: Bool, scale: CGFloat) -> CGRect {
        let layout = layout(width: bounds.width, wholeLine: wholeLine)
        cg.textMatrix = .identity
        cg.setLineJoin(.round)
        var activeBounds = CGRect.null
        for row in layout.rows where row.frame.intersects(dirty) {
            func selected(_ item: Placed) -> Bool {
                if wholeLine { return true }
                guard let range else { return false }
                return NSIntersectionRange(range, item.tile.source) == item.tile.source
            }
            let first = row.tiles.firstIndex(where: selected)
            let last = row.tiles.lastIndex(where: selected)
            cg.saveGState()
            cg.translateBy(x: row.frame.midX, y: row.frame.midY)
            cg.rotate(by: row.angle)
            cg.translateBy(x: -row.box.width / 2, y: -row.box.height / 2)
            for (index, item) in row.tiles.enumerated() where index < (first ?? row.tiles.count) || index > (last ?? -1) {
                draw(item, on: row, in: cg, active: false)
            }
            if let first, let last {
                activeBounds = activeBounds.union(row.frame.insetBy(dx: -13, dy: -13))
                let left = row.tiles[first], right = row.tiles[last]
                let end = right.x + right.tile.width * row.ratio
                let pivot = CGPoint(x: (left.x + end) / 2, y: row.box.height * 0.57)
                if layout.motion {
                    cg.translateBy(x: pivot.x, y: pivot.y)
                    cg.scaleBy(x: scale, y: scale)
                    cg.translateBy(x: -pivot.x, y: -pivot.y)
                }
                for item in row.tiles[first...last] { draw(item, on: row, in: cg, active: true) }
                // One rule per selected visual interval. Its ends follow the
                // base advances, never the extra width of a long pronunciation.
                let start = left.x + left.tile.baseInset * row.ratio
                let stop = end - right.tile.baseInset * row.ratio
                let rule = CGRect(x: start, y: row.ruleY, width: stop - start, height: row.rule)
                // A soft, dark print trap at the rule keeps bright ornaments
                // distinct from both ends, even on compact, tilted rows.
                cg.saveGState()
                cg.setShadow(offset: .zero, blur: 5, color: Self.navy.cgColor)
                cg.setFillColor(Self.navy.withAlphaComponent(0.89).cgColor)
                let trap = rule.insetBy(dx: -7, dy: -2.5)
                cg.addPath(CGPath(roundedRect: trap, cornerWidth: 3, cornerHeight: 3, transform: nil))
                cg.fillPath()
                cg.restoreGState()
                if !reduced {
                    cg.setFillColor(Self.navy.cgColor)
                    cg.fill(rule.offsetBy(dx: 0, dy: row.rule * 0.65))
                }
                cg.setFillColor(Self.sky.cgColor)
                cg.fill(rule)
            }
            cg.restoreGState()
        }
        return activeBounds
    }

    private func draw(_ item: Placed, on row: Row, in cg: CGContext, active: Bool) {
        let tile = item.tile
        let face = active ? Self.sky : Self.paper
        cg.saveGState()
        cg.translateBy(x: item.x, y: row.baseline)
        cg.scaleBy(x: row.ratio, y: -row.ratio)
        let x = tile.baseInset + tile.base.origin
        func paint(_ ink: Ink, _ x: CGFloat, _ y: CGFloat, _ color: UIColor) {
            cg.setTextDrawingMode(.fill)
            cg.setFillColor(color.cgColor)
            cg.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(ink.line, cg)
        }
        if !tile.base.colorGlyph {
            if !reduced {
                paint(tile.base, x + (tile.japanese ? 5.4 : 6.3), tile.japanese ? -7.9 : -10.4, active ? Self.blue : Self.print)
                paint(tile.base, x + (tile.japanese ? 4.6 : 4.8), tile.japanese ? -6.2 : -7.2, Self.navy)
            }
            // Underpaint, then restore the full face of even a dense kanji.
            if let outline = tile.base.outline {
                cg.textPosition = CGPoint(x: x, y: 0)
                CTLineDraw(outline, cg)
            }
        }
        paint(tile.base, x, 0, face)
        if let ruby = tile.ruby {
            let y = tile.base.above + ruby.below + tile.gap(row.ratio) / row.ratio
            let x = (tile.width - ruby.width) / 2 + ruby.origin
            if let outline = ruby.outline {
                cg.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(outline, cg)
            }
            paint(ruby, x, y, face)
        }
        cg.restoreGState()
    }
}

private struct MVSurface: UIViewRepresentable {
    let poster: MVPoster
    let range: NSRange?
    let wholeLine: Bool
    let scale: CGFloat

    final class Plate: UIView {
        var input: MVSurface?
        var validated: NSRange?
        var activeBounds = CGRect.null

        override func draw(_ rect: CGRect) {
            guard let input, let cg = UIGraphicsGetCurrentContext() else { return }
            activeBounds = input.poster.draw(in: cg, bounds: bounds, dirty: rect, range: validated,
                                             wholeLine: input.wholeLine, scale: input.scale)
        }
    }

    func makeUIView(context: Context) -> Plate {
        let view = Plate(frame: .zero)
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ view: Plate, context: Context) {
        let prior = view.input
        let reflow = prior?.poster !== poster || prior?.wholeLine != wholeLine
        view.input = self
        if reflow { view.invalidateIntrinsicContentSize() }
        if reflow || prior?.range != range {
            view.validated = poster.lyric.validatedRange(range)
            view.setNeedsDisplay()
        } else if prior?.scale != scale, !view.activeBounds.isNull {
            view.setNeedsDisplay(view.activeBounds)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Plate, context: Context) -> CGSize? {
        let width = proposal.width ?? poster.minimumWidth
        let widthToUse = width.isFinite ? max(width, poster.minimumWidth) : poster.minimumWidth
        return CGSize(width: widthToUse, height: poster.height(for: widthToUse, wholeLine: wholeLine))
    }
}
