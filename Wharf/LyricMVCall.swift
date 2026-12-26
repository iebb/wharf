import CoreText
import SwiftUI
import UIKit

/// The last parenthesized occurrence is a single response. The enclosing lyric
/// remains the only seek/VoiceOver element; neither side starts a new clock.
struct LyricMVCall: View {
    struct Pair {
        let main, answer: LyricMVPages.Page

        init?(lyric: LyricWordText, groups: [NSRange]) {
            let source = lyric.source
            guard source.utf16.count <= 512, !source.contains(where: \.isNewline),
                  let last = source.last, last == ")" || last == "）" else { return nil }
            var end = 0
            for group in groups {
                guard group.location >= end, lyric.validatedRange(group) != nil else { return nil }
                end = NSMaxRange(group)
            }
            // Don't promote an authored or suggested pronunciation to an aside.
            // Inspect Character boundaries, excluding the whole annotation.
            let hidden = lyric.ruby.map(\.source) + LyricAnnotation.parse(source).map(\.source)
            var open: String.Index?
            for i in source.indices where "（(）)".contains(source[i]) {
                let offset = i.utf16Offset(in: source)
                if hidden.contains(where: { NSLocationInRange(offset, $0) }) { continue }
                if source[i] == "(" || source[i] == "（" {
                    guard open == nil else { return nil }
                    open = i
                } else {
                    guard let start = open, source[i] == (source[start] == "(" ? ")" : "）") else { return nil }
                    if source.index(after: i) != source.endIndex { open = nil }
                }
            }
            guard let open, open != source.startIndex else { return nil }
            let cut = open.utf16Offset(in: source)
            let tail = NSRange(location: cut, length: source.utf16.count - cut)
            guard let main = LyricMVPages.Page(lyric, groups: groups, span: NSRange(location: 0, length: cut), role: .horizontal),
                  let answer = LyricMVPages.Page(lyric, groups: groups, span: tail, role: .horizontal),
                  main.lyric.spoken.contains(where: { $0.isLetter || $0.isNumber }),
                  answer.lyric.spoken.contains(where: \.isLetter),
                  // A single disc cannot distinguish two independently timed hits.
                  answer.groups.count <= 1 else { return nil }
            if let hit = answer.groups.first {
                // Ignore untimed punctuation but not untimed words: a partial
                // hit cannot legitimately reverse the entire answer.
                let marks: (Character) -> Bool = { $0.isLetter || $0.isNumber }
                guard let sung = answer.lyric.popSlice(for: hit),
                      sung.spoken.filter(marks) == answer.lyric.spoken.filter(marks) else { return nil }
            }
            self.main = main
            self.answer = answer
        }

        func singing(_ original: NSRange?) -> Bool {
            guard let range = answer.localRange(original) else { return false }
            return answer.groups.first == range
        }
    }

    /// Reserve the disc and the low main line before fitting either one. The
    /// two regions never share a pixel, even when the plate changes polarity.
    struct Placement {
        let stacked: Bool
        let diameter, gap: CGFloat
        let main: CGSize

        init?(stage: CGSize) {
            let w = stage.width, h = floor(stage.height)
            guard w.isFinite, h.isFinite, w >= 240, h >= 128 else { return nil }
            stacked = h >= w * 0.91
            if stacked {
                diameter = min(w * 0.55, h * 0.49)
                gap = min(16, w * 0.035)
                main = CGSize(width: w, height: h - diameter - gap)
            } else {
                diameter = min(w * 0.34, h * 0.78)
                gap = diameter * 0.24
                main = CGSize(width: w - diameter, height: h - 3 * gap)
            }
        }
    }

    /// Measure the actual ink including parentheses, overhangs and reading
    /// rails. Centering its diagonal in a circle also permits the fixed tilt.
    @MainActor struct Stamp {
        struct Run {
            let line: CTLine
            let bounds: CGRect
            let advance: CGFloat

            init(_ text: String, font: UIFont) {
                let string = NSAttributedString(string: text, attributes: [
                    .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
                ])
                line = CTLineCreateWithAttributedString(string as CFAttributedString)
                bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }
        }

        private let marks: [(line: CTLine, origin: CGPoint, ratio: CGFloat)]
        let bounds: CGRect

        init?(answer: LyricWordText, diameter: CGFloat, fontSize: CGFloat) {
            let raw = answer.source as NSString
            var pieces = [(base: String, reading: String?)]()
            var start = 0
            for ruby in answer.ruby {
                if ruby.source.location > start {
                    pieces.append((raw.substring(with: NSRange(location: start, length: ruby.source.location - start)), nil))
                }
                pieces.append((raw.substring(with: ruby.base), ruby.reading))
                start = NSMaxRange(ruby.source)
            }
            if start < raw.length { pieces.append((raw.substring(from: start), nil)) }
            let text = pieces.map { $0.base + ($0.reading ?? "") }.joined()
            let faces = LyricMVFaces(anchor: .steps, lyric: answer, readingSize: 27)
            let japanese = text.contains { LyricMVPages.upright($0) || LyricAnnotation.isKana($0) }
            let font = japanese ? faces.japanese : faces.latin
            guard LyricMVDisplayFace.supports(text, in: font) else { return nil }
            let tiles = pieces.map { (Run($0.base, font: font), $0.reading.map { Run($0, font: font) }) }
            let readingFloor = 12 * max(1, fontSize / 39)
            var em = diameter * 0.28
            for _ in 0..<6 {
                guard em >= max(32, fontSize * 0.65) else { return nil }
                var marks = [(line: CTLine, origin: CGPoint, ratio: CGFloat)]()
                var box = CGRect.null
                var x: CGFloat = 0
                for (base, reading) in tiles {
                    let note = max(readingFloor, em * 0.27)
                    let width = max(base.advance * em, (reading?.advance ?? 0) * note) / 100
                    func place(_ run: Run, size: CGFloat, y: CGFloat) {
                        let ratio = size / 100
                        let origin = CGPoint(x: x + (width - run.advance * ratio) / 2, y: y)
                        marks.append((run.line, origin, ratio))
                        let ink = run.bounds.applying(CGAffineTransform(scaleX: ratio, y: ratio))
                        box = box.union(ink.offsetBy(dx: origin.x, dy: origin.y))
                    }
                    place(base, size: em, y: 0)
                    if let reading {
                        place(reading, size: note, y: (base.bounds.maxY * em - reading.bounds.minY * note) / 100 + 2)
                    }
                    x += width
                }
                let diagonal = hypot(box.width, box.height)
                guard diagonal.isFinite, diagonal > 0 else { return nil }
                if diagonal <= diameter * 0.86 {
                    self.marks = marks
                    bounds = box
                    return
                }
                em *= diameter * 0.85 / diagonal
            }
            return nil
        }

        func draw(in cg: CGContext, side: CGFloat, color: CGColor) {
            cg.saveGState()
            defer { cg.restoreGState() }
            cg.translateBy(x: side / 2 - bounds.midX, y: side / 2 + bounds.midY)
            cg.scaleBy(x: 1, y: -1)
            cg.textMatrix = .identity
            cg.setFillColor(color)
            for mark in marks {
                cg.saveGState()
                cg.translateBy(x: mark.origin.x, y: mark.origin.y)
                cg.scaleBy(x: mark.ratio, y: mark.ratio)
                cg.textPosition = .zero
                CTLineDraw(mark.line, cg)
                cg.restoreGState()
            }
        }
    }

    private let pair: Pair
    private let placement: Placement
    private let stamp: Stamp
    private let frame: PosterFrame
    private let scale, fontSize: CGFloat
    private let reduceMotion: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    init?(lyric: LyricWordText, frame: PosterFrame, stage: CGSize, scale: CGFloat, fontSize: CGFloat, reduceMotion: Bool) {
        guard frame.direction.theme == 1, frame.direction.beat == .call, fontSize.isFinite, fontSize > 0,
              frame.cue.current?.source.utf8.elementsEqual(lyric.source.utf8) == true,
              let pair = Pair(lyric: lyric, groups: frame.cue.groups), let placement = Placement(stage: stage),
              let stamp = Stamp(answer: pair.answer.lyric, diameter: placement.diameter, fontSize: fontSize) else { return nil }
        self.pair = pair
        self.placement = placement
        self.stamp = stamp
        self.frame = frame
        self.scale = scale
        self.fontSize = fontSize
        self.reduceMotion = reduceMotion
    }

    var body: some View {
        Group {
            if placement.stacked {
                VStack(alignment: .trailing, spacing: placement.gap) {
                    disc
                    main
                }
            } else {
                HStack(spacing: 0) {
                    main.padding(.top, 3 * placement.gap)
                    disc.padding(.bottom, placement.gap)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
    }

    private var main: some View {
        let pop = frame.cue.pop
        return LyricMVText(lyric: pair.main.lyric, range: pair.main.localRange(pop?.range),
                           wholeLine: pop != nil && pop?.range == nil, scale: scale,
                           fontSize: max(51, fontSize), reduceMotion: reduceMotion,
                           groups: pair.main.groups, stage: placement.main, direction: frame.direction,
                           inks: frame.inks, pageRole: .horizontal)
            .frame(width: placement.main.width)
    }

    private var disc: some View {
        let inks = frame.inks
        let singing = pair.singing(frame.cue.pop?.range)
        let wait = contrast == .increased ? inks.ground : inks.ground.mixed(with: inks.ink, amount: 0.14)
        let paper = singing ? inks.ink : wait
        let ink = singing ? inks.ground : inks.ink.readable(on: wait)
        return Canvas { context, size in
            context.withCGContext { stamp.draw(in: $0, side: size.width, color: ink.uiColor.cgColor) }
        }
        .frame(width: placement.diameter, height: placement.diameter)
        .rotationEffect(.degrees(-10))
        .background(paper.color, in: Circle())
    }
}
