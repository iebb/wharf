import CoreText
import SwiftUI
import UIKit

/// Index the original display line, never the model's tokens or the spoken label.
struct LyricWordText {
    struct Ruby {
        let source: NSRange
        let base: NSRange
        let reading: String
    }

    let source: String
    let ruby: [Ruby]
    let spoken: String

    init(_ source: String, showsReadings: Bool) {
        self.source = source
        guard showsReadings, source.contains("｜") else {
            ruby = []
            spoken = source
            return
        }

        // Explicit, delimited occurrences only. Parentheses are ordinary lyrics.
        var spans = [Ruby]()
        var label = ""
        var cursor = source.startIndex
        for match in source.matches(of: #/｜([^｜《》\s]+)《([^｜《》\s]+)》/#) {
            let (_, base, reading) = match.output
            spans.append(Ruby(source: NSRange(match.range, in: source),
                              base: NSRange(base.startIndex..<base.endIndex, in: source),
                              reading: String(reading)))
            label += source[cursor..<match.range.lowerBound]
            label += reading
            cursor = match.range.upperBound
        }
        ruby = spans
        spoken = label + source[cursor...]
    }

    @MainActor var accessibilityLabel: Text {
        guard !ruby.isEmpty else { return Text(verbatim: source) }
        var label = AttributedString(spoken)
        label.languageIdentifier = "ja-JP"
        return Text(label)
    }

    func validatedRange(_ range: NSRange?) -> NSRange? {
        guard let range, range.location >= 0, range.length > 0,
              range.location <= source.utf16.count - range.length,
              Range(range, in: source) != nil else { return nil }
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

    /// All explicit groups consume one display character even when the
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
        guard selection.location >= 0, selection.length > 0,
              selection.location <= source.utf16.count - selection.length else { return nil }
        let start = sourceOffset(selection.location)
        let end = sourceOffset(NSMaxRange(selection))
        guard let range = Range(NSRange(location: start, length: end - start), in: source) else { return nil }
        return String(source[range])
    }
}

/// One wrapping attributed line, with native Core Text ruby only for the
/// annotated runs. The text view is selectable only outside a seek button.
struct LyricRubyText: UIViewRepresentable {
    let line: LyricWordText
    let range: NSRange?
    let ink: Color
    let weight: UIFont.Weight
    let selectable: Bool
    let plain: Bool
    @ScaledMetric(relativeTo: .title2) private var titleSize: CGFloat = 22
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    @Environment(\.displayScale) private var scale

    init(line: LyricWordText, range: NSRange?, ink: Color, weight: UIFont.Weight, selectable: Bool, plain: Bool = false) {
        self.line = line
        self.range = range
        self.ink = ink
        self.weight = weight
        self.selectable = selectable
        self.plain = plain
    }

    struct Style: Equatable {
        let font: UIFont
        let ink, accent: UIColor
        let range: NSRange?
        let selectable: Bool
        let scale: CGFloat
    }

    final class Reader: UITextView {
        var line: LyricWordText?
        var style: Style?

        // Draw below the actual ink, not at the Latin underline position.
        // This decoration never enters TextKit's metrics or the ruby bitmap.
        private let underline = CAShapeLayer()
        var highlight: NSRange? { didSet { setNeedsLayout() } }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            underline.path = nil
            guard let highlight, NSMaxRange(highlight) <= textStorage.length,
                  let line, let style, let range = style.range else { return }
            let layout = layoutManager
            layout.ensureLayout(for: textContainer)
            let glyphs = layout.glyphRange(forCharacterRange: highlight, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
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
            let bounds = CTLineGetBoundsWithOptions(run, .useGlyphPathBounds)
            guard !bounds.isNull, !bounds.isInfinite, !bounds.isEmpty else { return }
            let scale = max(1, style.scale), path = CGMutablePath()
            let inset = textContainerInset
            let container = textContainer
            layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, fragment, _ in
                let segment = NSIntersectionRange(fragment, glyphs)
                guard segment.length > 0 else { return }
                let baseline = rect.minY + layout.location(forGlyphAt: segment.location).y + inset.top
                let top = ((baseline - bounds.minY + 2.5) * scale).rounded() / scale
                layout.enumerateEnclosingRects(forGlyphRange: segment,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { box, _ in
                    path.addRect(CGRect(x: box.minX + inset.left, y: top, width: box.width, height: 1.0))
                }
            }
            if underline.superlayer == nil { layer.addSublayer(underline) }
            underline.fillColor = style.accent.cgColor
            underline.path = path
        }

        override func copy(_ sender: Any?) {
            guard let original = line?.originalSelection(selectedRange) else { return }
            UIPasteboard.general.string = original
        }
    }

    func makeUIView(context: Context) -> Reader {
        let view = Reader(usingTextLayoutManager: false)
        view.clipsToBounds = false
        view.isEditable = false
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.backgroundColor = .clear
        view.accessibilityLanguage = "ja-JP"
        view.accessibilityTraits = .staticText
        view.accessibilityValue = ""
        return view
    }

    func updateUIView(_ view: Reader, context: Context) {
        func resolved(_ ink: Color) -> UIColor {
            let color = ink.resolve(in: context.environment)
            return UIColor(red: CGFloat(color.red), green: CGFloat(color.green),
                           blue: CGFloat(color.blue), alpha: CGFloat(color.opacity))
        }
        let font = UIFont.systemFont(ofSize: plain ? bodySize : titleSize, weight: weight)
        let color = resolved(ink)
        let accent = resolved(WharfColor.accent)
        let style = Style(font: font, ink: color, accent: accent, range: range, selectable: selectable, scale: scale)
        // Don't invalidate text selection or rebuild Core Text runs at clock frequency.
        let sameLine = view.line?.source.utf8.elementsEqual(line.source.utf8) == true
        guard !sameLine || style != view.style else { return }
        let selection = sameLine && selectable ? view.selectedRange : nil
        view.style = style
        view.isSelectable = selectable
        view.isUserInteractionEnabled = selectable
        view.isAccessibilityElement = selectable
        view.line = line

        let text = NSMutableAttributedString(string: line.source, attributes: [.font: font, .foregroundColor: color])
        if let range {
            text.addAttribute(.foregroundColor, value: accent, range: range)
        }
        // Apply all styling in original UTF-16 coordinates before replacing
        // right-to-left. Repeated bases and words after ruby need no searches.
        for span in line.ruby.reversed() {
            let active = range.map { NSIntersectionRange($0, span.base) == span.base } ?? false
            let base = (line.source as NSString).substring(with: span.base)
            guard let attachment = rubyGroup(base: base, reading: span.reading, font: font,
                                             color: active ? accent : color) else {
                view.highlight = nil
                view.line = LyricWordText(line.source, showsReadings: false)
                view.attributedText = NSAttributedString(string: line.source, attributes: [.font: font, .foregroundColor: color])
                view.accessibilityLabel = line.spoken
                return
            }
            text.replaceCharacters(in: span.source, with: NSAttributedString(attachment: attachment))
        }
        view.attributedText = text
        view.highlight = range.flatMap { line.displayRange($0) }
        view.accessibilityLabel = line.spoken
        if let selection, NSMaxRange(selection) <= text.length { view.selectedRange = selection }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Reader, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    private func rubyGroup(base: String, reading: String, font: UIFont, color: UIColor) -> NSTextAttachment? {
        let annotation = CTRubyAnnotationCreateWithAttributes(.center, .none, .before, reading as CFString, [
            kCTRubyAnnotationSizeFactorAttributeName as String: 0.52,
            kCTForegroundColorAttributeName as String: color.cgColor,
            kCTUnderlineStyleAttributeName as String: 0
        ] as CFDictionary)
        let attributed = NSAttributedString(string: base, attributes: [
            .font: font,
            NSAttributedString.Key(kCTLanguageAttributeName as String): "ja",
            NSAttributedString.Key(kCTRubyAnnotationAttributeName as String): annotation,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor
        ])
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
        let attachment = NSTextAttachment()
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
