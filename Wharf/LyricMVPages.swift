import SwiftUI

/// Both measures are physical, local to the lyric stage, not halves of the screen.
/// Use the same exclusion for the ink, the single seek button and the reader drag.
nonisolated struct LyricMVPanes: Shape, Equatable {
    let left, right, gutter: CGFloat
    var width: CGFloat { left + right + gutter }

    init?(width: CGFloat, division: CGRect?, mirrored: Bool = false) {
        guard let division, !division.isEmpty, division.height > division.width else { return nil }
        let first = division.minX - 12
        let last = width - division.maxX - 12
        guard min(first, last) >= 170 else { return nil }
        left = mirrored ? last : first
        right = mirrored ? first : last
        gutter = width - first - last
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(CGRect(x: rect.minX, y: rect.minY, width: left, height: rect.height))
        path.addRect(CGRect(x: rect.maxX - right, y: rect.minY, width: right, height: rect.height))
        return path
    }
}

/// Partition the *current* line in source order, independent of its playhead.
/// A page is a drawing instruction only. The original line owns timing, speech,
/// selection and copy. Repeated text is never used to look up an occurrence.
struct LyricMVPages {
    enum Role: Equatable, Sendable { case horizontal, column, calls, answer }

    struct Page {
        let role: Role
        let span: NSRange
        let lyric: LyricWordText
        let groups: [NSRange]

        init?(_ source: LyricWordText, groups: [NSRange], span: NSRange, role: Role) {
            guard let slice = source.popSlice(for: span), slice.source.utf16.count == span.length,
                  groups.allSatisfy({ NSIntersectionRange($0, span).length == 0 || Self.local($0, in: span) != nil })
            else { return nil }
            self.span = span
            self.lyric = slice
            self.role = role
            self.groups = groups.compactMap { Self.local($0, in: span) }
        }

        private static func local(_ range: NSRange, in span: NSRange) -> NSRange? {
            guard NSIntersectionRange(range, span) == range else { return nil }
            return NSRange(location: range.location - span.location, length: range.length)
        }

        func localRange(_ original: NSRange?) -> NSRange? {
            original.flatMap { Self.local($0, in: span) }
        }
    }

    let panes: LyricMVPanes
    let left: [Page]
    let right: Page

    init?(lyric: LyricWordText, groups: [NSRange], scene: LyricMVScene, panes: LyricMVPanes) {
        let source = lyric.source
        guard source.utf16.count <= 512, !source.contains(where: \.isNewline),
              !source.unicodeScalars.contains(where: { (0x0590...0x1CFF).contains($0.value) ||
                  (0xFB1D...0xFEFC).contains($0.value) || $0.properties.isBidiControl }) else { return nil }
        let words = Self.words(lyric, groups: groups)
        guard words.count >= 2 else { return nil }
        let ends = words.map(\.end)
        let text = words.map(\.text)
        let base = text.joined()
        let upright = scene == .quiet && (5...(lyric.ruby.isEmpty ? 7 : 9)).contains(base.count)
            && words.allSatisfy { $0.separator.isEmpty } && base.allSatisfy(Self.upright)
            && lyric.ruby.allSatisfy { $0.reading.allSatisfy(Self.upright) }
        func page(_ start: Int, _ end: Int, _ role: Role) -> Page? {
            let range = NSRange(location: start, length: end - start)
            return Page(lyric, groups: groups, span: range, role: role)
        }
        let end = source.utf16.count
        self.panes = panes
        if scene == .rush, let calls = Calls(text) {
            let cut = ends[calls.end - 1]
            guard let answer = page(cut, end, .answer) else { return nil }
            if let split = calls.split {
                let row = ends[split - 1]
                guard let upper = page(0, row, .calls), let lower = page(row, cut, .calls) else { return nil }
                left = [upper, lower]
            } else {
                guard let pair = page(0, cut, .calls) else { return nil }
                left = [pair]
            }
            right = answer
        } else {
            // Balance visible type, not delimiters or UTF-16 lengths. In a tie
            // keep the final reply separate rather than orphaning an opener.
            let target = CGFloat(base.count) * (upright ? 0.5 : panes.left / (panes.left + panes.right))
            var length = 0, cut = 0
            var nearest = CGFloat.infinity
            for i in words.indices.dropLast() {
                length += text[i].count
                let distance = abs(CGFloat(length) - target)
                if distance <= nearest { nearest = distance; cut = ends[i] }
            }
            let role: Role = upright ? .column : .horizontal
            guard let first = page(0, cut, role), let last = page(cut, end, role) else { return nil }
            left = [upright ? last : first]
            right = upright ? first : last
        }
    }

    static func upright(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return scalar.properties.isIdeographic || scalar.value == 0x3005 ||
            (0x3041...0x3096).contains(scalar.value) || (0x30A1...0x30FA).contains(scalar.value)
    }

    struct Word {
        let text: String
        let separator: String // Literal gap before the visible text; may straddle a cue boundary.
        let end: Int          // Original UTF-16 cut, independent of the printed gap and ruby.
    }

    /// Use the saved groups when present, including their complete authored
    /// notation. For line-only timing, use ordinary word boundaries instead.
    /// Attach punctuation to its neighbour; never peel a reading off its base.
    static func words(_ lyric: LyricWordText, groups: [NSRange]) -> [Word] {
        let source = lyric.source
        var starts = [Int: Int]() // Source start -> end of the protected word.
        if groups.isEmpty {
            source.enumerateSubstrings(in: source.startIndex..<source.endIndex, options: [.byWords, .substringNotRequired]) {
                _, range, _, _ in starts[range.lowerBound.utf16Offset(in: source)] = range.upperBound.utf16Offset(in: source)
            }
        } else {
            var end = 0
            for group in groups {
                guard group.location >= end, lyric.validatedRange(group) != nil else { return [] }
                end = NSMaxRange(group)
                starts[group.location] = end
            }
        }
        // The scan below consumes the complete markup at the delimiter,
        // skipping any lexical starts inside the pronunciation.
        for ruby in lyric.ruby {
            if let end = starts[ruby.base.location] { starts[ruby.source.location] = max(end, NSMaxRange(ruby.source)) }
        }
        var result = [Word]()
        var visible = [Character]()
        var gap = ""
        func emit(_ count: Int, endingAt end: Int) {
            guard count > 0 else { return }
            let part = visible.prefix(count)
            defer { visible.removeFirst(count) }
            // Only the outer gap belongs to layout. Keep literal whitespace
            // inside a phrase, including on either side of a collapsed reading.
            guard let first = part.firstIndex(where: { !$0.isWhitespace }),
                  let last = part.lastIndex(where: { !$0.isWhitespace }) else {
                gap += String(part)
                return
            }
            gap += String(part[..<first])
            result.append(Word(text: String(part[first...last]), separator: gap, end: end))
            gap = String(part[(last + 1)...])
        }
        let raw = source as NSString
        var offset = 0, readings = lyric.ruby[...]
        var skip = 0, protectedEnd = 0
        var opener: (index: Int, offset: Int)?
        for c in source {
            defer { offset += c.utf16.count }
            if offset < skip { continue }
            // A saved occurrence can start on *its own* leading spaces or
            // punctuation. Honor that boundary before inspecting the glyph.
            if let end = starts[offset] {
                if !groups.isEmpty || !"、。！？!?.,:;）」』】》…ーぁぃぅぇぉっゃゅょァィゥェォッャュョ".contains(c) {
                    emit(opener?.index ?? visible.count, endingAt: opener?.offset ?? offset)
                }
                protectedEnd = end
                opener = nil
            }
            if let ruby = readings.first, ruby.source.location == offset {
                visible.append(contentsOf: raw.substring(with: ruby.base))
                skip = NSMaxRange(ruby.source)
                readings.removeFirst()
                opener = nil
                continue
            }
            // Carry an untimed opening mark into the next token instead of
            // letting it glue two words (and two independent cues) together.
            let kind = c.unicodeScalars.first?.properties.generalCategory
            let quote = (c == "\"" || c == "'") && visible.last?.isWhitespace != false
            if offset >= protectedEnd, opener == nil, kind == .openPunctuation || kind == .initialPunctuation || quote {
                opener = (visible.count, offset)
            } else if !c.isPunctuation && !c.isWhitespace {
                opener = nil
            }
            visible.append(c)
        }
        emit(visible.count, endingAt: source.utf16.count)
        return result
    }

    /// A single page and a spread use the same repeat boundaries. Count printed
    /// punctuation even when it comes in a separate tile, never as a new cue.
    struct Calls {
        let end: Int
        let split: Int?
        let longPair: Bool

        init?(_ words: [String]) {
            guard words.count >= 3 else { return nil }
            let chunks = words.map { $0.lowercased() }
            let japanese = chunks.contains { $0.contains(where: LyricMVPages.upright) }
            for unit in 1...min(4, (chunks.count - 1) / 2) {
                let first = chunks.prefix(unit)
                let call = first.joined()
                guard call.count <= (japanese ? 6 : 8), call.contains(where: \.isLetter) else { continue }
                var index = unit
                while index + unit <= chunks.count, chunks[index..<(index + unit)].elementsEqual(first) { index += unit }
                guard index >= 2 * unit, index < chunks.count else { continue }
                let answer = chunks[index...].joined()
                guard answer.count <= 8, answer.contains(where: \.isLetter) else { continue }
                let count = index / unit
                end = index
                longPair = count == 2 && call.count > 6
                split = count >= 3 || longPair ? ((count + 1) / 2) * unit : nil
                return
            }
            return nil
        }
    }
}

/// All fragments sample the same entrance and one original occurrence. A nil
/// local range is not a line onset: only the original pop can declare one.
struct LyricMVPageInk: View {
    let pages: LyricMVPages
    let frame: PosterFrame
    let stage: CGSize
    let scale: CGFloat
    let fontSize: CGFloat
    let reduceMotion: Bool

    var body: some View {
        let spacing = min(10, max(3, stage.height * 0.025))
        let height = pages.left.count == 1 ? stage.height : max(1, (stage.height - spacing) / 2)
        HStack(spacing: frame.inks.sun == nil ? pages.panes.gutter : 0) {
            VStack(spacing: spacing) {
                ForEach(pages.left.indices, id: \.self) { index in
                    fragment(pages.left[index], width: pages.panes.left, height: height)
                }
            }
            if let sun = frame.inks.sun {
                // The shape may cross the fold; the type and hit regions may not.
                Path(sun.path(in: sunFrame(offset: pages.panes.left), mirrored: frame.direction.mirrored))
                    .fill(frame.inks.motif.color)
                    .frame(width: pages.panes.gutter, height: floor(stage.height)).clipped()
            }
            fragment(pages.right, width: pages.panes.right, height: stage.height,
                     offset: pages.panes.left + pages.panes.gutter)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func sunFrame(offset: CGFloat) -> CGRect {
        CGRect(x: -offset, y: 0, width: pages.panes.width, height: floor(stage.height))
    }

    private func fragment(_ page: LyricMVPages.Page, width: CGFloat, height: CGFloat, offset: CGFloat = 0) -> some View {
        let pop = frame.cue.pop
        return LyricMVText(lyric: page.lyric, range: page.localRange(pop?.range),
                           wholeLine: pop != nil && pop?.range == nil,
                           scale: scale, fontSize: fontSize, reduceMotion: reduceMotion,
                           groups: page.groups, stage: CGSize(width: width, height: height),
                           direction: frame.direction, inks: frame.inks, pageRole: page.role,
                           sunFrame: frame.inks.sun == nil ? nil : sunFrame(offset: offset))
            .frame(width: width)
    }
}
