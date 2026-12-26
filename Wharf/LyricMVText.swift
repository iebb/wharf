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
    let direction: LyricMVDirection
    let inks: LyricMVInks
    var pageRole: LyricMVPages.Role? = nil
    var sunFrame: CGRect? = nil

    @State private var cache = MVTypesetter()

    var body: some View {
        let poster = cache.prepare(self)
        ViewThatFits(in: .horizontal) {
            if let poster, stage.width <= 0 || stage.width >= poster.minimumWidth {
                MVSurface(poster: poster, stage: stage, range: range, wholeLine: wholeLine, inks: inks,
                          sunFrame: sunFrame,
                          scale: reduceMotion || !direction.entryMotion ? 1 : min(max(0.84, scale), MVPoster.peak))
                    .frame(minWidth: poster.minimumWidth, idealWidth: poster.minimumWidth)
            }
            if pageRole == .column {
                // A horizontal substitute would read the two pages backwards.
                // Decline the whole spread in the stage's vertical ViewThatFits.
                Color.clear.frame(height: stage.height + 2)
            } else {
                MVParagraph(lyric: lyric, range: range, wholeLine: wholeLine,
                            size: fontSize, inks: inks, width: stage.width)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A font name alone isn't proof of script coverage. Test the actual local
/// face (not the implicit cascade used by a Latin font). Uncommon characters
/// beyond its repertoire still get Core Text's language-aware fallback.
@MainActor struct LyricMVFaces {
    let japanese, latin: UIFont
    let strongJapanese, strongLatin: UIFont
    let reading: UIFont

    /// Select one cut for the entire printed line, including the readings.
    /// Emphasis in the anchor never swaps a face or moves the baseline.
    init(anchor beat: LyricMVBeat, lyric: LyricWordText, readingSize: CGFloat) {
        let visible = NSMutableString(string: lyric.source)
        for ruby in lyric.ruby.reversed() {
            let base = (lyric.source as NSString).substring(with: ruby.base)
            visible.replaceCharacters(in: ruby.source, with: base + ruby.reading)
        }
        let text = visible as String
        func japaneseFace(_ names: [String], weight: UIFont.Weight) -> UIFont {
            for name in names {
                if let face = UIFont(name: name, size: 100), LyricMVDisplayFace.supports(text, in: face) { return face }
            }
            return .systemFont(ofSize: 100, weight: weight)
        }
        func designed(_ design: UIFontDescriptor.SystemDesign, weight: UIFont.Weight) -> UIFont {
            let system = UIFont.systemFont(ofSize: 100, weight: weight)
            guard let descriptor = system.fontDescriptor.withDesign(design) else { return system }
            return UIFont(descriptor: descriptor, size: 100)
        }
        let roman: UIFont
        switch beat {
        case .hush, .far, .page, .wide:
            japanese = japaneseFace(["HiraMinProN-W6", "HiraMinPro-W6", "YuMincho-Demibold", "HiraMinProN-W3",
                                     "HiraginoSans-W6"], weight: .semibold)
            roman = beat == .wide ? .systemFont(ofSize: 100, weight: .black, width: .expanded)
                                  : designed(.serif, weight: .medium)
        case .rush, .call, .returnHit:
            japanese = LyricMVDisplayFace.japaneseBlock(for: text)
            roman = .systemFont(ofSize: 100, weight: .black, width: .compressed)
        case .steps:
            japanese = japaneseFace(["HiraMaruProN-W4", "HiraMaruPro-W4", "HiraginoSans-W5"], weight: .medium)
            roman = designed(.rounded, weight: .heavy)
        }
        latin = LyricMVDisplayFace.supports(text, in: roman) ? roman : japanese
        strongJapanese = japanese
        strongLatin = latin
        reading = japanese.withSize(readingSize)
    }

    init(_ scene: LyricMVScene, text: String? = nil) {
        func face(_ names: [String], _ weight: UIFont.Weight, japanese: Bool) -> UIFont {
            let probe = Array((japanese ? "日あア" : "Aa").utf16)
            var glyphs = [CGGlyph](repeating: 0, count: probe.count)
            for name in names {
                guard let font = UIFont(name: name, size: 100),
                      CTFontGetGlyphsForCharacters(font as CTFont, probe, &glyphs, probe.count),
                      !glyphs.contains(0) else { continue }
                return font
            }
            return .systemFont(ofSize: 100, weight: weight)
        }
        func ja(_ names: [String], _ weight: UIFont.Weight) -> UIFont { face(names, weight, japanese: true) }
        func en(_ names: [String], _ weight: UIFont.Weight) -> UIFont { face(names, weight, japanese: false) }
        let mincho = ["HiraMinProN-W3", "HiraMinPro-W3", "YuMincho-Regular"]
        let gothic = ["HiraginoSans-W6", "HiraKakuProN-W6"]
        let black = ["HiraginoSans-W9", "HiraginoSans-W8", "HiraKakuStdN-W8", "HiraginoSans-W7"] + gothic
        switch scene {
        case .quiet:
            japanese = ja(mincho + ["HiraginoSans-W2", "HiraginoSans-W3"], .light)
            strongJapanese = ja(["HiraMinProN-W6", "HiraMinPro-W6", "YuMincho-Demibold"] + mincho + gothic, .semibold)
            latin = en(["Baskerville", "Georgia", "TimesNewRomanPSMT"], .regular)
            strongLatin = en(["Baskerville-SemiBold", "Georgia-Bold", "TimesNewRomanPS-BoldMT"], .semibold)
        case .rush:
            japanese = text.map { LyricMVDisplayFace.japaneseBlock(for: $0) } ?? ja(["HiraginoSans-W7"] + gothic, .heavy)
            strongJapanese = japanese
            latin = en(["AvenirNextCondensed-Heavy", "HelveticaNeue-CondensedBlack", "AvenirNext-Heavy"], .heavy)
            strongLatin = latin
        case .breath:
            japanese = ja(["HiraginoSans-W3", "HiraKakuProN-W3"], .regular)
            strongJapanese = ja(gothic, .semibold)
            latin = en(["AvenirNext-Regular", "HelveticaNeue"], .regular)
            strongLatin = en(["AvenirNext-DemiBold", "HelveticaNeue-Medium"], .semibold)
        case .returnHit:
            japanese = text.map { LyricMVDisplayFace.japaneseBlock(for: $0) } ?? ja(black, .black)
            strongJapanese = japanese
            latin = en(["GillSans-UltraBold", "Arial-Black", "AvenirNext-Heavy"], .black)
            strongLatin = latin
        }
        reading = ja(["HiraginoSans-W5"] + gothic, .semibold).withSize(42)
    }
}

/// A resize only recomposes the already shaped type. A new cover only
/// recolors it. Neither the current occurrence nor its phase is a shape key.
@MainActor private final class MVTypesetter {
    private var lyric: LyricWordText?
    private var size: CGFloat = 0
    private var groups = [NSRange]()
    private var direction: LyricMVDirection?
    private var pageRole: LyricMVPages.Role?
    private var prepared: MVPoster?
    private var largeReading: MVPoster?

    func prepare(_ input: LyricMVText) -> MVPoster? {
        let line = input.lyric
        if size != input.fontSize || groups != input.groups || direction != input.direction
            || pageRole != input.pageRole || lyric?.ruby != line.ruby || lyric?.source.utf8.elementsEqual(line.source.utf8) != true {
            lyric = line
            size = input.fontSize
            groups = input.groups
            direction = input.direction
            pageRole = input.pageRole
            prepared = MVPoster(line, size: size, groups: groups, direction: input.direction, pageRole: pageRole)
            largeReading = nil
        }
        // At small measures use a second cached proof. Measure its larger
        // ruby as part of the layout; never enlarge it over a neighbour.
        if let pointSize = prepared?.largerReading(in: input.stage) {
            if largeReading == nil {
                largeReading = MVPoster(line, size: size, groups: groups, direction: input.direction,
                                        pageRole: pageRole, readingSize: pointSize)
            }
            return largeReading
        }
        return prepared
    }
}

@MainActor private final class MVPoster {
    nonisolated static let peak: CGFloat = 1.08
    let lyric: LyricWordText
    let minimumWidth: CGFloat
    private let size, minimum, reserve: CGFloat
    private let direction: LyricMVDirection
    private let beat: LyricMVBeat?
    private let fonts: LyricMVFaces
    private let pageRole: LyricMVPages.Role?
    private let words: [Word]
    private let advance: [CGFloat]
    private let inset: CGFloat
    private let calls: LyricMVPages.Calls?

    /// All dimensions are hundredths of an em until placement. Include real
    /// overhangs (including those of fallback faces), not just advances.
    private struct Ink {
        let line: CTLine
        let width, origin, above, below: CGFloat
        let drawn: CGRect

        @MainActor init(_ text: String, font: UIFont, tracking: CGFloat = 0, japanese: Bool = false,
                        trimEnd: Bool = false) {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ]
            if japanese { attributes[NSAttributedString.Key(kCTLanguageAttributeName as String)] = "ja" }
            if tracking != 0, text.count > 1 { attributes[.kern] = tracking }
            let string = NSAttributedString(string: text, attributes: attributes)
            line = CTLineCreateWithAttributedString(string as CFAttributedString)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let hasInk = !bounds.isEmpty && !bounds.isInfinite && bounds.minX.isFinite && bounds.minY.isFinite
            origin = hasInk ? max(0, -bounds.minX) : 0
            let right = trimEnd ? bounds.maxX + 4 : max(advance, bounds.maxX)
            width = origin + (hasInk ? right : advance)
            above = hasInk ? max(0, bounds.maxY) : ascent
            below = hasInk ? max(0, -bounds.minY) : descent
            drawn = hasInk ? bounds : CGRect(x: 0, y: -descent, width: advance, height: ascent + descent)
        }
    }

    /// The two cuts share a fixed cell. A reading always travels with its own
    /// base and reserves the full width of even a much longer pronunciation.
    private struct Tile {
        let source: NSRange
        let base, strong: Ink
        let ruby: Ink?
        let japanese: Bool
        let lift: CGFloat
        var width: CGFloat { max(base.width, strong.width, ruby?.width ?? 0) }
        var cap: CGFloat { max(base.above, strong.above) }
        var above: CGFloat { cap + lift + (ruby.map { max(40, $0.above + $0.below + 7) } ?? 0) }
        func bounds(at x: CGFloat) -> CGRect {
            let body = base.drawn.offsetBy(dx: x + (width - base.width) / 2 + base.origin, dy: 0)
            guard let ruby else { return body }
            let note = ruby.drawn.offsetBy(dx: x + (width - ruby.width) / 2 + ruby.origin, dy: cap + 7 + ruby.below)
            var box = body.union(note)
            box.size.height = max(box.height, cap + 40 - box.minY)
            return box
        }
        var below: CGFloat { max(base.below, strong.below) }
    }

    private struct Word {
        let cue: NSRange?
        let space: CGFloat
        let first: Character
        var tiles: [(ink: Tile, x: CGFloat)] = []
        var width: CGFloat = 0
        var joinsLeft: Bool {
            if "、。！？!?.,:;）」』】》…ーぁぃぅぇぉっゃゅょァィゥェォッャュョ".contains(first) { return true }
            guard tiles.count == 1, let tile = tiles.first?.ink, tile.ruby == nil,
                  tile.japanese, tile.source.length == 1 else { return false }
            return "とをはがにのへでやもか".contains(first)
        }
        var opens: Bool { tiles.count == 1 && tiles.first?.ink.source.length == 1 && "（(「『【《".contains(first) }
    }

    init?(_ lyric: LyricWordText, size: CGFloat, groups: [NSRange], direction: LyricMVDirection,
          pageRole: LyricMVPages.Role?, readingSize: CGFloat = 27) {
        guard size.isFinite, size > 0, !lyric.source.isEmpty, lyric.source.utf16.count <= 512,
              !lyric.source.contains(where: \.isNewline) else { return nil }
        let cues = groups.compactMap { lyric.validatedRange($0) }
        let cut = direction.scene == .rush || (direction.scene == .returnHit && cues.count <= 2)
        // Reserve the reversal before any cue is active. A change in the
        // contrast policy, ink or current occurrence never reflows the line.
        let inset: CGFloat = cues.isEmpty ? 0 : (direction.theme == 1 ? 5.5 : (cut ? 6 : 0))
        let fallback: LyricMVBeat = switch direction.scene {
        case .quiet: .hush
        case .rush: .rush
        case .breath: .steps
        case .returnHit: .returnHit
        }
        let beat = direction.theme == 1 ? (direction.beat ?? fallback) : nil
        let fonts = beat.map { LyricMVFaces(anchor: $0, lyric: lyric, readingSize: readingSize) }
            ?? LyricMVFaces(direction.scene, text: lyric.source)
        guard var words = Self.words(in: lyric, cues: cues, scene: direction.scene, inset: inset, fonts: fonts, beat: beat),
              !words.isEmpty, words.count <= 96 else { return nil }
        let calls = direction.scene == .rush && pageRole == nil ? Self.repeatedCalls(words, source: lyric.source) : nil
        if beat == nil {
            if let calls { Self.setAnswer(&words, from: calls.end, source: lyric.source) }
            if pageRole == .answer { Self.setAnswer(&words, from: 0, source: lyric.source) }
        }
        self.fonts = fonts
        self.beat = beat
        self.pageRole = pageRole
        self.calls = calls
        self.lyric = lyric
        self.words = words
        self.size = size
        self.direction = direction
        self.inset = inset
        reserve = direction.entryMotion ? Self.peak : 1
        minimum = max(lyric.ruby.isEmpty ? 23 : 30, size * 0.65) / 100
        // Upright glyphs are measured on two rails, not by horizontal advance.
        let border = inset + (beat == .steps ? 10 : 0)
        minimumWidth = pageRole == .column ? 1 : ceil(((words.map(\.width).max() ?? 0) + 2 * border) * minimum * reserve + 4)
        var positions: [CGFloat] = [0]
        for word in words { positions.append((positions.last ?? 0) + word.space + word.width) }
        advance = positions
    }

    /// Preserve shaping inside a Latin word or kanji cluster. Split only at
    /// Character boundaries, never inside a reading or a timed occurrence.
    private static func words(in lyric: LyricWordText, cues: [NSRange], scene: LyricMVScene,
                              inset: CGFloat, fonts: LyricMVFaces, beat: LyricMVBeat?) -> [Word]? {
        let text = lyric.source
        // Joining and bidirectional scripts need a single native paragraph.
        if text.unicodeScalars.contains(where: { (0x0590...0x1CFF).contains($0.value) ||
            (0xFB1D...0xFEFC).contains($0.value) || $0.properties.isBidiControl }) { return nil }
        let starts = Set(cues.map(\.location))
        let boundaries = starts.union(cues.map { NSMaxRange($0) }).union(lyric.ruby.map { $0.source.location })
        var spans = lyric.ruby[...]
        var index = text.startIndex, offset = 0
        var words = [Word]()
        var spaces: CGFloat = 0
        let tracking: CGFloat = switch scene {
        case .quiet: beat == nil ? 10 : 4
        case .rush, .returnHit: 0
        case .breath: 4
        }
        let blockFace = scene == .rush || scene == .returnHit
        let romanTracking: CGFloat = beat == nil ? tracking * 0.45 : (beat == .wide ? -2.5 : (blockFace ? 0.5 : -2))
        func isJapanese(_ c: Character) -> Bool {
            guard let u = c.unicodeScalars.first else { return false }
            return u.properties.isIdeographic || (0x3000...0x30FF).contains(u.value) || (0xFF01...0xFF9F).contains(u.value)
        }
        func isKanji(_ c: Character) -> Bool { c.unicodeScalars.first?.properties.isIdeographic == true }
        func isLetter(_ c: Character) -> Bool {
            !isJapanese(c) && (c.isLetter || c.isNumber || c == "'" || c == "’")
        }
        while index < text.endIndex {
            let c = text[index]
            let source: NSRange
            let printed: String
            let ruby: Ink?
            if let span = spans.first, span.source.location == offset {
                guard let all = Range(span.source, in: text), let base = Range(span.base, in: text),
                      span.reading.utf16.count <= 128 else { return nil }
                source = span.base
                printed = String(text[base])
                ruby = Ink(span.reading, font: fonts.reading, japanese: true)
                index = all.upperBound
                offset = NSMaxRange(span.source)
                spans.removeFirst()
            } else {
                let start = index, location = offset
                // Keep a short literal aside together without swallowing a cue.
                if c == "（" || c == "(",
                   let close = text[index...].prefix(10).firstIndex(of: c == "（" ? "）" : ")"),
                   !text[text.index(after: index)..<close].contains(where: { $0 == "（" || $0 == "(" }),
                   !boundaries.contains(where: { $0 > location && $0 < location + text[index...close].utf16.count }) {
                    offset += text[index...close].utf16.count
                    index = text.index(after: close)
                } else {
                    // Shape contiguous timed kana and kanji as one word. Its
                    // neighbouring repeat remains a separate source interval.
                    let unit = beat != nil && starts.contains(location) && isJapanese(c)
                    repeat {
                        offset += text[index].utf16.count
                        text.formIndex(after: &index)
                    } while index < text.endIndex && !boundaries.contains(offset) &&
                        ((unit && isJapanese(text[index]) && !text[index].isWhitespace) ||
                         (isLetter(c) && isLetter(text[index])) || (isKanji(c) && isKanji(text[index])))
                }
                source = NSRange(location: location, length: offset - location)
                printed = String(text[start..<index])
                ruby = nil
            }
            let ja = printed.contains(where: isJapanese)
            let normal = ja ? fonts.japanese : fonts.latin
            let strong = ja ? fonts.strongJapanese : fonts.strongLatin
            let kern = ja ? tracking : (isLetter(c) ? romanTracking : 0)
            let trim = beat != nil && blockFace && index == text.endIndex && printed.last?.isPunctuation == true
            let base = Ink(printed, font: normal, tracking: kern, japanese: ja, trimEnd: trim)
            if c.isWhitespace { spaces += beat == nil ? base.width : (blockFace ? 20 : 24); continue }
            let active = normal == strong ? base : Ink(printed, font: strong, tracking: kern, japanese: ja)
            let lift: CGFloat = beat == nil && (scene == .quiet || (scene == .returnHit && inset == 0)) ? 6 : 0
            let tile = Tile(source: source, base: base, strong: active, ruby: ruby, japanese: ja, lift: lift)
            var cue = cues.first { NSIntersectionRange($0, source) == source }
            // A terminal unassigned stop belongs inside the answer's plate.
            // Never borrow a separately timed mark or extend a timed range.
            if beat == .rush, cue == nil, index == text.endIndex, spaces == 0, c.isPunctuation {
                cue = words.last?.cue
            }
            if cue == nil || cue != words.last?.cue {
                let timed = cue != nil || words.last?.cue != nil
                let separation: CGFloat = timed ? max(2 * inset + 2, tracking) : tracking
                let extra: CGFloat = beat == .steps ? 20 : 0
                words.append(Word(cue: cue, space: max(separation, spaces) + extra, first: c))
                spaces = 0
            }
            let last = words.count - 1
            let gap = words[last].tiles.isEmpty ? 0 : max(spaces, ja ? tracking : 0)
            let x = words[last].width + gap
            words[last].tiles.append((tile, x))
            words[last].width = x + tile.width
            spaces = 0
        }
        return words
    }

    /// A run of short identical calls can have a different typographic meter
    /// from its answer. Infer a repetition only at whole word boundaries; the
    /// text comparison never supplies the identity of a highlighted occurrence.
    private static func repeatedCalls(_ words: [Word], source: String) -> LyricMVPages.Calls? {
        let text = source as NSString
        return LyricMVPages.Calls(words.map { word in
            word.tiles.map { text.substring(with: $0.ink.source) }.joined()
        })
    }

    /// Give the answer actual black display faces, not a scaled-up copy of a
    /// call. Recompute the advances, retaining the original cue and ruby cells.
    private static func setAnswer(_ words: inout [Word], from start: Int, source: String) {
        let display = LyricMVFaces(.returnHit, text: source)
        for i in start..<words.count {
            var word = words[i]
            var delta: CGFloat = 0
            for j in word.tiles.indices {
                let (old, x) = word.tiles[j]
                let text = (source as NSString).substring(with: old.source)
                let terminal = i == words.count - 1 && j == word.tiles.count - 1 && text.last?.isPunctuation == true
                let run = Ink(text, font: old.japanese ? display.japanese : display.latin,
                              japanese: old.japanese, trimEnd: terminal)
                let tile = Tile(source: old.source, base: run, strong: run, ruby: old.ruby, japanese: old.japanese, lift: 0)
                word.tiles[j] = (tile, x + delta)
                delta += tile.width - old.width
            }
            word.width += delta
            words[i] = word
        }
    }

    private func length(_ part: Range<Int>) -> CGFloat {
        advance[part.upperBound] - advance[part.lowerBound] - words[part.lowerBound].space
    }

    /// A connector is not a headline: keep it with the previous Japanese
    /// word if they fit. The break moves, not the cue or its source interval.
    private func breaks(width: CGFloat) -> [Int] {
        var cuts = [0]
        for i in words.indices.dropFirst() {
            let word = words[i], prior = words[i - 1]
            let joined = (cuts.last ?? 0)..<(i + 1)
            if (prior.opens || (word.joinsLeft && (prior.tiles.last?.ink.japanese == true || word.first.isPunctuation))),
               (length(joined) + 2 * inset) * minimum <= width { continue }
            cuts.append(i)
        }
        cuts.append(words.count)
        return cuts
    }

    private struct Row {
        let part: Range<Int>
        let width, above, below: CGFloat
        var height: CGFloat { above + below }
        var ratio: CGFloat = 1
        var stretch: CGFloat = 1
        var x: CGFloat = 0
        var baseline: CGFloat = 0
    }

    private func row(_ part: Range<Int>) -> Row {
        var above: CGFloat = 0, below: CGFloat = 0
        for word in words[part] {
            for (tile, _) in word.tiles {
                above = max(above, tile.above)
                below = max(below, tile.below)
            }
        }
        // A single step can tip by 8° around its centre and sit 13% off
        // the baseline. Include the rotated plate, even while it waits.
        let border = inset + (beat == .steps ? 10 : 0)
        let rail = inset + (beat == .steps ? 23 : 0)
        return Row(part: part, width: length(part) + 2 * border, above: above + rail, below: below + rail)
    }

    private struct Layout {
        let stage: CGSize
        let height: CGFloat
        let rows: [Row]
        var upright: Upright?
    }

    private struct Upright {
        let columns: [Column]
        let ratio: CGFloat
    }

    private struct Column {
        struct Glyph {
            let normal, strong: Ink
            let cue: NSRange?
            let reading: Bool
            var y: CGFloat
        }
        var glyphs = [Glyph]()
        var body: CGFloat = 108
        var ruby: CGFloat = 0
        var padding: CGFloat = 0
        var width: CGFloat { body + ruby + 2 * padding }
        var height: CGFloat = 0
        var origin = CGPoint.zero
    }

    /// This setting is for short Japanese phrases, not arbitrary text turned
    /// sideways. Punctuation, long vowel marks and mixed scripts stay in the
    /// horizontal shaper. Only whole words can move to a different column.
    private lazy var pairedColumns = makeColumns(limit: 2)
    private lazy var spreadColumns = makeColumns(limit: 3)

    private func makeColumns(limit: Int) -> [Column]? {
        guard direction.scene == .quiet, pageRole == .column ||
            (pageRole == nil && beat != .wide && beat != .page && (2...9).contains(words.count)) else { return nil }
        func upright(_ letter: Character) -> Bool {
            guard let u = letter.unicodeScalars.first else { return false }
            return u.properties.isIdeographic || u.value == 0x3005 ||
                (0x3041...0x3096).contains(u.value) || (0x30A1...0x30FA).contains(u.value)
        }
        let source = lyric.source as NSString
        let parts: [Row]
        if pageRole == .column {
            // The whole phrase qualified before the split; a single group
            // on this page is still a column, including its own ruby rail.
            parts = [row(words.indices)]
        } else {
            let printed = words.flatMap(\.tiles).map { source.substring(with: $0.ink.source) }.joined()
            guard (5...(lyric.ruby.isEmpty ? 7 : 9)).contains(printed.count), printed.allSatisfy(upright),
                  lyric.ruby.allSatisfy({ $0.reading.allSatisfy(upright) }) else { return nil }
            let candidates = arrangements(width: .greatestFiniteMagnitude)
            let count = min(printed.count >= 6 ? limit : 2, candidates.count)
            guard count >= 2 else { return nil }
            parts = candidates[count - 1]
        }
        var result = [Column]()
        for part in parts {
            var column = Column()
            column.padding = inset
            for word in words[part.part] {
                column.height += inset
                for (tile, _) in word.tiles {
                    let base = source.substring(with: tile.source)
                    let note = lyric.ruby.first(where: { $0.base == tile.source })?.reading ?? ""
                    // Measure the two rails independently. A long pronunciation
                    // extends the cell, never the interval of a neighboring base.
                    let start = column.glyphs.count
                    var depth: CGFloat = 0
                    for (text, reading) in [(base, false), (note, true)] where !text.isEmpty {
                        let normal = reading ? fonts.reading : fonts.japanese
                        let strong = reading ? fonts.reading : fonts.strongJapanese
                        var glyphs = [Column.Glyph]()
                        var y: CGFloat = 0
                        for letter in text {
                            let cut = Ink(String(letter), font: normal, japanese: true)
                            let bold = normal == strong ? cut : Ink(String(letter), font: strong, japanese: true)
                            let width = max(cut.width, bold.width)
                            if reading { column.ruby = max(column.ruby, width + 10) }
                            else { column.body = max(column.body, width + 8) }
                            let small = "ぁぃぅぇぉっゃゅょァィゥェォッャュョ".contains(letter)
                            let pitch = max(reading ? normal.pointSize + 1 : 108,
                                            max(cut.above + cut.below, bold.above + bold.below) + 6)
                            let center = column.height + y + pitch / 2 - (small ? 3 : 0)
                            glyphs.append(.init(normal: cut, strong: bold, cue: word.cue, reading: reading, y: center))
                            y += pitch
                        }
                        // If the second rail is longer, recenter the base too.
                        if y > depth {
                            for i in start..<column.glyphs.count { column.glyphs[i].y += (y - depth) / 2 }
                            depth = y
                        }
                        for i in glyphs.indices { glyphs[i].y += (depth - y) / 2 }
                        column.glyphs += glyphs
                    }
                    column.height += depth
                }
                column.height += inset
            }
            result.append(column)
        }
        return result
    }

    private func vertical(in room: CGSize, stage: CGSize) -> Layout? {
        let narrow = room.height >= room.width * 0.78
        guard var columns = narrow ? pairedColumns : spreadColumns else { return nil }
        let spaces = CGFloat(columns.count - 1)
        let width = columns.reduce(CGFloat.zero) { $0 + $1.width }
        let floorRatio = max(0.30, minimum)
        let longest = columns.map(\.height).max() ?? 0
        if pageRole == .column {
            let ratio = min(room.width / width, room.height / max(1, longest))
            guard ratio >= floorRatio else { return nil }
            let height = ceil(longest * ratio * reserve + 4)
            columns[0].origin = CGPoint(x: (stage.width - width * ratio) / 2, y: (height - longest * ratio) / 2)
            return Layout(stage: stage, height: height, rows: [], upright: .init(columns: columns, ratio: ratio))
        }
        let step = min(narrow ? 152 : 16, max(0, (room.height / floorRatio - longest) / spaces))
        let depth = columns.indices.map { columns[$0].height + step * CGFloat($0) }.max() ?? 0
        let measure = narrow ? min(0.79, 0.60 * size / 39) : 0.90
        let leading: CGFloat = narrow ? 68 : 14
        let ratio = min(room.width * measure / (width + leading * spaces), room.height / depth)
        guard ratio >= floorRatio else { return nil }
        let gap = narrow ? leading * ratio : max(14 * ratio, min(210 * ratio, (room.width * 0.62 - width * ratio) / spaces))
        let occupied = width * ratio + spaces * gap
        let blank = room.width - occupied
        let align: CGFloat = narrow ? 0.07 : 0.72
        var right = (stage.width + room.width) / 2 - blank * (direction.mirrored ? align : 1 - align)
        let height = ceil(depth * ratio * reserve + 4)
        for i in columns.indices {
            right -= columns[i].width * ratio
            columns[i].origin = CGPoint(x: right, y: (height - depth * ratio) / 2 + step * CGFloat(i) * ratio)
            right -= gap
        }
        return Layout(stage: stage, height: height, rows: [], upright: .init(columns: columns, ratio: ratio))
    }

    /// Balance complete words at each plausible row count. Sum of squared
    /// measures penalizes both widows and overlong rows. This pass knows
    /// nothing about the playhead; an empty interval has identical geometry.
    private func arrangements(width: CGFloat) -> [[Row]] {
        let cuts = breaks(width: width)
        let count = cuts.count - 1
        var previous = [CGFloat](repeating: .infinity, count: count + 1)
        previous[0] = 0
        var paths = [[Int]](repeating: [], count: count + 1)
        var result = [[Row]]()
        for lines in 1...min(8, count) {
            var costs = [CGFloat](repeating: .infinity, count: count + 1)
            var next = [[Int]](repeating: [], count: count + 1)
            for end in lines...count {
                var split = lines - 1
                for begin in ((lines - 1)..<end).reversed() where previous[begin].isFinite {
                    let measure = length(cuts[begin]..<cuts[end])
                    let cost = previous[begin] + measure * measure
                    if cost < costs[end] {
                        costs[end] = cost
                        split = begin
                    }
                }
                next[end] = paths[split] + [cuts[split]]
            }
            let starts = next[count] + [words.count]
            result.append(starts.indices.dropLast().map { row(starts[$0]..<starts[$0 + 1]) })
            previous = costs
            paths = next
        }
        return result
    }

    /// On a tall sheet the opening and answer can share a diagonal. A
    /// shallow, wide proposal buys back the inset first and favors one long
    /// line. A large open canvas can carry display type well past phone size.
    private func fit(_ options: [[Row]], in room: CGSize, compact: Bool) -> (rows: [Row], gap: CGFloat) {
        let shallow = min(1, max(0, room.width / room.height / 2 - 1))
        let expansion = size / 39
        let ceiling, leading, fraction: CGFloat
        switch direction.scene {
        case .quiet:
            ceiling = max(54, min(108, room.width * 0.15)) * expansion
            leading = 46
            fraction = 0.82
        case .rush:
            ceiling = max(78, min(164, room.width * 0.23)) * expansion
            leading = 8
            fraction = 0.80
        case .breath:
            ceiling = beat == .steps ? max(room.width, room.height) : max(33, min(54, room.width * 0.073)) * expansion
            leading = beat == .steps ? 8 : 32
            fraction = beat == .steps ? 1 : 0.92
        case .returnHit:
            ceiling = max(room.width, room.height)
            leading = 7
            fraction = 1
        }
        var best: CGFloat = -.infinity
        var result = (rows: [Row](), gap: CGFloat(0))
        for var rows in options {
            let single = rows.count == 1
            let target = single && direction.scene == .rush ? 0.96 : fraction
            let fill = compact ? 1 : target + (1 - target) * shallow
            var height: CGFloat = 0
            for i in rows.indices {
                let answer = !single && i == rows.count - 1 && direction.scene == .quiet
                let limit = ceiling * (answer ? 1.15 : 1) / 100
                let fit = room.width * fill / max(1, rows[i].width)
                let ratio = min(fit, max(minimum, limit))
                rows[i].ratio = ratio
                height += rows[i].height * ratio
            }
            let smallest = rows.map(\.ratio).min() ?? 1
            if beat == .page {
                for i in rows.indices { rows[i].ratio = smallest }
                height = rows.reduce(CGFloat.zero) { $0 + $1.height * smallest }
            }
            let gap = (compact ? 5 : leading * (1 - shallow * 0.55)) * smallest
            let gutters = CGFloat(rows.count - 1)
            let squeeze = min(1, room.height / max(1, height + gap * gutters),
                              max(0, room.height - 2 * gutters) / max(1, height))
            let mean = rows.reduce(CGFloat.zero) { $0 + $1.ratio } / CGFloat(rows.count)
            // Favor the smallest letters over a single outsized fragment.
            // Extra cuts need to earn their place by improving legibility.
            let penalty = 1 + CGFloat(rows.count - 1) * 0.105
            let score = (smallest * 0.8 + mean * 0.2) * squeeze / penalty
            if score > best {
                best = score
                for i in rows.indices { rows[i].ratio *= squeeze }
                result = (rows, gap * squeeze)
            }
        }
        return result
    }

    /// A compact call-and-answer setting. A broad sheet gets one line of
    /// repeats, a taller one may use two. Never push a lone repeat into the
    /// answer just to balance the lengths, or split its terminal punctuation.
    private func callRows(in room: CGSize) -> (rows: [Row], gap: CGFloat)? {
        guard let calls else { return nil }
        var answer = row(calls.end..<words.count)
        let extent = room.width / max(1, answer.width)
        guard extent >= minimum else { return nil }
        var alternatives = [[row(0..<calls.end)]]
        if let split = calls.split, room.height > room.width * 0.95 ||
            (length(0..<calls.end) + inset * 2) * minimum > room.width {
            alternatives.insert([row(0..<split), row(split..<calls.end)], at: 0)
        }
        for var head in alternatives {
            let lines = head.count
            let span = head.map(\.width).max() ?? 1
            let height = head.reduce(CGFloat.zero) { $0 + $1.height }
            // Two long calls each get their own measure on a tall page; keep
            // the answer visibly larger and give it the full available width.
            let pair = lines == 2 && calls.longPair
            let balance: CGFloat = lines == 1 ? 0.43 : (pair ? 0.76 : 0.64)
            let gap = min(14, max(3, room.height * 0.036))
            let available = room.height - CGFloat(lines) * gap
            let ideal = min(extent * balance, available / (height + answer.height / balance))
            let ratio = max(minimum, min(ideal, room.width * (lines == 1 ? 0.99 : 0.86) / max(1, span)))
            let final = min(extent, (available - ratio * height) / answer.height)
            guard span * ratio <= room.width, final >= ratio else { continue }
            for i in head.indices { head[i].ratio = ratio }
            answer.ratio = final
            // A wider cut for the answer on a low canvas, with all extents
            // (including the cue plate) measured before anchoring the row.
            if lyric.ruby.isEmpty {
                answer.stretch = min(1.24, extent / final)
                let stretch = pair ? 1 : min(1.18, room.width / max(1, span * ratio))
                for i in head.indices { head[i].stretch = stretch }
            }
            return (head + [answer], gap)
        }
        return nil
    }

    private func horizontal(in room: CGSize) -> (rows: [Row], gap: CGFloat) {
        if beat == .wide || (beat == .far && pageRole == .horizontal) {
            // Fit the whole horizon first. Below poster size prefer a
            // balanced wrap to shrinking or breaking a timed syllable.
            var band = row(words.indices)
            band.ratio = min(room.width / max(1, band.width), room.height / max(1, band.height))
            if band.ratio >= max(0.32, minimum) { return ([band], 0) }
        }
        if pageRole == .calls || pageRole == .answer {
            // The spread already chose the row breaks. Fill the page with
            // this row, including the reversal inset and entrance reserve.
            var band = row(words.indices)
            band.ratio = min(room.width / max(1, band.width), room.height / max(1, band.height))
            if band.ratio >= minimum { return ([band], 0) }
        }
        if let setting = callRows(in: room) { return setting }
        let options = arrangements(width: room.width)
        let setting = fit(options, in: room, compact: false)
        if setting.rows.contains(where: { $0.ratio < minimum }) {
            return fit(options, in: room, compact: true)
        }
        return setting
    }

    // SwiftUI can probe ideal and offered widths in the same pass.
    private var layouts = [Layout]()

    func height(in stage: CGSize) -> CGFloat { layout(in: stage).height }

    func largerReading(in stage: CGSize) -> CGFloat? {
        guard beat != nil, !lyric.ruby.isEmpty, stage.width > 0, stage.height > 0 else { return nil }
        let proof = layout(in: stage)
        let ratio = proof.upright?.ratio ?? proof.rows.filter { row in
            words[row.part].contains { word in word.tiles.contains { $0.ink.ruby != nil } }
        }.map(\.ratio).min() ?? 1
        let target = min(18, max(12, 12 * size / 39))
        return ratio * fonts.reading.pointSize < target ? target / minimum : nil
    }

    private func layout(in stage: CGSize) -> Layout {
        if let cached = layouts.last(where: { $0.stage == stage }) { return cached }
        // Budget for the integral backing height too. A fractional proposal
        // must not lose the entire composition to a one-pixel rounding error.
        let room = CGSize(width: max(1, stage.width - 4) / reserve, height: max(1, floor(stage.height) - 5) / reserve)
        let result: Layout
        if let upright = vertical(in: room, stage: stage) {
            result = upright
        } else if pageRole == .column {
            result = Layout(stage: stage, height: stage.height + 2, rows: [])
        } else {
            result = horizontalLayout(in: room, stage: stage)
        }
        if layouts.count >= 3 { layouts.removeFirst() }
        layouts.append(result)
        return result
    }

    private func horizontalLayout(in room: CGSize, stage: CGSize) -> Layout {
        let setting = horizontal(in: room)
        var rows = setting.rows
        var y: CGFloat = 0
        for i in rows.indices {
            if i > 0 { y += max(2, setting.gap) }
            let row = rows[i]
            // Report the actual required height if even the compact setting
            // can't fit. The outer ViewThatFits can then use the reader.
            let ratio = min(room.width / max(1, row.width), max(minimum, row.ratio))
            let space = max(0, room.width - row.width * ratio * row.stretch)
            let anchor: CGFloat = switch direction.scene {
            case .quiet:
                if beat == .wide || beat == .page || pageRole == .horizontal { 0.5 }
                else { rows.count > 1 ? 0.06 + 0.88 * CGFloat(i) / CGFloat(rows.count - 1) : 0.09 }
            case .rush:
                if beat == .rush || pageRole == .calls || pageRole == .answer { 0.5 }
                else if calls != nil && rows.count == 2 && room.width < 3 * room.height { 0.5 }
                else { i.isMultiple(of: 2) ? 0.02 : 0.98 }
            case .breath: 0.5
            case .returnHit: rows.count > 1 ? (i.isMultiple(of: 2) ? 0.12 : 0.88) : 0.5
            }
            rows[i].ratio = ratio
            rows[i].x = (stage.width - room.width) / 2 + space * (direction.mirrored ? 1 - anchor : anchor)
            rows[i].baseline = y + row.above * ratio
            y += row.height * ratio
        }
        let height = ceil(y * reserve + 4)
        for i in rows.indices { rows[i].baseline += (height - y) / 2 }
        return Layout(stage: stage, height: height, rows: rows)
    }

    /// Color and plate are evaluated at paint time only. A gap has neither a
    /// current word nor a block. Line timing never creates a word-sized plate.
    private struct Mark {
        let range: NSRange?
        let wholeLine, reverse: Bool
        var waiting, current: CGColor
        let paper: CGColor
        var reading: CGColor? = nil

        func matches(_ cue: NSRange?) -> Bool { range != nil && range == cue }
        func color(_ cue: NSRange?, ruby: Bool = false) -> CGColor {
            // A reversed cue has its own opaque backing, not the sun.
            if reverse && matches(cue) { return paper }
            if ruby, let reading { return reading }
            return wholeLine || matches(cue) ? current : waiting
        }
    }

    private func draw(_ setting: Upright, in cg: CGContext, mark: Mark) {
        for column in setting.columns {
            cg.saveGState()
            cg.translateBy(x: column.origin.x, y: column.origin.y)
            cg.scaleBy(x: setting.ratio, y: -setting.ratio)
            func position(_ glyph: Column.Glyph, _ run: Ink) -> CGPoint {
                let center = glyph.reading ? column.body + column.ruby / 2 + 2 : column.body / 2
                return CGPoint(x: column.padding + center - run.width / 2 + run.origin,
                               y: -glyph.y - (run.above - run.below) / 2)
            }
            // The reading rail belongs to the original cue. Union the ink on
            // both rails before drawing anything, not one box per glyph.
            if mark.reverse {
                var box = CGRect.null
                for glyph in column.glyphs where mark.matches(glyph.cue) {
                    let point = position(glyph, glyph.strong)
                    box = box.union(glyph.strong.drawn.offsetBy(dx: point.x, dy: point.y))
                }
                if !box.isNull {
                    cg.setFillColor(mark.current)
                    cg.fill(box.insetBy(dx: -inset, dy: -inset))
                }
            }
            for glyph in column.glyphs {
                let run = mark.wholeLine || mark.matches(glyph.cue) ? glyph.strong : glyph.normal
                cg.setFillColor(mark.color(glyph.cue, ruby: glyph.reading))
                cg.textPosition = position(glyph, run)
                CTLineDraw(run.line, cg)
            }
            cg.restoreGState()
        }
    }

    func draw(in cg: CGContext, bounds: CGRect, stage: CGSize, range: NSRange?, wholeLine: Bool,
              inks: LyricMVInks, sunFrame: CGRect?, scale: CGFloat) {
        let layout = layout(in: stage)
        let anchor = direction.theme == 1
        var mark = Mark(range: range, wholeLine: wholeLine,
                        reverse: !wholeLine && range != nil && inset > 0 && (!anchor || inks.block),
                        waiting: (anchor ? inks.muted : inks.ink).uiColor.cgColor,
                        current: (anchor ? inks.ink : inks.accent).uiColor.cgColor,
                        paper: inks.ground.uiColor.cgColor)
        draw(layout, in: cg, bounds: bounds, mark: mark, scale: scale)
        guard let sun = inks.sun else { return }
        let path = sun.path(in: sunFrame ?? bounds, mirrored: direction.mirrored)
        guard path.boundingBoxOfPath.intersects(bounds) else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.beginPath()
        cg.addPath(path)
        cg.clip()
        // Opaque stock first, then the very same glyphs in the counter-ink.
        // Establish the clip before applying the sheet entrance transform.
        cg.setFillColor(inks.motif.uiColor.cgColor)
        cg.fill(bounds)
        mark.waiting = sun.counter.uiColor.cgColor
        mark.reading = mark.waiting
        if wholeLine { mark.current = sun.lineInk.uiColor.cgColor }
        draw(layout, in: cg, bounds: bounds, mark: mark, scale: scale)
    }

    private func draw(_ layout: Layout, in cg: CGContext, bounds: CGRect, mark: Mark, scale: CGFloat) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.textMatrix = .identity
        // Only the entire sheet can enter, once. A cue never moves its peers.
        cg.translateBy(x: bounds.midX, y: bounds.midY)
        cg.scaleBy(x: scale, y: scale)
        cg.translateBy(x: -layout.stage.width / 2, y: -layout.height / 2)
        if let upright = layout.upright {
            draw(upright, in: cg, mark: mark)
            return
        }
        for row in layout.rows {
            cg.saveGState()
            cg.translateBy(x: row.x, y: row.baseline)
            cg.scaleBy(x: row.ratio * row.stretch, y: -row.ratio)
            let origin = advance[row.part.lowerBound] + words[row.part.lowerBound].space
            for i in row.part {
                let word = words[i]
                let left = inset + (beat == .steps ? 10 : 0) + advance[i] + word.space - origin
                let active = mark.wholeLine || mark.matches(word.cue)
                // Static rhythm, not a per-hit transform. Never rotate a long
                // word, a reading or anything beyond the measured envelope.
                let step = beat == .steps && word.tiles.count == 1 && word.width <= 120 &&
                    word.tiles[0].ink.ruby == nil && word.tiles[0].ink.above + word.tiles[0].ink.below <= 120
                if step {
                    let tile = word.tiles[0].ink
                    let center = CGPoint(x: left + word.width / 2, y: (tile.above - tile.below) / 2)
                    cg.saveGState()
                    cg.translateBy(x: center.x, y: center.y + (i.isMultiple(of: 2) ? -13 : 13))
                    let degrees: CGFloat = i.isMultiple(of: 2) ? 7 : -8
                    cg.rotate(by: degrees * .pi / 180)
                    cg.translateBy(x: -center.x, y: -center.y)
                }
                defer { if step { cg.restoreGState() } }
                if active && mark.reverse {
                    var box = CGRect.null
                    for (tile, x) in word.tiles { box = box.union(tile.bounds(at: left + x)) }
                    cg.setFillColor(mark.current)
                    cg.fill(box.insetBy(dx: -inset, dy: -inset))
                }
                for (tile, x) in word.tiles {
                    let lift = active ? tile.lift : 0
                    func paint(_ run: Ink, y: CGFloat, reading: Bool = false) {
                        cg.setFillColor(mark.color(word.cue, ruby: reading))
                        cg.textPosition = CGPoint(x: left + x + (tile.width - run.width) / 2 + run.origin, y: y + lift)
                        CTLineDraw(run.line, cg)
                    }
                    paint(active ? tile.strong : tile.base, y: 0)
                    if let ruby = tile.ruby { paint(ruby, y: tile.cap + 7 + ruby.below, reading: true) }
                }
            }
            cg.restoreGState()
        }
    }
}

private struct MVSurface: UIViewRepresentable {
    let poster: MVPoster
    let stage: CGSize
    let range: NSRange?
    let wholeLine: Bool
    let inks: LyricMVInks
    let sunFrame: CGRect?
    let scale: CGFloat

    private func room(for width: CGFloat) -> CGSize {
        let available = stage.width > 0 ? min(stage.width, width) : width
        return CGSize(width: available, height: stage.height > 0 ? stage.height : available * 1.25)
    }

    final class Plate: UIView {
        var input: MVSurface?
        var validated: NSRange?

        override func draw(_ rect: CGRect) {
            guard let input, let cg = UIGraphicsGetCurrentContext() else { return }
            input.poster.draw(in: cg, bounds: bounds, stage: input.room(for: bounds.width), range: validated,
                              wholeLine: input.wholeLine, inks: input.inks, sunFrame: input.sunFrame, scale: input.scale)
        }
    }

    func makeUIView(context: Context) -> Plate {
        let view = Plate(frame: .zero)
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ view: Plate, context: Context) {
        let prior = view.input
        let reflow = prior?.poster !== poster || prior?.stage != stage || prior?.sunFrame != sunFrame
            || (prior?.inks.sun == nil) != (inks.sun == nil)
        view.input = self
        if reflow { view.invalidateIntrinsicContentSize() }
        if reflow || prior?.range != range { view.validated = poster.lyric.validatedRange(range) }
        if reflow || prior?.range != range || prior?.wholeLine != wholeLine || prior?.scale != scale || prior?.inks != inks {
            view.setNeedsDisplay()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Plate, context: Context) -> CGSize? {
        let offered = proposal.width ?? stage.width
        let width = offered.isFinite ? max(offered, poster.minimumWidth) : poster.minimumWidth
        let space = room(for: width)
        // Keep the same optical centre and report genuine overflow. Small
        // horizontal words need the rest of their allocated stage for the disc.
        let height = max(poster.height(in: space), inks.sun == nil ? 0 : floor(space.height))
        return CGSize(width: width, height: height)
    }
}

/// Native wrapping for joining scripts and words longer than the entire
/// stage. Preserve the literal notation if a single annotation cannot fit.
private struct MVParagraph: UIViewRepresentable {
    let lyric: LyricWordText
    let range: NSRange?
    let wholeLine: Bool
    let size: CGFloat
    let inks: LyricMVInks
    let width: CGFloat

    func makeUIView(context: Context) -> UILabel {
        let view = UILabel()
        view.isAccessibilityElement = false
        view.isUserInteractionEnabled = false
        view.numberOfLines = 0
        view.lineBreakMode = .byWordWrapping
        view.textAlignment = .center
        return view
    }

    func updateUIView(_ view: UILabel, context: Context) {
        let font = UIFont.systemFont(ofSize: size, weight: .medium)
        let waiting = (wholeLine ? inks.ink : inks.muted).uiColor
        let text = NSMutableAttributedString(string: lyric.source, attributes: [
            .font: font, .foregroundColor: waiting
        ])
        let active = wholeLine ? nil : lyric.validatedRange(range)
        let current = (inks.block ? inks.ground : inks.ink).uiColor
        if let active {
            text.addAttribute(.foregroundColor, value: current, range: active)
            if inks.block { text.addAttribute(.backgroundColor, value: inks.ink.uiColor, range: active) }
        }
        for span in lyric.ruby.reversed() {
            let selected = active.map { NSIntersectionRange($0, span.base) == span.base } ?? false
            let color = selected ? current : waiting
            let reading = CTRubyAnnotationCreateWithAttributes(.center, .none, .before, span.reading as CFString, [
                kCTRubyAnnotationSizeFactorAttributeName as String: 0.5,
                kCTForegroundColorAttributeName as String: color.cgColor
            ] as CFDictionary)
            let base = NSMutableAttributedString(attributedString: text.attributedSubstring(from: span.base))
            base.addAttribute(NSAttributedString.Key(kCTRubyAnnotationAttributeName as String), value: reading,
                              range: NSRange(location: 0, length: base.length))
            let line = CTLineCreateWithAttributedString(base as CFAttributedString)
            if width > 0, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) <= width {
                text.replaceCharacters(in: span.source, with: base)
            }
        }
        view.attributedText = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }
}
