import CoreText
import UIKit

/// Source offsets are never offsets into the spoken or flattened string. A visual
/// word is a wrapping/arrival unit, not a replacement for its vocal intervals.
@MainActor struct PosterPairText {
    typealias Beat = LyricMVCue.Interval
    nonisolated static let em: CGFloat = 100

    struct Glyphs {
        let line: CTLine
        let bounds: CGRect
        let advance: CGFloat
        let text: String
        let face: UIFont

        init(_ text: String, _ face: UIFont, tracking: CGFloat = 0) {
            self.text = text
            self.face = face
            let value = NSMutableAttributedString(string: text, attributes: [
                .font: face, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                NSAttributedString.Key(kCTLanguageAttributeName as String): "ja"
            ])
            if tracking > 0, let last = text.last {
                value.addAttribute(.kern, value: tracking,
                                   range: NSRange(location: 0, length: text.utf16.count - last.utf16.count))
            }
            line = CTLineCreateWithAttributedString(value as CFAttributedString)
            var up: CGFloat = 0, down: CGFloat = 0
            advance = CGFloat(CTLineGetTypographicBounds(line, &up, &down, nil))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            bounds = ink.isEmpty || ink.isInfinite ? CGRect(x: 0, y: -down, width: advance, height: up + down) : ink
        }

        /// Expand the *spacing*, never the glyphs. A Japanese group reading
        /// spreads halfway toward the natural width of its own base.
        func spread(to width: CGFloat) -> Self {
            guard text.count > 1, width > advance + 0.1 else { return self }
            let candidate = Self(text, face, tracking: (width - advance) / CGFloat(text.count - 1))
            return max(candidate.advance, candidate.bounds.width) <= width + 0.1 ? candidate : self
        }

        func draw(in cg: CGContext, at x: CGFloat, baseline: CGFloat, size: CGFloat) {
            cg.saveGState()
            cg.translateBy(x: x, y: baseline)
            cg.scaleBy(x: size / PosterPairText.em, y: -size / PosterPairText.em)
            cg.textMatrix = .identity
            cg.textPosition = .zero
            CTLineDraw(line, cg)
            cg.restoreGState()
        }
    }

    /// Both cuts print at the same origin. Fit the full ink envelope even
    /// when the wider advance and the furthest overhang are different cuts.
    struct Cuts {
        let plain, bold: Glyphs
        var advance: CGFloat { max(plain.advance, bold.advance) }
        var bounds: CGRect { plain.bounds.union(bold.bounds) }

        func spread(to width: CGFloat) -> Self {
            let a = plain.spread(to: width)
            return Self(plain: a, bold: plain.face == bold.face ? a : bold.spread(to: width))
        }
    }

    struct Part {
        let source: NSRange
        let beat: Beat?
        let plain, bold: Glyphs
        let reading: Cuts?
        var note: Glyphs? { reading?.plain }
        let x, width: CGFloat
    }

    struct Word {
        let index: Int
        let separator: String
        let gap: CGFloat
        let phrase: Bool
        let parts: [Part]
        let width: CGFloat
        var start: Double? { parts.lazy.compactMap(\.beat).first?.start }
        var end: Double? { parts.reversed().lazy.compactMap(\.beat).first?.end }

        /// Reserve readings *before* choosing the row split. A wide reading
        /// can borrow room over its own suffix, but not the next sign. Leave
        /// unannotated kana on the original baseline, with no inserted spaces.
        func measure(size: CGFloat, ruby: CGFloat, spread: Bool = false) -> (width: CGFloat, notes: [CGRect], glyphs: [Cuts]) {
            let marked = parts.filter { $0.note != nil }
            let natural = width * size
            guard !marked.isEmpty else { return (natural, [], []) }
            let air = ruby * 0.06
            let notes = marked.compactMap { part -> Cuts? in
                guard let note = part.reading else { return nil }
                let base = part.width * size * PosterPairText.em / ruby
                return spread ? note.spread(to: (base + note.advance) / 2) : note
            }
            let widths = notes.map { max($0.advance, $0.bounds.width) * ruby / PosterPairText.em }
            var remaining = widths.reduce(0, +) + air * CGFloat(notes.count - 1)
            if spread, remaining > natural && notes.count > 1 {
                return measure(size: size, ruby: ruby)
            }
            let total = max(natural, remaining)
            var result = [CGRect]()
            var left: CGFloat = 0
            for part in marked {
                let mid = (total - natural) / 2 + (part.x + part.width / 2) * size
                let w = widths[result.count]
                let x = max(left, min(mid - w / 2, total - remaining))
                result.append(CGRect(x: x, y: 0, width: w, height: ruby))
                left = x + w + air
                remaining -= w + air
            }
            return (total, result, notes)
        }
    }

    let words: [Word]
    let ascent, descent, rubyAscent, rubyDescent: CGFloat
    let trailing: CGFloat
    let timed: Bool
    let latin, japanese: Bool

    private struct Unit {
        var range: NSRange
        var text, separator: String
    }

    private static func units(_ lyric: LyricWordText, beats: [Beat]) -> [Unit] {
        let pieces = LyricMVPages.words(lyric, groups: beats.map(\.range))
        // An unresolved pronunciation is literal lyric text. Do not split its
        // brackets across signs or turn the characters inside into ruby.
        let literal = lyric.source.matches(of: #/[\p{sc=Han}々]*(?:\([\p{sc=Hiragana}\p{sc=Katakana}ー]+\)|（[\p{sc=Hiragana}\p{sc=Katakana}ー]+）)/#)
            .map { NSRange($0.range, in: lyric.source) }
        var hosts = [NSRange]()
        if lyric.source.contains("て") {
            let raw = lyric.source as NSString
            raw.enumerateSubstrings(in: NSRange(location: 0, length: raw.length), options: .byWords) { word, range, _, _ in
                if let word, word.first == "て", word.count > 1 { hosts.append(range) }
            }
        }
        var result = [Unit]()
        var offset = 0
        for part in pieces {
            let range = NSRange(location: offset, length: part.end - offset)
            defer { offset = part.end }
            if var last = result.last, let before = last.text.last, let after = part.text.first,
               part.separator.isEmpty {
                let lhs = beats.last { NSIntersectionRange(last.range, $0.range).length > 0 }
                let rhs = beats.first { NSIntersectionRange(range, $0.range).length > 0 }
                let rest = lhs.flatMap { a in rhs.map { $0.start > a.end.nextUp } } ?? false
                let literalPair = literal.contains { $0.location < offset && NSMaxRange($0) > offset }
                let punctuation = part.text.allSatisfy(\.isPunctuation) || last.text.allSatisfy(\.isPunctuation)
                let beginsWord = hosts.contains { $0.location == offset }
                let insideWord = hosts.contains { $0.location < offset && offset < NSMaxRange($0) }
                let ending = part.text.count == 1 && LyricAnnotation.isKana(after) ||
                    ["って", "んで", "べて", "じて"].contains(part.text)
                let suffix = !before.isPunctuation && !beginsWord && (ending || insideWord)
                let latin = !LyricMVPages.upright(before) && !LyricMVPages.upright(after) &&
                    (before.isLetter || before.isNumber || "'’-".contains(before)) &&
                    (after.isLetter || after.isNumber || "'’-".contains(after))
                if literalPair || punctuation || latin || (!rest && (suffix || before == "っ" || before == "ッ")) {
                    last.range = NSUnionRange(last.range, range)
                    last.text += part.text
                    result[result.count - 1] = last
                    continue
                }
            }
            result.append(Unit(range: range, text: part.text, separator: part.separator))
        }
        return result
    }

    static func gap(_ string: String, latin: Bool) -> CGFloat {
        string.reduce(CGFloat.zero) { x, c in
            switch c {
            case "　", "\u{2003}": x + 1
            case "\t": x + 2
            case "\u{2009}": x + 0.2
            default: x + (latin ? 0.3 : 0.5)
            }
        }
    }

    init?(_ lyric: LyricWordText, beats: [Beat], route: Bool, latin: Bool) {
        self.init(lyric, beats: beats, theme: route ? 23 : 14, latin: latin)
    }

    init?(_ lyric: LyricWordText, beats: [Beat], theme: Int, latin: Bool, japaneseSong: Bool = false) {
        let source = lyric.source
        guard source.utf16.count <= 1024, beats.count <= 96,
              !source.contains(where: \.isNewline),
              !source.unicodeScalars.contains(where: { $0.properties.isBidiControl || (0x590...0x8ff).contains($0.value) })
        else { return nil }
        let units = Self.units(lyric, beats: beats)
        guard !units.isEmpty, units.count <= 64 else { return nil }
        // A missing reading glyph changes the face of the entire line. All
        // CTLines are shaped at one em; the drawing scales them to print size.
        let content = units.map(\.text).joined() + lyric.ruby.map { $0.placement.reading }.joined()
        let faces = PosterPairFaces.pair(style: theme, content: content, size: Self.em)
        func shape(_ text: String) -> Cuts {
            let a = Glyphs(text, faces.regular)
            return Cuts(plain: a, bold: faces.live == faces.regular ? a : Glyphs(text, faces.live))
        }
        let usesLatin = latin || content.contains(#/\p{sc=Latin}|[0-9]/#)
        self.latin = usesLatin
        japanese = japaneseSong || content.contains(#/[\p{sc=Hiragana}\p{sc=Katakana}]/#)
        let raw = source as NSString
        let cuts = Set(beats.flatMap { [$0.range.location, NSMaxRange($0.range)] })
        var up: CGFloat = 0, down: CGFloat = 0.02, above: CGFloat = 0, below: CGFloat = 0
        var result = [Word]()
        for (index, unit) in units.enumerated() {
            var parts = [Part]()
            var x: CGFloat = 0, rightEdge: CGFloat = 0
            var pending = ""
            func add(_ range: NSRange, reading: String? = nil) {
                guard range.length > 0 else { return }
                let text = raw.substring(with: range)
                if text.allSatisfy(\.isWhitespace) { pending += text; return }
                if !parts.isEmpty { x += Self.gap(pending, latin: usesLatin) }
                pending = ""
                let cuts = shape(text)
                let base = cuts.spread(to: cuts.advance)
                let box = base.bounds
                up = max(up, box.maxY / Self.em)
                down = max(down, -box.minY / Self.em)
                let note = reading.map(shape)
                if let ink = note?.bounds {
                    above = max(above, ink.maxY / Self.em)
                    below = max(below, -ink.minY / Self.em)
                }
                let width = cuts.advance / Self.em
                x = max(x, -box.minX / Self.em)
                rightEdge = max(rightEdge, x + box.maxX / Self.em)
                let interval = beats.first { NSIntersectionRange($0.range, range).length > 0 }
                parts.append(Part(source: range, beat: interval, plain: base.plain, bold: base.bold,
                                  reading: note, x: x, width: width))
                x += width
            }
            // Split only at real source boundaries. Shape a Latin run whole,
            // including combining characters, instead of measuring code units.
            func plain(_ from: Int, _ to: Int) {
                guard to > from else { return }
                let range = NSRange(location: from, length: to - from)
                var start = from, p = from, space = false
                for ch in raw.substring(with: range) {
                    if cuts.contains(p) || space != ch.isWhitespace {
                        add(NSRange(location: start, length: p - start))
                        start = p
                    }
                    space = ch.isWhitespace
                    p += ch.utf16.count
                }
                add(NSRange(location: start, length: to - start))
            }
            var start = unit.range.location
            for ruby in lyric.ruby where NSIntersectionRange(unit.range, ruby.source).length > 0 {
                guard NSIntersectionRange(unit.range, ruby.source) == ruby.source else { return nil }
                plain(start, ruby.source.location)
                plain(ruby.base.location, ruby.placement.base.location)
                add(ruby.placement.base, reading: ruby.placement.reading)
                plain(NSMaxRange(ruby.placement.base), NSMaxRange(ruby.base))
                start = NSMaxRange(ruby.source)
            }
            plain(start, NSMaxRange(unit.range))
            guard !parts.isEmpty else { return nil }
            x = max(x, rightEdge)
            let pause = (parts.compactMap(\.beat).first?.start ?? 0) - (result.last?.end ?? 0)
            let phrase = !unit.separator.isEmpty || pause >= 0.1 || (index > 0 && units[index - 1].text.last?.isPunctuation == true)
            result.append(Word(index: index, separator: unit.separator, gap: Self.gap(unit.separator, latin: usesLatin),
                               phrase: phrase, parts: parts, width: x))
        }
        words = result
        trailing = Self.gap(String(source.reversed().prefix(while: \.isWhitespace)), latin: usesLatin)
        timed = !beats.isEmpty
        ascent = up
        descent = down
        rubyAscent = above
        rubyDescent = below
    }
}
