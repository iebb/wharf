import SwiftUI
import UIKit

/// One typeset line. Source ranges, rather than displayed text, locate each
/// occurrence. No per-frame word breaking, matching, font loading or reading lookup.
@MainActor struct MVPrintedLine {
    struct Token {
        let span: NSRange
        let end: Double?
        let word: MVPrintWord
    }
    let japanese: Bool
    let tokens: [Token]

    init(lyric: LyricWordText, theme: Int, cues: [LyricMVCue.Interval], readingSize: CGFloat) {
        let source = lyric.source as NSString
        let units = LyricMVPages.words(lyric, groups: cues.map(\.range))
        let visible = units.map(\.text).joined()
        let japanese = visible.contains(where: LyricMVPages.upright)
        self.japanese = japanese
        let font = MVPrintFonts.face(theme: theme, text: visible, japanese: japanese)
        let heavy = theme == 15 ? MVPrintFonts.face(theme: theme, text: visible, japanese: japanese, heavy: true) : nil
        let base = cues.first?.start ?? 0
        let length = max(0.001, (cues.last?.end ?? 1) - base)
        var tokens = [Token]()
        var offset = 0
        for (i, unit) in units.enumerated() {
            defer { offset = unit.end }
            let span = NSRange(location: offset, length: unit.end - offset)
            let timing = cues.first { NSIntersectionRange(span, $0.range).length > 0 }
            let readings = lyric.ruby.filter { NSIntersectionRange(span, $0.base).length > 0 }
            let reading = readings.map(\.reading).joined(separator: " ")
            // Preserve inner spaces in a single saved phrase; don't drop a
            // letter if a valid saved group crosses a lexical word boundary.
            var text = unit.text
            if readings.isEmpty {
                text = source.substring(with: span).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !text.isEmpty else { continue }
            let start = timing.map { ($0.start - base) / length } ?? Double(i) / Double(units.count)
            let end = timing.map { ($0.end - base) / length } ?? Double(i+1) / Double(units.count)
            let word = MVPrintWord(text: text, reading: reading.isEmpty ? nil : reading, font: font, heavy: heavy,
                                   duration: CGFloat(timing.map { $0.end - $0.start } ?? 1),
                                   start: CGFloat(start), end: CGFloat(end), past: false, minReading: readingSize, theme: theme)
            tokens.append(Token(span: span, end: timing?.end, word: word))
        }
        self.tokens = tokens
    }

    func draw(in cg: CGContext, size: CGSize, frame: PosterFrame, at time: Double,
              still: Bool, panes: LyricMVPanes?, bleed: CGFloat = 0) {
        guard !tokens.isEmpty else { return }
        let selected = frame.cue.pop?.range.flatMap { range in tokens.firstIndex { NSIntersectionRange(range, $0.span).length > 0 } }
        let words = tokens.map { $0.word.withPast(!frame.cue.isQuiet && ($0.end.map { frame.time >= $0 } ?? false)) }
        let theme = frame.direction.theme
        // Share one pair of exact display-pixel boundaries. Two adjacent
        // antialiased clips otherwise leave part of the ground showing.
        let join: CGRect? = {
            guard let panes, theme == 12 || theme == 18 else { return nil }
            let fold = CGRect(x: panes.left, y: 0, width: panes.gutter, height: size.height)
            let pixels = fold.applying(cg.ctm).integral.applying(cg.ctm.inverted())
            return CGRect(x: pixels.minX, y: 0, width: pixels.width, height: size.height)
        }()
        @discardableResult
        func panel(_ rect: CGRect, _ indices: Range<Int>) -> MVPrint.FoldEdge? {
            guard !indices.isEmpty else { return nil }
            let active = selected.flatMap { indices.contains($0) ? $0 - indices.lowerBound : nil }
            cg.saveGState()
            cg.translateBy(x: rect.minX, y: rect.minY)
            // Keep both page clips intact. Only the background contours are
            // joined after the two independent word layouts have been drawn.
            let left = rect.minX <= 0 ? bleed : 0
            // A lone Tide phrase has no facing contour. Let its own wave run on.
            let solo = panes != nil && theme == 14 && indices == words.indices
            let right = solo || rect.maxX >= size.width - 0.01 ? bleed : 0
            var art = CGRect(x: -left, y: 0, width: (solo ? size.width : rect.width) + left + right, height: rect.height)
            // Pixel adds columns up to the facing page. Road leaves the
            // shoulder in between. Never move or resize a lyric to do this.
            if let join {
                if rect.minX == 0 {
                    art.size.width = left + (theme == 12 ? join.maxX : join.minX)
                } else {
                    art.origin.x = join.maxX - rect.minX
                    art.size.width -= art.origin.x
                }
            }
            var page = MVPrint(cg: cg, size: rect.size, words: Array(words[indices]), japanese: japanese, frame: frame,
                               active: active, at: time, still: still, art: art)
            if panes != nil, [4, 7, 14, 20, 23].contains(theme) {
                page.edge = MVPrint.FoldEdge(x: rect.minX == 0 ? rect.width : 0, transform: cg.ctm)
            }
            if theme == 12, let panes {
                let pitch = MVPrint.tilePitch(width: panes.left, height: size.height)
                page.bookTile = (pitch, rect.minX == 0, panes.right > 1.2 * size.height)
            }
            page.render()
            cg.restoreGState()
            return page.edge
        }
        guard let panes else {
            panel(CGRect(origin: .zero, size: size), words.indices)
            return
        }
        // A single score and a single jacket each own the entire line, not
        // two local copies with independent timing or artwork.
        if theme == 17 || theme == 19 {
            MVPrint(cg: cg, size: size, words: words, japanese: japanese, frame: frame,
                    active: selected, at: time, still: still, art: CGRect(origin: .zero, size: size).insetBy(dx: -bleed, dy: 0))
                .book(panes, frame: frame, at: time)
            return
        }
        let rtl = japanese && [5, 11, 13].contains(theme)
        let left = CGRect(x: 0, y: 0, width: panes.left, height: size.height)
        let right = CGRect(x: panes.left + panes.gutter, y: 0, width: panes.right, height: size.height)
        if theme == 18, let join {
            cg.saveGState()
            cg.setFillColor(frame.inks.t2.uiColor.cgColor)
            cg.fill(join)
            // Continue only the facing rails across the same pixel-aligned cuts.
            // Each tip reaches less than its 9 pt half-width into the shoulder.
            cg.clip(to: join)
            let ink = frame.inks.groundRole == .hot ? frame.inks.paper : frame.inks.hot
            cg.setFillColor(ink.uiColor.cgColor)
            func tip(_ page: CGRect, edge: CGFloat, width: CGFloat) {
                cg.beginPath()
                cg.addLines(between: MVPrint.Road(page: page).rail(at: edge, artWidth: width + bleed))
                cg.closePath()
                cg.fillPath()
            }
            tip(left, edge: join.minX, width: join.minX)
            if words.breakEdges.count > 2 {
                tip(right, edge: join.maxX, width: size.width - join.maxX)
            }
            cg.restoreGState()
        }
        func length(_ i: Int) -> CGFloat {
            theme == 11 ? CGFloat(words[i].glyphs) + 0.4 : words[i].width
        }
        if words.count == 1 {
            panel(rtl ? right : left, words.indices)
            return
        }
        let total = words.indices.reduce(CGFloat.zero) { $0 + length($1) }
        let target = total * (rtl ? right : left).width / (left.width + right.width)
        var prefix: CGFloat = 0, best = CGFloat.infinity, split = 1
        let cuts = words.breakEdges
        if cuts.count <= 2 {
            panel(rtl ? right : left, words.indices)
            return
        }
        for i in 1..<words.count {
            prefix += length(i - 1)
            guard !words.joinsLeft(at: i) else { continue }
            let delta = abs(prefix - target)
            if delta < best || (theme == 11 && delta == best) { best = delta; split = i }
        }
        let first = panel(rtl ? right : left, 0..<split)
        let last = panel(rtl ? left : right, split..<words.count)
        if let first, let last {
            let fold = CGRect(x: left.maxX, y: 0, width: panes.gutter, height: size.height)
            first.join(last, in: cg, fold: fold, ground: frame.inks.ground.uiColor)
        }
        if theme == 11 {
            // The cloths stop at the panel edges. Only the top rod continues
            // through the fold, even when one side wraps to another row.
            let rod = min(size.height * 0.055, max(5, size.height * 0.02))
            cg.saveGState()
            cg.setFillColor(frame.inks.ink.uiColor.cgColor)
            cg.fill(CGRect(x: -bleed, y: 0, width: size.width + bleed * 2, height: rod))
            cg.restoreGState()
        }
    }
}

struct MVPrintView: UIViewRepresentable {
    let lyric: LyricWordText
    let frame: PosterFrame
    let size: CGSize
    let panes: LyricMVPanes?
    let bleed: CGFloat
    let readingSize: CGFloat
    let time: Double
    let still: Bool
    let reduced: Bool
    let fraction: CGFloat

    final class Sheet: UIView {
        private var prepared: MVPrintedLine?
        private var input: MVPrintView?
        private var previous: MVPrintedLine?
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            contentMode = .redraw
            accessibilityElementsHidden = true
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { nil }
        func show(_ value: MVPrintView) {
            let prior = input
            input = value
            let frame = value.frame
            let switched = prior?.frame.direction.theme != frame.direction.theme
            if switched, prior != nil, window != nil, frame.exit == nil {
                let dissolve = CATransition()
                dissolve.type = .fade
                dissolve.duration = 0.2
                layer.add(dissolve, forKey: "page")
            }
            if let old = frame.exit, let cue = old.cue, let line = cue.current {
                if previous == nil || switched || prior?.frame.exit?.change != old.change || prior?.readingSize != value.readingSize {
                    previous = MVPrintedLine(lyric: line, theme: old.direction.theme, cues: cue.spans, readingSize: value.readingSize)
                }
            } else { previous = nil }
            if prior?.frame.direction.theme != frame.direction.theme || prior?.readingSize != value.readingSize ||
                prior?.lyric.source.utf8.elementsEqual(value.lyric.source.utf8) != true || prior?.lyric.ruby != value.lyric.ruby ||
                prior?.frame.cue.spans != frame.cue.spans {
                prepared = MVPrintedLine(lyric: value.lyric, theme: frame.direction.theme,
                                         cues: frame.cue.spans, readingSize: value.readingSize)
            } else if prior?.frame.cue.pop?.id == frame.cue.pop?.id,
                      prior?.frame.inks == frame.inks, prior?.frame.picture === frame.picture,
                      prior?.frame.cue.lineIndex == frame.cue.lineIndex, prior?.frame.cue.isQuiet == frame.cue.isQuiet,
                      prior?.still == value.still, prior?.size == value.size, prior?.bleed == value.bleed,
                      prior?.panes?.left == value.panes?.left, prior?.panes?.right == value.panes?.right,
                      prior?.fraction == value.fraction, prior?.reduced == value.reduced,
                      prior?.frame.exit?.change == frame.exit?.change,
                      prior?.time == value.time || (value.still && frame.cue.pop != nil) { return }
            setNeedsDisplay()
        }
        override func draw(_ rect: CGRect) {
            guard let input, let cg = UIGraphicsGetCurrentContext() else { return }
            guard let prepared else { return }
            let frame = input.frame
            @MainActor func page(_ line: MVPrintedLine, _ frame: PosterFrame, at time: Double, still: Bool) {
                cg.setFillColor(frame.inks.ground.uiColor.cgColor)
                cg.fill(bounds)
                let inner = bounds.insetBy(dx: input.bleed, dy: 0)
                guard !inner.isEmpty else { return }
                cg.saveGState()
                cg.translateBy(x: inner.minX, y: 0)
                line.draw(in: cg, size: inner.size, frame: frame, at: time, still: still, panes: input.panes, bleed: input.bleed)
                cg.restoreGState()
            }
            @MainActor func current() { page(prepared, frame, at: input.time, still: input.still) }
            guard let exit = frame.exit, input.fraction < 1 else { current(); return }
            let old = exit.inks.ground.uiColor
            MVChange.paint(in: cg, bounds: bounds, theme: frame.direction.theme, japanese: prepared.japanese,
                           mirrored: frame.direction.mirrored, reduced: input.reduced || input.panes != nil,
                           fraction: input.fraction, oldGround: old, newGround: frame.inks.ground.uiColor,
                           previous: {
                guard let cue = exit.cue, let previous = self.previous else {
                    cg.setFillColor(old.cgColor)
                    cg.fill(self.bounds)
                    return
                }
                let t = exit.change.previousTime
                let prior = PosterFrame(cue: cue, time: t, direction: exit.direction, picture: frame.picture, inks: exit.inks)
                page(previous, prior, at: t, still: true)
            }, current: current)
        }
    }
    func makeUIView(context: Context) -> Sheet { Sheet(frame: .zero) }
    func updateUIView(_ view: Sheet, context: Context) { view.show(self) }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Sheet, context: Context) -> CGSize? { size }
}
