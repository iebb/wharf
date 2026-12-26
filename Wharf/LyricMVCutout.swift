import SwiftUI
import UIKit

/// A quiet, far shot of the current sleeve. The caller owns the beat, the
/// playback clock and a single accessible action for the original whole line.
struct LyricMVCutout: View {
    struct Pair {
        let first, second: LyricMVPages.Page

        init?(lyric: LyricWordText, groups: [NSRange], wide: Bool) {
            let source = lyric.source
            guard source.utf16.count <= 512, !source.contains(where: \.isNewline),
                  !source.unicodeScalars.contains(where: { (0x0590...0x1CFF).contains($0.value) ||
                      (0xFB1D...0xFEFC).contains($0.value) || $0.properties.isBidiControl }) else { return nil }
            let words = LyricMVPages.words(lyric, groups: groups)
            guard words.count >= 2 else { return nil }
            let base = words.map(\.text).joined()
            let upright = base.allSatisfy(LyricMVPages.upright)
            let columns = !wide && upright && (5...(lyric.ruby.isEmpty ? 7 : 9)).contains(base.count)
                && lyric.ruby.allSatisfy { $0.reading.allSatisfy(LyricMVPages.upright) }
            let role: LyricMVPages.Role = columns ? .column : .horizontal

            // Balance printed bases, not notation. A short lead leaves the
            // longer reply a full measure. Never cut an aligned Latin word
            // into separate syllables just because their times are distinct.
            let target = CGFloat(base.count) * (upright ? 0.5 : 0.4)
            var count = 0, best = CGFloat.infinity
            var cut: Int?
            for i in words.indices.dropLast() {
                count += words[i].text.count
                let offset = words[i].end
                let index = String.Index(utf16Offset: offset, in: source)
                let before = source[source.index(before: index)], after = source[index]
                if before.isLetter && after.isLetter && !LyricMVPages.upright(before) && !LyricMVPages.upright(after) { continue }
                if words[i + 1].text.count == 1, "とをはがにのへでやもか".contains(words[i + 1].text) { continue }
                let distance = abs(CGFloat(count) - target)
                if distance < best { best = distance; cut = offset }
            }
            guard let cut,
                  let first = LyricMVPages.Page(lyric, groups: groups, span: NSRange(location: 0, length: cut), role: role),
                  let second = LyricMVPages.Page(lyric, groups: groups, span: NSRange(location: cut, length: source.utf16.count - cut), role: role),
                  first.lyric.spoken.contains(where: { $0.isLetter || $0.isNumber }),
                  second.lyric.spoken.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            self.first = first
            self.second = second
        }
    }

    private let pair: Pair
    private let frame: PosterFrame
    private let stage: CGSize
    private let scale, fontSize, gap: CGFloat
    private let reduceMotion, wide: Bool
    private let picture: UIImage

    init?(lyric: LyricWordText, frame: PosterFrame, stage: CGSize, scale: CGFloat, fontSize: CGFloat,
          reduceMotion: Bool, picture: UIImage?) {
        guard frame.direction.scene == .quiet, let picture, picture.size.width > 0, picture.size.height > 0,
              stage.width.isFinite, stage.height.isFinite, stage.width >= 250, fontSize.isFinite, fontSize > 0,
              frame.cue.current?.source.utf8.elementsEqual(lyric.source.utf8) == true else { return nil }
        let wide = stage.width >= 450 && stage.width >= stage.height * 1.15
        let gap = min(18, max(8, min(stage.width, stage.height) * 0.04))
        let minimum = max(lyric.ruby.isEmpty ? 23 : 30, fontSize * 0.65)
        guard stage.height >= max(wide ? 144 : 220, minimum * 4 + 2 * gap),
              let pair = Pair(lyric: lyric, groups: frame.cue.groups, wide: wide) else { return nil }
        self.pair = pair
        self.frame = frame
        self.stage = stage
        self.scale = scale
        self.fontSize = fontSize
        self.reduceMotion = reduceMotion
        self.picture = picture
        self.wide = wide
        self.gap = gap
    }

    var body: some View {
        let width = stage.width, height = floor(stage.height)
        Group {
            if pair.first.role == .column {
                // Read down the right rail first, then finish low on the left.
                let left = width * 0.26, right = width * 0.22
                HStack(spacing: gap) {
                    fragment(pair.second, width: left, height: height, alignment: .bottom)
                    cover(width: width - left - right - 2 * gap, height: height)
                    fragment(pair.first, width: right, height: height, alignment: .top)
                }
            } else if wide {
                let top = (height - gap) * 0.46
                let art = min(width * 0.4, top * 2.1)
                VStack(spacing: gap) {
                    HStack(spacing: gap) {
                        fragment(pair.first, width: width - art - gap, height: top, alignment: .leading)
                        cover(width: art, height: top)
                    }
                    fragment(pair.second, width: width, height: height - top - gap)
                }
            } else {
                let art = min(width * 0.78, (height - 2 * gap) * 0.48)
                let text = height - 2 * gap - art
                VStack(alignment: .trailing, spacing: gap) {
                    fragment(pair.first, width: width, height: text * 0.4, alignment: .bottom)
                    cover(width: width * 0.82, height: art)
                    fragment(pair.second, width: width, height: text * 0.6, alignment: .top)
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .fixedSize(horizontal: false, vertical: true)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func cover(width: CGFloat, height: CGFloat) -> some View {
        Image(uiImage: picture).renderingMode(.original).resizable().scaledToFill()
            .frame(width: width, height: height).clipped()
    }

    private func fragment(_ page: LyricMVPages.Page, width: CGFloat, height: CGFloat,
                          alignment: Alignment = .center) -> some View {
        let pop = frame.cue.pop
        return LyricMVText(lyric: page.lyric, range: page.localRange(pop?.range),
                           wholeLine: pop != nil && pop?.range == nil,
                           scale: scale, fontSize: fontSize, reduceMotion: reduceMotion,
                           groups: page.groups, stage: CGSize(width: width, height: height),
                           direction: frame.direction, inks: frame.inks, pageRole: page.role)
            .frame(width: width)
            // Report any overflow to the outer ViewThatFits; never mask lyrics.
            .frame(minHeight: height, alignment: alignment)
    }
}
