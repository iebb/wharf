import CoreText
import UIKit

/// Shape once in the supplied face's coordinates. The only conversion to
/// UIKit points is one uniform scale and a baseline translation per row.
@MainActor struct SingableLine {
    let pointSize: CGFloat
    var rows: [CGRect] { layout.map { $0.row.box.applying($0.transform) } }
    private let source: String
    private let parts: [Part]
    private let layout: [(row: Row, transform: CGAffineTransform, ruleY: CGFloat)]
    private let clearance: Clearance

    /// The tight redraw clip never includes the breathing room painted around it.
    struct Mark {
        let clip, background, rule: CGRect
        var playedRule: CGRect {
            CGRect(x: rule.minX, y: rule.minY, width: rule.width, height: max(1.25, rule.height * 0.40))
        }
    }

    private struct Clearance {
        static let clipOutset: CGFloat = 1.5
        static let horizontal: CGFloat = 0.08
        static let vertical: CGFloat = 0.055
        static let thickness: CGFloat = 0.073
        let em: CGFloat
        var x: CGFloat { Self.horizontal * em }
        var y: CGFloat { Self.vertical * em }
        var ruleHeight: CGFloat { max(2, min(6, Self.thickness * em)) }
        var ruleOffset: CGFloat { Self.clipOutset + 2 * y }
        var bottom: CGFloat { ruleOffset + ruleHeight }
        var gap: CGFloat { bottom + y + Self.clipOutset + y }

        func fit(inkHeight: CGFloat, rows: Int, in height: CGFloat) -> CGFloat {
            // Each row needs two clip outsets, padding above and below the
            // focus, a gap to the rule and (between wraps only) a gap after it.
            let n = CGFloat(rows)
            let room = height - n * 2 * Self.clipOutset
            let flexible = inkHeight + (4 * n - 1) * y
            let scale = room / (flexible + n * Self.thickness * em)
            // The rule alone has point limits. Account for them before
            // accepting a candidate, not by shifting a rule onto a descender.
            let rule = Clearance(em: scale * em).ruleHeight
            return (room - n * rule) / flexible
        }
    }

    private struct Ink {
        let line: CTLine
        let advance: CGFloat
        let bounds: CGRect
        var origin = CGPoint.zero
        var box: CGRect { bounds.offsetBy(dx: origin.x, dy: origin.y) }

        @MainActor init(_ text: String, font: UIFont) {
            let string = NSAttributedString(string: text, attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                NSAttributedString.Key(kCTLanguageAttributeName as String): "ja"
            ])
            line = CTLineCreateWithAttributedString(string as CFAttributedString)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            // Include negative bearings, fallback fonts and bitmap-only glyphs.
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let rect = ink.isEmpty || ink.isInfinite ? CGRect(x: 0, y: -descent, width: advance, height: ascent + descent) : ink
            bounds = CGRect(x: min(0, rect.minX), y: rect.minY, width: max(advance, rect.maxX) - min(0, rect.minX), height: rect.height)
        }
    }

    private struct Part {
        let source: NSRange
        let base: Ink
        var note: Ink?
        let breakBefore: Bool
        var box: CGRect { base.box.union(note?.box ?? .null) }
    }

    private static func canBreak(_ a: Character, _ b: Character, spaced: Bool) -> Bool {
        func kanji(_ c: Character) -> Bool { c.unicodeScalars.first?.properties.isIdeographic == true }
        func japanese(_ c: Character) -> Bool { kanji(c) || LyricAnnotation.isKana(c) || "々、。！？）」』】".contains(c) }
        if "（(「『【《“‘っッｯ".contains(a) || "、。！？!?.,:;）」』】》…ー々ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮｧｨｩｪｫｯｬｭｮ".contains(b) { return false }
        if spaced { return true }
        // Join likely verb endings, not every occurrence of て (e.g. after
        // a particle). These are break constraints, never timing boundaries.
        if b == "て" && "いえきぎけげしじせぜちつねひびべめみりれ".contains(a) { return false }
        if (b == "で" && "んい".contains(a)) || (a == "て" && b == "の") { return false }
        // Don't strand the first okurigana, including べて / じて, after a stem.
        if kanji(a), let u = b.unicodeScalars.first, (0x3041...0x3096).contains(u.value) { return false }
        return japanese(a) || japanese(b)
    }

    // These are literal printed groups, not inferred ruby. Keep both kinds
    // of parentheses and their complete kana text at the base em.
    private static let parenthetical = try? NSRegularExpression(
        pattern: #"[\p{sc=Han}々]*(?:\([\p{sc=Hiragana}\p{sc=Katakana}ー]+\)|（[\p{sc=Hiragana}\p{sc=Katakana}ー]+）)"#
    )

    private static func shape(_ lyric: LyricWordText, font: UIFont) -> [Part] {
        let raw = lyric.source as NSString
        let small = font.withSize(font.pointSize * 0.46)
        // A lexical kana word starting with て (e.g. てのひら) is not an
        // inflection of its predecessor. Keep its word start and interior.
        var hosts = [Int: Int]()
        let full = NSRange(location: 0, length: raw.length)
        for match in parenthetical?.matches(in: lyric.source, range: full) ?? [] {
            hosts[match.range.location] = NSMaxRange(match.range)
        }
        if lyric.source.contains("て") {
            raw.enumerateSubstrings(in: full, options: .byWords) { word, range, _, _ in
                if let word, word.first == "て", word.count > 1 { hosts[range.location] = NSMaxRange(range) }
            }
        }
        var marks = lyric.ruby[...], result = [Part]()
        var x: CGFloat = 0, start = 0, offset = 0, wordEnd = 0
        var previous: Character?, spaced = false, allowed = false
        func emit(to end: Int, reading: String? = nil) {
            guard end > start else { return }
            let range = NSRange(location: start, length: end - start)
            start = end
            let text = raw.substring(with: range)
            var base = Ink(text, font: font)
            // The actual separator is part of the pen position, not a fixed
            // inter-word gap. At a soft break it falls outside both ink boxes.
            if text.first?.isWhitespace == true { x += base.advance; return }
            var note = reading.map { Ink($0, font: small) }
            let width = max(base.advance, note?.bounds.width ?? 0)
            base.origin.x = x + (width - base.advance) / 2
            if let bounds = note?.bounds {
                note?.origin.x = x + width / 2 - bounds.midX
            }
            result.append(Part(source: range, base: base, note: note, breakBefore: allowed))
            x += width
            allowed = false
        }
        for c in lyric.source {
            defer { offset += c.utf16.count }
            if offset < start { continue }
            if c.isWhitespace {
                if !spaced { emit(to: offset) }
                spaced = true
                continue
            }
            let mark = marks.first.flatMap { $0.source.location == offset ? $0 : nil }
            let word = mark.map { raw.substring(with: $0.base) }
            if spaced { emit(to: offset) }
            if let previous, offset >= wordEnd,
               canBreak(previous, word?.first ?? c, spaced: spaced || hosts[offset] != nil) {
                emit(to: offset)
                allowed = true
            }
            if let end = hosts[offset] { wordEnd = max(wordEnd, end) }
            spaced = false
            previous = word?.last ?? c
            if let mark {
                // Keep the whole authored group unbreakable. Its annotation
                // can occupy just the stem, not the adjacent printed kana.
                emit(to: offset)
                start = mark.base.location
                emit(to: mark.placement.base.location)
                emit(to: NSMaxRange(mark.placement.base), reading: mark.placement.reading)
                emit(to: NSMaxRange(mark.base))
                start = NSMaxRange(mark.source)
                marks.removeFirst()
            }
        }
        emit(to: raw.length)
        // Short bases like 一 must not pull their reading below the other
        // notes. Align all reading baselines above the tallest actual base.
        if let bottom = result.compactMap({ $0.note?.bounds.minY }).min() {
            let top = result.reduce(font.capHeight) { max($0, $1.base.bounds.maxY) }
            for i in result.indices { result[i].note?.origin.y = top + font.pointSize * 0.06 - bottom }
        }
        return result
    }

    private struct Row {
        let indices: Range<Int>
        let box: CGRect
    }

    private struct Block {
        var rows: [Row] = []
        var width: CGFloat = 0, height: CGFloat = 0, fit: CGFloat = .infinity
        var balance: CGFloat { rows.reduce(0) { $0 + $1.box.width } / (width * CGFloat(rows.count)) }
    }

    /// Best one-, two- and three-row settings at each legal boundary. On a
    /// spread, match prefixes to suffixes without ever splitting a word.
    private static func blocks(_ parts: [Part], in pane: CGRect, minimum: CGFloat, clearance: Clearance, backwards: Bool) -> [[Block]] {
        let first = backwards ? parts.count : 0, last = parts.count - first, step = backwards ? -1 : 1
        var options = [[Block]](repeating: [], count: parts.count + 1)
        options[first] = [Block()]
        for count in 1...3 {
            var next = [Block?](repeating: nil, count: options.count)
            for i in stride(from: first, to: last, by: step) {
                guard let head = options[i].last, head.rows.count == count - 1 else { continue }
                var box = CGRect.null
                for j in stride(from: i + step, through: last, by: step) {
                    box = box.union(parts[min(j, j - step)].box)
                    if j != last && !parts[j].breakBefore { continue }
                    let w = max(head.width, box.width)
                    let h = head.height + box.height
                    let fit = min(pane.width / (w + 2 * clearance.x), clearance.fit(inkHeight: h, rows: count, in: pane.height))
                    if fit < minimum { break }
                    let row = Row(indices: min(i, j)..<max(i, j), box: box)
                    let block = Block(rows: backwards ? [row] + head.rows : head.rows + [row], width: w, height: h, fit: fit)
                    if let old = next[j], old.fit * (9 + old.balance) >= fit * (9 + block.balance) { continue }
                    next[j] = block
                }
            }
            for i in next.indices { if let block = next[i] { options[i].append(block) } }
        }
        return options
    }

    init?(lyric: LyricWordText, font: UIFont, maximumSize: CGFloat, minimumSize: CGFloat,
          area: CGRect, panes: LyricMVPanes? = nil) {
        guard minimumSize > 0, maximumSize.isFinite, maximumSize >= minimumSize, !area.isEmpty, !area.isInfinite,
              area.minX.isFinite, area.minY.isFinite, area.maxX.isFinite, area.maxY.isFinite,
              lyric.source.utf16.count <= 1024, !lyric.source.contains(where: \.isNewline) else { return nil }
        let pieces = Self.shape(lyric, font: font)
        guard !pieces.isEmpty else { return nil }
        let nominal = Clearance(em: font.pointSize), minimum = minimumSize / font.pointSize
        var areas = [area]
        if let panes {
            let right = panes.width - panes.right
            areas = [CGRect(x: 0, y: area.minY, width: panes.left, height: area.height),
                     CGRect(x: right, y: area.minY, width: panes.right, height: area.height)].map { area.intersection($0) }
        }
        areas = areas.filter { $0.width > 4 && $0.height > 4 }.map { $0.insetBy(dx: 2, dy: 2) }
        guard !areas.isEmpty else { return nil }
        let candidates = areas.enumerated().map { index, pane in
            Self.blocks(pieces, in: pane, minimum: minimum, clearance: nominal, backwards: index == 1)
        }
        var best: [(Block, CGRect)] = []
        var scale: CGFloat = 0, quality: CGFloat = 0
        func consider(_ setting: [(Block, CGRect)]) {
            let size = setting.reduce(maximumSize / font.pointSize) { min($0, $1.0.fit) }
            let lines = setting.map { $0.0.rows.count }.max() ?? 1
            let loads = setting.map { $0.0.width / $0.1.width }
            let balance = (loads.min() ?? 1) / (loads.max() ?? 1)
            let score = size * (0.85 + 0.15 * balance) / (lines == 1 ? 1 : lines == 2 ? 1.13 : 1.48)
            if score > quality { best = setting; quality = score; scale = size }
        }
        if areas.count == 2 {
            for split in 1..<pieces.count {
                for a in candidates[0][split] {
                    for b in candidates[1][split] { consider([(a, areas[0]), (b, areas[1])]) }
                }
            }
        }
        if best.isEmpty {
            for i in areas.indices {
                for block in candidates[i][i == 0 ? pieces.count : 0] { consider([(block, areas[i])]) }
            }
        }
        guard !best.isEmpty else { return nil }
        let spacing = Clearance(em: scale * font.pointSize)
        func stackHeight(_ bands: [CGRect]) -> CGFloat {
            bands.reduce(0) { $0 + $1.height * scale } + CGFloat(bands.count - 1) * spacing.gap
        }
        var placed: [(Row, CGAffineTransform, CGFloat)] = []
        for (block, pane) in best {
            var bands = block.rows.map(\.box)
            if best.count == 2, best[0].0.rows.count == best[1].0.rows.count {
                let common = zip(best[0].0.rows, best[1].0.rows).map { $0.box.union($1.box) }
                if stackHeight(common) + Clearance.clipOutset + spacing.y + spacing.bottom <= pane.height { bands = common }
            }
            let height = stackHeight(bands)
            // Keep the ink centered whenever the last rule has room below it.
            var top = min(pane.midY - height / 2, pane.maxY - spacing.bottom - height)
            for (row, band) in zip(block.rows, bands) {
                let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                    tx: pane.midX - row.box.midX * scale, ty: top + band.maxY * scale)
                let bottom = top + band.height * scale
                placed.append((row, transform, bottom + spacing.ruleOffset))
                top = bottom + spacing.gap
            }
        }
        source = lyric.source
        parts = pieces
        pointSize = min(maximumSize, max(minimumSize, scale * font.pointSize))
        layout = placed
        clearance = spacing
    }

    /// A timed syllable is not necessarily another printed word. Never split
    /// an inflection, reading, Latin token, punctuation or literal gloss just
    /// because it contains a timestamp. Keep the source ranges for the ink.
    func arrivalGroups(_ words: [NSRange]) -> [NSRange] {
        guard let first = parts.first, let last = parts.last else { return [] }
        let starts = Set(words.map(\.location))
        var result: [NSRange] = []
        var start = first.source.location
        var end = NSMaxRange(first.source)
        for part in parts.dropFirst() {
            let at = part.source.location
            if part.breakBefore, starts.contains(at), at > start,
               let r = Range(part.source, in: source),
               source[r].contains(where: { $0.isLetter || $0.isNumber }),
               let l = Range(NSRange(location: start, length: end - start), in: source),
               source[l].contains(where: { $0.isLetter || $0.isNumber }) {
                result.append(NSRange(location: start, length: end - start))
                start = at
            }
            end = NSMaxRange(part.source)
        }
        result.append(NSRange(location: start, length: NSMaxRange(last.source) - start))
        return result
    }

    func rects(for range: NSRange) -> [CGRect] { marks(for: range).map(\.clip) }

    func marks(for range: NSRange) -> [Mark] {
        guard range.location >= 0, range.length > 0, range.location <= source.utf16.count - range.length,
              Range(range, in: source) != nil else { return [] }
        return layout.compactMap { row, transform, ruleY in
            var box = CGRect.null
            var before = -CGFloat.infinity, after = CGFloat.infinity
            for part in parts[row.indices] {
                let match = NSIntersectionRange(part.source, range)
                guard match.length > 0 else {
                    // Include untimed punctuation, overhangs and wide readings.
                    if box.isNull { before = max(before, part.box.maxX) }
                    else { after = min(after, part.box.minX) }
                    continue
                }
                if match == part.source { box = box.union(part.box); continue }
                // A true group reading has no per-letter timing. For an ordinary
                // substring ask the original shaped line for its caret offsets.
                guard part.note == nil else { return nil }
                let ink = part.base, start = match.location - part.source.location
                let x = CTLineGetOffsetForStringIndex(ink.line, start, nil)
                let end = CTLineGetOffsetForStringIndex(ink.line, start + match.length, nil)
                let left = start == 0 ? ink.bounds.minX : min(x, end)
                let right = NSMaxRange(match) == NSMaxRange(part.source) ? ink.bounds.maxX : max(x, end)
                // A caret inside a shaped token has no spare separator on that side.
                if start > 0 { before = ink.origin.x + left }
                if start + match.length < part.source.length { after = ink.origin.x + right }
                box = box.union(CGRect(x: ink.origin.x + left, y: ink.box.minY, width: right - left, height: ink.box.height))
            }
            guard !box.isEmpty else { return nil }
            // Reserve stroke at exposed bearings, never over a neighbouring base.
            let left = box.minX == row.box.minX ? Clearance.clipOutset : 0
            let right = box.maxX == row.box.maxX ? Clearance.clipOutset : 0
            let rect = box.applying(transform).insetBy(dx: 0, dy: -Clearance.clipOutset)
            let clip = CGRect(x: rect.minX - left, y: rect.minY, width: rect.width + left + right, height: rect.height)
            // Share each actual separator; never widen the redraw or arrival mask.
            let leading = min(clearance.x, max(0, box.minX - before) * transform.a / 2)
            let trailing = min(clearance.x, max(0, after - box.maxX) * transform.a / 2)
            let background = CGRect(x: clip.minX - leading, y: clip.minY - clearance.y,
                                    width: clip.width + leading + trailing, height: clip.height + 2 * clearance.y)
            let rule = CGRect(x: clip.minX, y: ruleY, width: clip.width, height: clearance.ruleHeight)
            return Mark(clip: clip, background: background, rule: rule)
        }
    }

    func draw(in cg: CGContext, color: UIColor, stroke: CGFloat = 0) {
        let matrix = cg.textMatrix
        defer { cg.textMatrix = matrix }
        for (row, transform, _) in layout {
            cg.saveGState()
            cg.concatenate(transform)
            cg.textMatrix = .identity
            cg.setFillColor(color.cgColor)
            cg.setStrokeColor(color.cgColor)
            cg.setLineJoin(.round)
            cg.setLineWidth(max(0, stroke) / transform.a)
            cg.setTextDrawingMode(stroke > 0 ? .fillStroke : .fill)
            for part in parts[row.indices] {
                cg.textPosition = part.base.origin
                CTLineDraw(part.base.line, cg)
                if let note = part.note {
                    cg.textPosition = note.origin
                    CTLineDraw(note.line, cg)
                }
            }
            cg.restoreGState()
        }
    }
}
