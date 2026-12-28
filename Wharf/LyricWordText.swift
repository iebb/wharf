import CoreText
import SwiftUI
import UIKit

/// Index the original display line, never the model's tokens or the spoken label.
struct LyricWordText: Sendable {
    struct Ruby: Sendable, Equatable {
        let source: NSRange
        let base: NSRange
        let reading: String

        /// Only the mark drawn above the line. An inline group such as
        /// ｜待つ《まつ》 still consumes its full source, prints and times 待つ,
        /// and speaks まつ, but the mark is ま over the original range of 待.
        struct Placement: Sendable, Equatable {
            let base: NSRange
            let reading: String
        }
        private(set) var placement: Placement

        init(source: NSRange, base: NSRange, reading: String) {
            self.source = source
            self.base = base
            self.reading = reading
            placement = Placement(base: base, reading: reading)
        }

        fileprivate func aligned(in text: String) -> Self? {
            guard let word = Range(base, in: text), let stem = JapaneseReadingSuggestions.Stem(text[word]),
                  let kana = stem.reading(in: reading) else { return nil }
            let target = NSRange(stem.kanji.startIndex..<stem.kanji.endIndex, in: text)
            // A plain suggestion has no markup to remove. Leave its surrounding
            // kana as ordinary glyphs, just like a stem supplied by the model.
            if source == base { return Self(source: target, base: target, reading: kana) }
            var group = self
            group.placement = Placement(base: target, reading: kana)
            return group
        }

        /// Suggestions may collapse only the indicated base and, optionally,
        /// the same reading in parentheses. Never hide adjacent lyric text.
        fileprivate func isValidSuggestion(in text: String) -> Bool {
            guard base.location == source.location, base.length <= source.length,
                  let full = LyricWordText.characterRange(source, in: text),
                  let word = LyricWordText.characterRange(base, in: text),
                  text[word].allSatisfy(\.isLetter), !reading.isEmpty, reading.allSatisfy(LyricAnnotation.isKana)
            else { return false }
            let suffix = text[word.upperBound..<full.upperBound]
            return suffix.isEmpty || suffix == "（\(reading)）" || suffix == "(\(reading))"
        }
    }

    let source: String
    let ruby: [Ruby]
    let spoken: String

    init(_ source: String, showsReadings: Bool, suggestions: [Ruby] = []) {
        self.source = source
        var spans = [Ruby]()
        if showsReadings {
            let authored = LyricAnnotation.parse(source)
            spans = authored.map {
                let group = Ruby(source: $0.source, base: $0.base, reading: (source as NSString).substring(with: $0.reading))
                // Unmatched, artistic or non-Japanese authored readings are
                // intentional. Never infer, rewrite or discard them.
                return group.aligned(in: source) ?? group
            }
            if !suggestions.isEmpty {
                // Authored readings win. Ignore stale, duplicate or overlapping
                // suggestions rather than applying replacements out of bounds.
                var end = 0
                for span in suggestions.sorted(by: { $0.source.location < $1.source.location }) {
                    guard span.source.location >= end, span.isValidSuggestion(in: source),
                          !authored.contains(where: { NSIntersectionRange($0.source, span.source).length > 0 }),
                          let aligned = span.aligned(in: source) else { continue }
                    spans.append(aligned)
                    end = NSMaxRange(span.source)
                }
                spans.sort { $0.source.location < $1.source.location }
            }
        }
        ruby = spans
        guard !spans.isEmpty else { spoken = source; return }
        let label = NSMutableString(string: source)
        for span in spans.reversed() { label.replaceCharacters(in: span.source, with: span.reading) }
        spoken = label as String
    }

    @MainActor var accessibilityLabel: Text {
        guard !ruby.isEmpty else { return Text(verbatim: source) }
        var label = AttributedString(spoken)
        label.languageIdentifier = "ja-JP"
        return Text(label)
    }

    /// A bridged range can accept a UTF-16 offset within a surrogate pair.
    /// Match the store's exact Character boundaries for both ends instead.
    private static func characterRange(_ range: NSRange, in text: String) -> Range<String.Index>? {
        guard range.location >= 0, range.length > 0, range.location <= text.utf16.count - range.length
        else { return nil }
        var index = text.startIndex
        var offset = 0
        func boundary(at target: Int) -> String.Index? {
            while offset < target, index < text.endIndex {
                offset += text[index].utf16.count
                text.formIndex(after: &index)
            }
            return offset == target ? index : nil
        }
        guard let start = boundary(at: range.location), let end = boundary(at: NSMaxRange(range)) else { return nil }
        return start..<end
    }

    func validatedRange(_ range: NSRange?) -> NSRange? {
        guard let range, Self.characterRange(range, in: source) != nil else { return nil }
        // A reading is not a second sung word. Never light it independently
        // or guess a subdivision of the associated base.
        for span in ruby where NSIntersectionRange(range, span.source).length > 0 {
            guard NSIntersectionRange(range, span.base) == span.base else { return nil }
        }
        return range
    }

    @MainActor func text(highlighting range: NSRange?) -> Text {
        guard let range else { return Text(verbatim: source) }
        var line = AttributedString(source)
        if let indices = Range(range, in: line) {
            line[indices].foregroundColor = WharfColor.accent
            line[indices].underlineStyle = .single
        }
        return Text(line)
    }

    /// All ruby groups consume one display character even when the
    /// alignment range covers the base rather than the delimiters.
    func displayRange(_ range: NSRange) -> NSRange? {
        guard let range = validatedRange(range) else { return nil }
        var start = range.location, end = NSMaxRange(range)
        for group in ruby.reversed() {
            if start >= NSMaxRange(group.source) { start -= group.source.length - 1 }
            else if start >= group.source.location { start = group.source.location }
            if end >= NSMaxRange(group.source) { end -= group.source.length - 1 }
            else if end > group.source.location { end = group.source.location + 1 }
        }
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    /// TextKit represents each indivisible ruby group by one attachment.
    /// Map selections back to the exact original notation, including delimiters.
    func originalSelection(_ selection: NSRange) -> String? {
        func sourceOffset(_ position: Int) -> Int {
            var offset = position
            for span in ruby where span.source.location < offset {
                offset += span.source.length - 1
            }
            return offset
        }
        let displayLength = ruby.reduce(source.utf16.count) { $0 - ($1.source.length - 1) }
        guard selection.location >= 0, selection.length > 0,
              selection.location <= displayLength - selection.length else { return nil }
        let start = sourceOffset(selection.location)
        let end = sourceOffset(NSMaxRange(selection))
        guard let range = Self.characterRange(NSRange(location: start, length: end - start), in: source) else { return nil }
        return String(source[range])
    }
}

/// One wrapping attributed line, with native Core Text ruby only for the
/// annotated runs. The text view is selectable only outside a seek button.
struct LyricRubyText: UIViewRepresentable {
    struct Rule: Equatable {
        let source: NSRange
        let display: NSRange
        let active: Bool
    }

    let line: LyricWordText
    let rules: [Rule]
    let inkRules: [Rule]
    let wrapWords: [SyncedLyricsStore.Word]
    let ink: Color
    let weight: UIFont.Weight
    let selectable: Bool
    let plain: Bool
    private let scaledFontSize: CGFloat?
    private let karaoke: Bool
    private let centered: Bool
    private let posterPreview: Bool
    @ScaledMetric(relativeTo: .title2) private var titleSize: CGFloat = 22
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    @Environment(\.displayScale) private var scale

    init(line: LyricWordText, range: NSRange?, ink: Color, weight: UIFont.Weight, selectable: Bool,
         plain: Bool = false, scaledFontSize: CGFloat? = nil, karaoke: Bool = false, centered: Bool = false,
         posterPreview: Bool = false, sung: [NSRange] = [], wrapWords: [SyncedLyricsStore.Word] = [],
         ruleOnly: Bool = false) {
        self.posterPreview = posterPreview
        self.centered = centered
        self.karaoke = karaoke
        self.line = line
        // displayRange validates both Character boundaries and whole ruby
        // groups. Keep ink and rules on exactly the same occurrences.
        var rules = [Rule]()
        if !posterPreview {
            for word in sung where !ruleOnly {
                if let display = line.displayRange(word) {
                    rules.append(Rule(source: word, display: display, active: false))
                }
            }
            if let range, let display = line.displayRange(range) {
                rules.append(Rule(source: range, display: display, active: true))
            }
        }
        self.rules = rules
        inkRules = ruleOnly ? [] : rules
        self.wrapWords = wrapWords
        self.ink = ink
        self.weight = weight
        self.selectable = selectable
        self.plain = plain
        self.scaledFontSize = scaledFontSize
    }

    struct Style: Equatable {
        let font: UIFont
        let ruby: [LyricWordText.Ruby]
        let ink, accent, sungInk: UIColor
        let thickness: CGFloat
        let rules: [Rule]
        let wrapWords: [SyncedLyricsStore.Word]
        let reader: Bool
        let centered: Bool
        let selectable: Bool
        let scale: CGFloat
    }

    private final class ReadingAttachment: NSTextAttachment {
        var baseWidth: CGFloat = 0
    }

    /// A ruby attachment is one TextKit character. Keep its short hiragana
    /// ending or particle beside it without collapsing any more characters:
    /// the stem and each syllable still have their own marks and copy ranges.
    final class ReaderWrap: NSObject, NSLayoutManagerDelegate {
        private(set) var joined = IndexSet()

        func prepare(_ line: LyricWordText, words: [SyncedLyricsStore.Word] = []) {
            joined.removeAll()
            let source = line.source
            // A timed token can be a whole phrase. Protect only short words
            // without separators, and only their interior display boundaries.
            for word in words where (2...8).contains(word.length) {
                let range = NSRange(location: word.location, length: word.length)
                guard let display = line.displayRange(range), display.length > 1,
                      let indices = Range(range, in: source) else { continue }
                let text = source[indices]
                guard (2...4).contains(text.count), text.allSatisfy({ $0.isLetter || $0.isNumber }) else { continue }
                joined.insert(integersIn: (display.location + 1)..<NSMaxRange(display))
            }
            var collapsed = 0
            for group in line.ruby {
                let after = group.source.location - collapsed + 1
                collapsed += group.source.length - 1
                guard let notation = Range(group.source, in: source), let base = Range(group.base, in: source),
                      source[base].unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { continue }
                // Don't turn a long kana phrase into an unbreakable column.
                let ending = source[notation.upperBound...].prefix(4).prefix { character in
                    guard let scalar = character.unicodeScalars.first else { return false }
                    return (0x3041...0x3096).contains(scalar.value)
                }
                guard ending.count < 4 else { continue }
                var offset = after
                for character in ending {
                    joined.insert(offset)
                    offset += character.utf16.count
                }
            }
        }

        func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt index: Int) -> Bool {
            !joined.contains(index)
        }
    }

    final class Reader: UITextView {
        let wrap = ReaderWrap()
        var line: LyricWordText?
        var style: Style?

        // Reserve the same space before and after a cue. TextKit needs room
        // between wrapped fragments as well as below the final baseline.
        static let ruleSpace: CGFloat = 5
        private lazy var underline = CAShapeLayer()
        private lazy var trail = CAShapeLayer()
        var rules: [Rule] = [] { didSet { setNeedsLayout() } }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            underline.path = nil
            trail.path = nil
            guard !bounds.isEmpty, !rules.isEmpty, let line, let style else { return }
            layoutManager.ensureLayout(for: textContainer)
            let now = CGMutablePath(), played = CGMutablePath()
            for rule in rules where NSMaxRange(rule.display) <= textStorage.length {
                appendRule(rule, line: line, style: style, to: rule.active ? now : played)
            }
            // One thin rule for played words and a stronger live cue keep all
            // three states distinct without relying on hue, motion or a face.
            func draw(_ path: CGPath, in shape: CAShapeLayer, color: UIColor) {
                guard !path.isEmpty else { return }
                if shape.superlayer !== layer { layer.addSublayer(shape) }
                shape.frame = bounds
                shape.zPosition = 1
                shape.contentsScale = max(1, style.scale)
                shape.fillColor = color.cgColor
                shape.path = path
            }
            draw(played, in: trail, color: style.sungInk)
            draw(now, in: underline, color: style.accent)
        }

        private func appendRule(_ rule: Rule, line: LyricWordText, style: Style, to path: CGMutablePath) {
            let layout = layoutManager
            let container = textContainer
            let glyphs = layout.glyphRange(forCharacterRange: rule.display, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            let scale = max(1, style.scale)
            let thickness = rule.active ? style.thickness : 1
            let range = rule.source
            // Measure only the base, never the pronunciation above it. Offsets
            // in the marked substring vary when a preceding group collapses.
            var ink = (line.source as NSString).substring(with: range)
            for group in line.ruby.reversed() where NSIntersectionRange(group.source, range).length > 0 {
                let part = NSIntersectionRange(group.source, range)
                ink = (ink as NSString).replacingCharacters(in: NSRange(location: part.location - range.location,
                    length: part.length), with: (line.source as NSString).substring(with: group.base))
            }
            let run = CTLineCreateWithAttributedString(NSAttributedString(string: ink, attributes: [
                .font: style.font, NSAttributedString.Key(kCTLanguageAttributeName as String): "ja"
            ]) as CFAttributedString)
            let pixels = CTLineGetBoundsWithOptions(run, .useGlyphPathBounds)
            let descent = pixels.isEmpty || !pixels.minY.isFinite ? -style.font.descender : max(0, -pixels.minY)
            let offsetX = textContainerInset.left - bounds.minX
            let offsetY = textContainerInset.top - bounds.minY
            let height = bounds.height
            let storage = textStorage
            layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, fragment, _ in
                let segment = NSIntersectionRange(fragment, glyphs)
                guard segment.length > 0 else { return }
                // TextKit places a ruby attachment at the bottom of its image,
                // not the baseline of its base. Prefer an ordinary glyph on
                // this same row; a ruby-only row uses the image's own offset.
                var anchor = fragment.location
                var shift: CGFloat = 0
                while anchor < NSMaxRange(fragment) {
                    let index = layout.characterIndexForGlyph(at: anchor)
                    guard index < storage.length,
                          let attachment = storage.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment
                    else { break }
                    if anchor + 1 == NSMaxRange(fragment) {
                        shift = attachment.bounds.minY
                        break
                    }
                    anchor += 1
                }
                let baseline = rect.minY + layout.location(forGlyphAt: anchor).y + shift + offsetY
                let top = min(ceil((baseline + descent + 2) * scale) / scale, height - style.thickness - 1)
                guard top >= 0 else { return }
                func draw(_ box: CGRect) {
                    guard box.width > 0, box.width.isFinite else { return }
                    path.addRect(CGRect(x: box.minX + offsetX, y: top, width: box.width, height: thickness))
                }
                // An unusually long reading can make the attachment wider than
                // the sung base. The rule belongs to the base advance only.
                if segment.length == 1 {
                    let index = layout.characterIndexForGlyph(at: segment.location)
                    if index < storage.length,
                       let group = storage.attribute(.attachment, at: index, effectiveRange: nil) as? ReadingAttachment,
                       group.baseWidth > 0, group.baseWidth.isFinite {
                        let box = layout.boundingRect(forGlyphRange: segment, in: container)
                        draw(box.insetBy(dx: max(0, (box.width - group.baseWidth) / 2), dy: 0))
                        return
                    }
                }
                // A bidi run can have multiple visual intervals. Some TextKit
                // attachment runs have glyph bounds but no selection rectangles.
                var found = false
                layout.enumerateEnclosingRects(forGlyphRange: segment,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { box, _ in
                    guard box.width > 0 else { return }
                    found = true
                    draw(box)
                }
                if !found { draw(layout.boundingRect(forGlyphRange: segment, in: container)) }
            }
        }

        override func copy(_ sender: Any?) {
            guard let original = line?.originalSelection(selectedRange) else { return }
            UIPasteboard.general.string = original
        }
    }

    // UITextView can expose its own text container even when the view is
    // not an accessibility element. Hide the subtree on its parent instead.
    // The SwiftUI row owns the spoken reading and Copy, once per occurrence.
    final class Ink: UIView {
        let reader = Reader(frame: .zero, textContainer: nil)

        override func layoutSubviews() {
            super.layoutSubviews()
            reader.frame = bounds
        }
    }

    func makeUIView(context: Context) -> Ink {
        // The UITextView factory can bypass the Swift subclass's stored
        // property initializers. Use the designated initializer instead.
        let ink = Ink(frame: .zero)
        ink.isAccessibilityElement = false
        ink.accessibilityElementsHidden = true
        let view = ink.reader
        ink.addSubview(view)
        _ = view.layoutManager // Establish TextKit 1 before setting any text.
        view.clipsToBounds = false
        view.isEditable = false
        view.isScrollEnabled = false
        let padding: CGFloat = plain ? 0 : Reader.ruleSpace
        view.textContainerInset = UIEdgeInsets(top: padding, left: 0, bottom: padding, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.backgroundColor = .clear
        return ink
    }

    // Negative is fill + stroke, in percent of the em. A small optical
    // weight increase leaves every advance and every attachment size alone.
    private static let extraInk: CGFloat = -1.5

    func updateUIView(_ inkView: Ink, context: Context) {
        let view = inkView.reader
        func resolved(_ ink: Color) -> UIColor {
            let color = ink.resolve(in: context.environment)
            return UIColor(red: CGFloat(color.red), green: CGFloat(color.green),
                           blue: CGFloat(color.blue), alpha: CGFloat(color.opacity))
        }
        // Never change the source, Copy action or accessibility label. Only
        // the upcoming poster band limits the number of visible fragments.
        let limit = posterPreview ? 2 : 0
        if view.textContainer.maximumNumberOfLines != limit {
            view.textContainer.maximumNumberOfLines = limit
            view.textContainer.lineBreakMode = posterPreview ? .byTruncatingTail : .byWordWrapping
        }
        let font = UIFont.systemFont(ofSize: scaledFontSize ?? (plain ? bodySize : titleSize), weight: weight)
        let color = resolved(ink)
        let high = context.environment.colorSchemeContrast == .increased
        let accent, sungInk: UIColor
        if karaoke, let colors = context.environment.posterReaderColors {
            // The attributed runs, their ruby attachments and both underline
            // layers must follow the same opaque sheet as the poster stage.
            accent = colors.sig.uiColor
            sungInk = colors.sung.uiColor
        } else if karaoke {
            accent = high ? WharfColor.hex(0xCCEDFF) : resolved(KaraokePalette.accent)
            sungInk = WharfColor.hex(high ? 0xB8D4EB : 0xAECBE3)
        } else {
            accent = resolved(LyricsInk.singing)
            sungInk = resolved(LyricsInk.sung)
        }
        let reader = !karaoke && !plain && !posterPreview
        let style = Style(font: font, ruby: line.ruby, ink: color, accent: accent, sungInk: sungInk,
                          thickness: karaoke || high ? 3 : 2, rules: inkRules, wrapWords: wrapWords, reader: reader,
                          centered: centered, selectable: selectable, scale: scale)
        apply(style, to: view)
    }

    private func apply(_ style: Style, to view: Reader) {
        let font = style.font, color = style.ink, reader = style.reader
        // Don't invalidate text selection or rebuild Core Text runs at clock frequency.
        let sameLine = view.line?.source.utf8.elementsEqual(line.source.utf8) == true
        guard !sameLine || style != view.style else {
            // A still Poster cue replaces only the rule path. Keep the original
            // text storage, ruby attachments and selection through each rest.
            if view.rules != rules, view.line?.ruby == line.ruby { view.rules = rules }
            return
        }
        let sameText = sameLine && view.line?.ruby == line.ruby
        let selection = sameText && selectable ? view.selectedRange : nil
        if !sameText || view.style?.reader != reader || view.style?.wrapWords != wrapWords {
            if reader { view.wrap.prepare(line, words: wrapWords) }
            if reader, !view.wrap.joined.isEmpty { view.layoutManager.delegate = view.wrap }
            else if view.layoutManager.delegate === view.wrap { view.layoutManager.delegate = nil }
        }
        view.style = style
        if view.isSelectable != selectable { view.isSelectable = selectable }
        view.isUserInteractionEnabled = selectable
        // A single parent announces the entire phrase, including ruby,
        // and supplies Copy. TextKit remains selectable by touch.
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.line = line

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = plain ? 0 : Reader.ruleSpace
        if reader {
            // The reading is already in the attachment's ascent. Reserve the
            // rule gap even on tall fragments; don't double-add the ascent.
            let pitch = ceil(font.pointSize * 1.85)
            if line.ruby.isEmpty {
                paragraph.lineSpacing = max(Reader.ruleSpace, pitch - font.lineHeight)
            } else {
                paragraph.minimumLineHeight = pitch - Reader.ruleSpace
            }
        }
        if centered { paragraph.alignment = .center }
        let text = NSMutableAttributedString(string: line.source, attributes: [.font: font, .foregroundColor: color])
        for rule in style.rules {
            if rule.active {
                text.addAttributes([.foregroundColor: style.accent, .strokeWidth: Self.extraInk], range: rule.source)
            } else {
                text.addAttribute(.foregroundColor, value: style.sungInk, range: rule.source)
            }
        }
        // Apply all styling in original UTF-16 coordinates before replacing
        // right-to-left. Repeated bases and words after ruby need no searches.
        for span in line.ruby.reversed() {
            let attributes = text.attributes(at: span.base.location, effectiveRange: nil)
            let base = (line.source as NSString).substring(with: span.base)
            let mark = span.placement
            let anchor = NSRange(location: mark.base.location - span.base.location, length: mark.base.length)
            guard let attachment = rubyGroup(base: base, anchor: anchor, reading: mark.reading, font: font,
                                             color: attributes[.foregroundColor] as? UIColor ?? color,
                                             active: attributes[.strokeWidth] != nil, scale: style.scale) else {
                view.rules = []
                if view.layoutManager.delegate === view.wrap { view.layoutManager.delegate = nil }
                view.line = LyricWordText(line.source, showsReadings: false)
                view.attributedText = NSAttributedString(string: line.source, attributes: [.font: font, .foregroundColor: color])
                return
            }
            text.replaceCharacters(in: span.source, with: NSAttributedString(attachment: attachment))
        }
        let full = NSRange(location: 0, length: text.length)
        text.addAttribute(.paragraphStyle, value: paragraph, range: full)
        if selection != nil, view.textStorage.length == text.length {
            // Don't replace the selected text beneath a live selection handle.
            let storage = view.textStorage
            storage.beginEditing()
            text.enumerateAttributes(in: full, options: []) { attributes, span, _ in
                storage.setAttributes(attributes, range: span)
            }
            storage.endEditing()
        } else {
            view.attributedText = text
        }
        view.rules = rules
        if let selection, view.selectedRange != selection, NSMaxRange(selection) <= text.length {
            view.selectedRange = selection
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Ink, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let size = uiView.reader.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    // An AX cue can be taller than the scroll view and still offscreen when
    // Back to Now is tapped. Use the same TextKit layout, attachments and word
    // breaks, without changing ink or waiting for a lazy row to appear.
    @MainActor final class WordLayout {
        private lazy var view: Reader = {
            let view = Reader(frame: .zero, textContainer: nil)
            _ = view.layoutManager
            view.isEditable = false
            view.isScrollEnabled = false
            view.textContainer.widthTracksTextView = false
            view.textContainer.heightTracksTextView = false
            view.textContainer.lineFragmentPadding = 0
            return view
        }()

        func fragment(_ word: NSRange, in line: LyricWordText, words: [SyncedLyricsStore.Word],
                      width: CGFloat, size: CGFloat, scale: CGFloat) -> (rect: CGRect, height: CGFloat)? {
            guard width > 0, width.isFinite, let display = line.displayRange(word) else { return nil }
            // Stable style: advancing the word queries the same stored glyphs.
            let row = LyricRubyText(line: line, range: nil, ink: .primary, weight: .regular, selectable: false,
                                    wrapWords: words)
            let style = Style(font: .systemFont(ofSize: size), ruby: line.ruby, ink: .label, accent: .label,
                              sungInk: .label, thickness: 2, rules: [], wrapWords: words, reader: true,
                              centered: false, selectable: false, scale: scale)
            row.apply(style, to: view)
            guard view.line?.ruby == line.ruby, NSMaxRange(display) <= view.textStorage.length else { return nil }
            let container = view.textContainer, layout = view.layoutManager
            let room = CGSize(width: width, height: .greatestFiniteMagnitude)
            if container.size != room { container.size = room }
            layout.ensureLayout(for: container)
            let glyphs = layout.glyphRange(forCharacterRange: display, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let first = layout.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let last = layout.lineFragmentUsedRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
            let rect = first.union(last).offsetBy(dx: 0, dy: Reader.ruleSpace).insetBy(dx: 0, dy: -Reader.ruleSpace)
            return (rect, ceil(layout.usedRect(for: container).height + 2 * Reader.ruleSpace))
        }
    }

    private func rubyGroup(base: String, anchor: NSRange, reading: String, font: UIFont, color: UIColor,
                           active: Bool, scale: CGFloat) -> NSTextAttachment? {
        // Core Text sizes the stroke relative to each run's em. Match the
        // word's emphasis without changing either advance or the line breaks.
        let stroke = active ? Self.extraInk : 0
        let annotation = CTRubyAnnotationCreateWithAttributes(.center, .none, .before, reading as CFString, [
            kCTRubyAnnotationSizeFactorAttributeName as String: 0.52,
            kCTForegroundColorAttributeName as String: color.cgColor,
            kCTStrokeWidthAttributeName as String: stroke,
            kCTUnderlineStyleAttributeName as String: 0
        ] as CFDictionary)
        let attributed = NSMutableAttributedString(string: base, attributes: [
            .font: font,
            NSAttributedString.Key(kCTLanguageAttributeName as String): "ja",
            NSAttributedString.Key(kCTStrokeWidthAttributeName as String): stroke,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor
        ])
        attributed.addAttribute(NSAttributedString.Key(kCTRubyAnnotationAttributeName as String), value: annotation, range: anchor)
        let run = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(run, &ascent, &descent, nil)
        let above = ceil(max(ascent, font.ascender + font.pointSize * 0.52 + 2))
        let below = ceil(max(descent, -font.descender))
        let size = CGSize(width: ceil(width), height: above + below)
        // Untrusted lyrics can contain empty-width controls or an enormous
        // unbroken run. Keep the literal source instead of allocating that image.
        guard size.width > 0, size.width * scale <= 4096, size.height * scale <= 1024 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let attachment = ReadingAttachment()
        let baseLine = CTLineCreateWithAttributedString(NSAttributedString(string: base, attributes: [
            .font: font, NSAttributedString.Key(kCTLanguageAttributeName as String): "ja"
        ]) as CFAttributedString)
        attachment.baseWidth = CGFloat(CTLineGetTypographicBounds(baseLine, nil, nil, nil))
        attachment.image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            cg.textMatrix = .identity
            cg.translateBy(x: 0, y: above)
            cg.scaleBy(x: 1, y: -1)
            cg.textPosition = .zero
            CTLineDraw(run, cg)
        }
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: -below), size: size)
        return attachment
    }
}
