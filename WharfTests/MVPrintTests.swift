import Foundation
import Testing
import UIKit
@testable import Wharf

@Suite(.timeLimit(.minutes(1))) @MainActor
struct MVPrintTests {
    private struct Input {
        let track: TrackLyrics
        let score: LyricMVScore
        let suggestions: [Int: [LyricWordText.Ruby]]

        init(_ track: TrackLyrics, suggestions: [Int: [LyricWordText.Ruby]] = [:]) {
            self.track = track
            score = LyricMVScore(track: track)
            self.suggestions = suggestions
        }

        func frame(at time: Double, theme: Int = 2, picture: UIImage? = nil,
                   palette: LyricMVPalette = .fallback, highContrast: Bool = false) -> PosterFrame {
            let karaoke = KaraokeCue(track, at: time, ended: false)
            let cue = LyricMVCue(track: track, cue: karaoke, at: time, suggestions: suggestions)
            let direction = score.direction(at: time).themed(theme, beat: score.beat(at: time))
            let inks = LyricMVInks(palette: palette, highContrast: highContrast, scene: direction.scene,
                                   beat: direction.beat, theme: theme)
            return PosterFrame(cue: cue, time: time, direction: direction, picture: picture, inks: inks)
        }
    }

    private func aligned() async throws -> Input {
        typealias Store = SyncedLyricsStore
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 4, sha256: Data(repeating: 7, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "print", version: version, currentVersion: { version })
        let original = TrackLyrics(contents: """
        [00:01]｜空《そら》空空｜波《なみ》
        [00:06]Turn Turn the wheel
        """, source: "Fixture").original
        let alignment = Store.Alignment(duration: 10, lines: [
            .init(start: 1, end: 5.5, words: [
                .init(location: 1, length: 1, start: 1.25, end: 1.75),
                .init(location: 6, length: 1, start: 2.25, end: 2.75),
                .init(location: 7, length: 1, start: 3, end: 3.75),
                .init(location: 9, length: 1, start: 4.25, end: 5.25)
            ]),
            .init(start: 6, end: 10, words: [
                .init(location: 0, length: 4, start: 6.25, end: 7),
                .init(location: 5, length: 4, start: 7.25, end: 8),
                .init(location: 10, length: 9, start: 8.5, end: 9.75)
            ])
        ])
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) { alignment }
        let third = NSRange(location: 7, length: 1)
        return Input(TrackLyrics(saved: saved), suggestions: [0: [.init(source: third, base: third, reading: "から")]])
    }

    private func prepare(_ frame: PosterFrame, titleScale: CGFloat = 1) throws -> MVPrintedLine {
        let lyric = try #require(frame.cue.current)
        let theme = frame.direction.theme
        let readingSize: CGFloat = max([12, 15].contains(theme) ? 14 : 12, min(22, 39 * titleScale * 0.31))
        return MVPrintedLine(lyric: lyric, theme: theme, cues: frame.cue.spans, readingSize: readingSize)
    }

    @Test func savedOccurrencesKeepTheirOwnRubyAndTiming() async throws {
        let input = try await aligned()
        let frame = input.frame(at: 3)
        let jp = try prepare(frame)
        #expect(jp.japanese)
        #expect(jp.tokens.map { $0.word.text } == ["空", "空", "空", "波"])
        #expect(jp.tokens.map { $0.word.reading } == ["そら", nil, "から", "なみ"])
        #expect(jp.tokens.map(\.span) == [NSRange(location: 0, length: 6), NSRange(location: 6, length: 1),
                                         NSRange(location: 7, length: 1), NSRange(location: 8, length: 6)])
        #expect(frame.cue.pop?.range == NSRange(location: 7, length: 1))
        #expect(jp.tokens.compactMap(\.end) == [1.75, 2.75, 3.75, 5.25])
        #expect(jp.tokens.map { $0.word.duration } == [0.5, 0.5, 0.75, 1])
        // The layout clock includes the rests, not just the sum of word durations.
        #expect(jp.tokens.map { $0.word.start } == [0, 0.25, 0.4375, 0.75])
        #expect(jp.tokens.map { $0.word.end } == [0.125, 0.375, 0.625, 1])
        let english = try prepare(input.frame(at: 7.5))
        #expect(!english.japanese)
        #expect(english.tokens.map { $0.word.text } == ["Turn", "Turn", "the wheel"])
        #expect(english.tokens.map(\.separator) == ["", " ", " "])
        #expect(english.tokens.compactMap(\.end) == [7, 8, 9.75])
    }

    @Test func quotedRubyKeepsItsSeparatorAndIndependentCue() throws {
        let text = "red 「｜山《やま》」"
        let lyric = LyricWordText(text, showsReadings: true)
        let raw = text as NSString
        let mountain = try #require(lyric.ruby.first)
        let line = MVPrintedLine(lyric: lyric, theme: 5, cues: [
            .init(range: raw.range(of: "red"), start: 1, end: 2),
            .init(range: mountain.base, start: 2.5, end: 4)
        ], readingSize: 12)
        #expect(line.tokens.map { $0.word.text } == ["red", "「山」"])
        #expect(line.tokens.map(\.separator) == ["", " "])
        #expect(line.tokens.map(\.span) == [raw.range(of: "red "), raw.range(of: "「｜山《やま》」")])
        #expect(line.tokens.map { $0.word.reading } == [nil, "やま"])
        #expect(line.tokens.compactMap(\.end) == [2, 4])
        #expect(line.tokens.map { $0.word.duration } == [1, 1.5])
    }

    @Test func aReadingDoesNotCollapseSpacesInATimedPhraseOrAbsorbTheNextHit() {
        let text = "Go  空　don't,  stop!"
        let raw = text as NSString
        let sky = raw.range(of: "空")
        let reading = LyricWordText.Ruby(source: sky, base: sky, reading: "そら")
        let stop = raw.range(of: "  stop")
        let cues = [LyricMVCue.Interval(range: raw.range(of: "Go  空　don't"), start: 1, end: 2),
                    LyricMVCue.Interval(range: stop, start: 2.5, end: 3)]
        for shown in [true, false] {
            let lyric = LyricWordText(text, showsReadings: shown, suggestions: [reading])
            let line = MVPrintedLine(lyric: lyric, theme: 2, cues: cues, readingSize: 12)
            #expect(line.tokens.map { $0.word.text } == ["Go  空　don't,", "stop!"])
            #expect(line.tokens.map(\.separator) == ["", "  "])
            #expect(line.tokens.first?.word.reading == (shown ? "そら" : nil))
            #expect(line.tokens.map(\.span) == [NSRange(location: 0, length: stop.location),
                                              NSRange(location: stop.location, length: raw.length - stop.location)])
            #expect(line.tokens.compactMap(\.end) == [2, 3])
        }
    }

    @Test func authoredRubyRetainsSpacesBeforeUntimedPunctuation() throws {
        let text = "｜空《そら》  ！  Go"
        let lyric = LyricWordText(text, showsReadings: true)
        let sky = try #require(lyric.ruby.first)
        let go = (text as NSString).range(of: "Go")
        let line = MVPrintedLine(lyric: lyric, theme: 15, cues: [
            .init(range: sky.base, start: 1, end: 2), .init(range: go, start: 2, end: 3)
        ], readingSize: 14)
        #expect(line.tokens.map { $0.word.text } == ["空  ！", "Go"])
        #expect(line.tokens.first?.word.reading == "そら")
        #expect(line.tokens.last?.span == go)
    }

    private let wide = CGSize(width: 320, height: 128)
    private let spread = CGSize(width: 416, height: 176)

    private func panes() throws -> LyricMVPanes {
        let seam = CGRect(x: 200, y: 0, width: 16, height: spread.height)
        return try #require(LyricMVPanes(width: spread.width, division: seam))
    }

    private func renderer(_ size: CGSize) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format)
    }

    /// Compare only pixels from the same run, excluding row padding. No reference images or PNG encoding.
    @discardableResult
    private func render(_ line: MVPrintedLine, frame: PosterFrame, size: CGSize,
                        panes: LyricMVPanes? = nil, still: Bool = false) throws -> [Data] {
        // A transparent one-point border catches overdraw that a tight renderer would clip away.
        let canvas = CGSize(width: size.width + 2, height: size.height + 2)
        let image = renderer(canvas).image { context in
            context.cgContext.translateBy(x: 1, y: 1)
            line.draw(in: context.cgContext, size: size, frame: frame, at: frame.time, still: still, panes: panes)
        }
        let bitmap = try #require(image.cgImage)
        let bytes = try #require(bitmap.dataProvider?.data) as Data
        let step = bitmap.bitsPerPixel / 8
        let width = bitmap.width, height = bitmap.height
        func band(_ columns: Range<Int>, rows: Range<Int>) -> Data {
            var result = Data(capacity: rows.count * columns.count * step)
            for y in rows {
                let start = y * bitmap.bytesPerRow + columns.lowerBound * step
                result.append(bytes[start..<(start + columns.count * step)])
            }
            return result
        }
        let detail = "theme \(frame.direction.theme), \(line.japanese ? "JP" : "EN"), \(size)"
        let rows = 1..<(height - 1)
        let edges = [band(0..<width, rows: 0..<1), band(0..<width, rows: (height - 1)..<height),
                     band(0..<1, rows: rows), band((width - 1)..<width, rows: rows)]
        #expect(edges.allSatisfy { $0 == Data(count: $0.count) }, "Outside stage: \(detail)")
        var panels: [Data]
        if let panes {
            let left = 1 + Int(panes.left), right = 1 + Int(panes.left + panes.gutter)
            // Only continuous backgrounds and Noren's rod bridge the fold.
            // Piano and Sleeve retain their shared, unmarked ground.
            let theme = frame.direction.theme
            let rod = theme == 11 ? Int(ceil(min(size.height * 0.055, max(5, size.height * 0.02)))) : 0
            let seam = band(left..<right, rows: (1 + rod)..<(height - 1))
            panels = [band(1..<left, rows: rows), band(right..<(width - 1), rows: rows)]
            if [4, 7, 14, 20, 23].contains(theme) {
                panels.append(seam) // The bridge must be nonblank too.
                if theme == 14 {
                    // Every column carries solid wave color below the ground.
                    let ground = seam.prefix(step)
                    let bottom = seam.count - (right - left) * step
                    let continuous = stride(from: bottom, to: seam.count, by: step).allSatisfy { i in
                        !seam[i..<(i + step)].elementsEqual(ground)
                    }
                    #expect(continuous, "Cut wave: \(detail)")
                }
            } else if theme == 12 || theme == 18 {
                // Road has a flat shoulder, Pixel can have a single swatch.
                // Both, unlike discrete panels, must actually paint the fold.
                #expect(seam != Data(count: seam.count), "Unpainted fold: \(detail)")
                if theme == 18 {
                    // Only the lower outside tips can carry rail ink. Check the
                    // full width above them and the center down to the last row.
                    let start = rows.upperBound - rows.count / 10
                    var shoulder = band(left..<right, rows: 1..<start)
                    shoulder.append(band((left + 9)..<(right - 9), rows: start..<rows.upperBound))
                    #expect(shoulder.dropFirst(step) == shoulder.dropLast(step), "Mark on shoulder: \(detail)")
                    for x in [left, right] {
                        let tip = band((x - 1)..<(x + 1), rows: (height - 2)..<(height - 1))
                        #expect(tip.prefix(step) == tip.suffix(step) && tip.prefix(step) != shoulder.prefix(step),
                                "Cut rail: \(detail)")
                    }
                }
                #expect(panels.allSatisfy { $0.dropFirst(step) != $0.dropLast(step) })
                return panels + [seam]
            } else if theme == 17 || theme == 19 {
                let flat = seam.dropFirst(step) == seam.dropLast(step)
                #expect(flat, "Marks in gutter: \(detail)")
            } else {
                #expect(seam == Data(count: seam.count), "Painted gutter: \(detail)")
            }
        } else {
            panels = [band(1..<(width - 1), rows: rows)]
        }
        for panel in panels {
            let uniform = panel.dropFirst(step) == panel.dropLast(step)
            #expect(!uniform, "Blank panel: \(detail)")
        }
        return panels
    }

    @Test func posterTilesAndRoadShoulderCarryOnlyArtworkThroughTheFold() async throws {
        let input = try await aligned()
        let fold = try panes()
        for theme in [12, 18] {
            let line = try prepare(input.frame(at: 1, theme: theme))
            let rest = try render(line, frame: input.frame(at: 1, theme: theme), size: spread, panes: fold)
            for time in [1.45, 2.5, 3.25, 4.45] {
                let attack = try render(line, frame: input.frame(at: time, theme: theme), size: spread, panes: fold)
                #expect(attack[2] == rest[2], "A highlight crossed the fold on \(theme)")
                #expect(attack[0] != rest[0] || attack[1] != rest[1])
            }
        }
    }

    @Test func pixelSoftensOnlyTheUpperFoldBesideTheShortPage() async throws {
        let input = try await aligned()
        let frame = input.frame(at: 1, theme: 12)
        let line = try prepare(frame)
        let size = CGSize(width: 816, height: 316)
        let division = CGRect(x: 436, y: 0, width: 40, height: size.height)
        for mirrored in [false, true] {
            let fold = try #require(LyricMVPanes(width: size.width, division: division, mirrored: mirrored))
            let pixels = try render(line, frame: frame, size: size, panes: fold)[2]
            let attack = try render(line, frame: input.frame(at: 3.25, theme: 12), size: size, panes: fold)[2]
            #expect(pixels == attack)
            let width = Int(fold.gutter), height = Int(size.height)
            let unit = Int(MVPrint.tilePitch(width: fold.left, height: size.height))
            let stride = pixels.count / (width * height)
            func cell(_ i: Int, _ y: Int) -> Data {
                let offset = (i * unit + unit / 2)
                let x = mirrored ? width - 3 * unit + offset : width - 1 - offset
                let index = (width * y + x) * stride
                return pixels[index..<(index + stride)]
            }
            let ground = cell(0, 0)
            let above = 0..<(height / 2)
            #expect(above.allSatisfy { cell(0, $0) == ground })
            #expect(above.contains { cell(1, $0) != ground || cell(2, $0) != ground })
            #expect((0..<3).allSatisfy { cell($0, height - unit / 2) != ground })
        }
    }

    @Test func fractionalPosterJoinsHaveNoPartiallyCoveredPixels() async throws {
        let input = try await aligned()
        let division = CGRect(x: 200.5, y: 0, width: 16, height: spread.height)
        let fold = try #require(LyricMVPanes(width: spread.width, division: division))
        for theme in [12, 18] {
            let frame = input.frame(at: 1, theme: theme)
            let line = try prepare(frame)
            let bitmap = try #require(renderer(spread).image { context in
                line.draw(in: context.cgContext, size: spread, frame: frame, at: 1, still: false, panes: fold)
            }.cgImage)
            let data = try #require(bitmap.dataProvider?.data) as Data
            let step = bitmap.bitsPerPixel / 8
            func pixel(_ x: Int, _ y: Int) -> Data {
                let i = y * bitmap.bytesPerRow + x * step
                return data[i..<(i + step)]
            }
            let left = Int(floor(fold.left)), right = Int(floor(fold.left + fold.gutter))
            // At a half-pixel edge, each boundary column must belong to one
            // side, not show a third shade from two overlapping soft clips.
            for x in [left, right] {
                if theme == 18 {
                    // The diagonal crosses each boundary column once. At this
                    // scale it takes at most five rows of antialiasing to do so.
                    let shoulder = pixel((left + right) / 2, 0)
                    let rail = pixel(x == left ? x - 1 : x + 1, bitmap.height - 1)
                    let column = (0..<bitmap.height).map { pixel(x, $0) }
                    let top = column.prefix { $0 == shoulder }.count
                    let bottom = column.reversed().prefix { $0 == rail }.count
                    #expect(rail != shoulder && top >= bitmap.height * 9 / 10 && bottom > 0 &&
                            top + bottom >= bitmap.height - 5, "Road hairline, column \(x)")
                    continue
                }
                let clean = (0..<bitmap.height).allSatisfy { y in
                    let ink = pixel(x, y)
                    return ink == pixel(x - 1, y) || ink == pixel(x + 1, y)
                }
                #expect(clean, "Hairline on theme \(theme), column \(x)")
            }
        }
    }

    @Test func fractionalFoldsLeaveNoVerticalHairlines() throws {
        let size = CGSize(width: 80, height: 40)
        let fold = CGRect(x: 24.5, y: 0, width: 31, height: size.height)
        let bitmap = try #require(renderer(size).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            let left = MVPrint.FoldEdge(x: fold.minX, transform: cg.ctm)
            let right = MVPrint.FoldEdge(x: 0, transform: cg.ctm)
            for edge in [left, right] { edge.add(.black, top: 10) }
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(x: 0, y: 10, width: fold.minX, height: 30))
            cg.fill(CGRect(x: fold.maxX, y: 10, width: size.width - fold.maxX, height: 30))
            left.join(right, in: cg, fold: fold, ground: .white)
        }.cgImage)
        let data = try #require(bitmap.dataProvider?.data) as Data
        let step = bitmap.bitsPerPixel / 8
        let row = data[(20 * bitmap.bytesPerRow)..<(20 * bitmap.bytesPerRow + bitmap.width * step)]
        #expect(row.dropFirst(step).elementsEqual(row.dropLast(step)))
    }

    @Test func tideBridgesUnevenRowsWithoutInkOrMovingMarks() async throws {
        let input = try await aligned()
        let fold = try panes()
        // Ruby on both pages; the English saved phrase fits one row facing two.
        for (start, attacks) in [(1.0, [1.3, 2.5, 3.1, 4.5]), (6.0, [6.3, 7.5, 8.6])] {
            let line = try prepare(input.frame(at: start, theme: 14))
            func sample(_ time: Double) throws -> [Data] {
                try render(line, frame: input.frame(at: time, theme: 14), size: spread, panes: fold)
            }
            let rest = try sample(start)
            for time in attacks {
                let sung = try sample(time)
                #expect(sung[0] != rest[0] || sung[1] != rest[1])
                #expect(sung[2] == rest[2], "Tide's marker or lettering entered the bend")
            }
        }
        // No second phrase: only the wave reaches the fold and facing page.
        func solo(_ reading: String) throws -> [Data] {
            let track = TrackLyrics(contents: "[00:01]｜烏鵲《\(reading)》\n[00:04]", source: "Fixture")
            let frame = Input(track).frame(at: 2, theme: 14)
            return try render(prepare(frame), frame: frame, size: spread, panes: fold, still: true)
        }
        let first = try solo("うじゃく"), second = try solo("じゃくう")
        #expect(first[0] != second[0] && first[1...] == second[1...])
    }

    @Test func particleRestrictsOnlyBreaksEvenWhenRowsAreForced() throws {
        let frame = Input(TrackLyrics(contents: "[00:01]烏鵲が渡る\n[00:04]", source: "Fixture")).frame(at: 2)
        let cg = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let words = ["烏鵲", "が", "渡る"].map { text in
            MVPrintWord(text: text, reading: text == "烏鵲" ? "うじゃく" : nil, font: .systemFont(ofSize: 100),
                        heavy: nil, duration: 1, start: 0, end: 1, past: false, minReading: 12)
        }
        func rows(_ input: [MVPrintWord], _ count: Int?) -> [[Int]] {
            let page = MVPrint(cg: cg, size: wide, words: input, japanese: true, frame: frame,
                               active: 1, at: 2, still: true)
            return page.rows(in: page.bounds, count: count)
        }
        #expect(rows([], 0).isEmpty)
        #expect(rows(words, 0) == [[0, 1, 2]])
        #expect(rows(words, 3) == [[0, 1], [2]])
        #expect(rows([words[1]], 2) == [[0]])
        for input in [words, Array(repeating: words, count: 26).flatMap({ $0 })] {
            let groups = rows(input, nil)
            #expect(groups.flatMap { $0 } == Array(input.indices))
            #expect(groups.allSatisfy { row in row.first.map { !input.joinsLeft(at: $0) } == true })
        }
    }

    @Test func contoursKeepAnnotatedWordsWholeButFollowBareCharacters() {
        func word(_ text: String, _ reading: String?) -> MVPrintWord {
            MVPrintWord(text: text, reading: reading, font: .systemFont(ofSize: 100), heavy: nil,
                        duration: 1, start: 0, end: 1, past: false, minReading: 12)
        }
        #expect(word("空", "そら").contourCount == 1)
        #expect(word("空", nil).contourCount == 1)
        #expect(word("烏鵲", nil).contourCount == 2)
        let annotated = word("烏鵲", "うじゃく")
        #expect(annotated.glyphs == 2 && annotated.contourCount == 1)
        #expect(annotated.withPast(true).contourCount == 1)
    }

    @Test(arguments: [5, 7, 14])
    func changingOnlyTheReadingChangesOneCompactRail(theme: Int) throws {
        let width = 384, height = 256
        let size = CGSize(width: width, height: height)
        func sample(_ reading: String) throws -> Data {
            let source = "[00:01]｜烏鵲《\(reading)》\n[00:04]"
            let frame = Input(TrackLyrics(contents: source, source: "Fixture")).frame(at: 2, theme: theme)
            let line = try prepare(frame)
            #expect(line.japanese)
            #expect(line.tokens.map { $0.word.text } == ["烏鵲"])
            #expect(line.tokens.map { $0.word.reading } == [reading])
            return try render(line, frame: frame, size: size, still: true)[0]
        }

        // Permute the same kana so the metrics stay fixed but every position changes.
        let original = try sample("うじゃく"), rotated = try sample("じゃくう")
        try #require(original.count == rotated.count)
        let step = original.count / (width * height)
        let vertical = theme == 5
        var bounds = CGRect.null
        var occupied = Set<Int>()
        for byte in original.indices where original[byte] != rotated[byte] {
            let pixel = byte / step, x = pixel % width, y = pixel / width
            bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            occupied.insert(vertical ? y : x)
        }
        try #require(!bounds.isNull, "The reading must draw visible ink")
        let length = vertical ? bounds.height : bounds.width
        let depth = vertical ? bounds.width : bounds.height
        #expect(length < size.width / 2 && depth < length / 2)
        #expect(vertical ? bounds.minX > size.width / 2 : bounds.maxY < size.height * 0.6)

        // Project along the rail: allow spaces between kana, not the gap between two cells.
        let positions = occupied.sorted()
        let gap = zip(positions, positions.dropFirst()).map { $1 - $0 - 1 }.max() ?? 0
        #expect(CGFloat(gap) < length / 5)
    }

    @Test func repeatSeekAndWordGapsChangeOnlyTheCurrentPanel() async throws {
        let input = try await aligned()
        let fold = try panes()
        let line = try prepare(input.frame(at: 1))
        func sample(_ time: Double) throws -> [Data] {
            try render(line, frame: input.frame(at: time), size: spread, panes: fold)
        }
        // Trail runs left to right. Only the third 空 is on the second panel.
        let before = try sample(1)
        let first = try sample(1.5)
        #expect(first[0] != before[0] && first[1] == before[1])
        let gap = try sample(2.75)
        #expect(gap[0] != before[0] && gap[1] == before[1])
        let third = try sample(3.25)
        #expect(gap[0] == third[0] && gap[1] != third[1])
        for time in [1.0, 1.75, 2.75, 3.75, 5.25] {
            let frame = input.frame(at: time)
            #expect(frame.cue.pop == nil && frame.cue.spans.count == 4)
        }
        #expect(input.frame(at: 5.5).cue.current == nil)
        #expect(try sample(2.875) == gap)
        #expect(try sample(1.5) == first)
        #expect(try sample(3.25) == third)
    }

    @Test func lineOnlyPianoNeverInventsAWordOrAdvancesAcrossARepeat() throws {
        let input = Input(TrackLyrics(contents: "[00:01][00:07]Turn Turn the wheel\n[00:04]\n[00:10]", source: "Fixture"))
        let start = input.frame(at: 1, theme: 17)
        let pop = try #require(start.cue.pop)
        let line = try prepare(start)
        #expect(pop.range == nil && start.cue.spans.isEmpty)
        #expect(line.tokens.map { $0.word.text } == ["Turn", "Turn", "the", "wheel"])
        #expect(line.tokens.allSatisfy { $0.end == nil && !$0.word.past })
        let onset = try render(line, frame: start, size: wide)
        let late = try render(line, frame: input.frame(at: 3.75, theme: 17), size: wide)
        #expect(onset == late)
        #expect(input.frame(at: 4).cue.current == nil)
        let reprise = try #require(input.frame(at: 7, theme: 17).cue.pop)
        #expect(reprise.id != pop.id && reprise.range == nil && reprise.text.source == pop.text.source)
    }

    @Test func everyPrintDrawsOnPhoneWideAndFoldedStages() async throws {
        let input = try await aligned()
        let original = Input(input.track.asOriginal, suggestions: input.suggestions)
        let book = CGSize(width: 804, height: 600)
        let seam = CGRect(x: 390, y: 0, width: 34, height: book.height)
        let fold = try #require(LyricMVPanes(width: book.width, division: seam))
        func cover(_ first: UIColor, _ second: UIColor) -> UIImage {
            renderer(CGSize(width: 16, height: 16)).image { context in
                first.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
                second.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 16))
            }
        }
        let mono = cover(.darkGray, .lightGray)
        let color = cover(.blue, .orange)
        let grey = LyricMVPalette.sample(mono.cgImage)
        let vivid = LyricMVPalette.sample(color.cgImage)
        #expect(grey != .fallback && grey.field.saturationSpan < 0.11)
        #expect(vivid != .fallback && vivid.field.saturationSpan >= 0.11)

        // Full point geometry, 1× pixels. Release each bitmap before allocating the next one.
        func check(_ line: MVPrintedLine, _ frame: PosterFrame, _ size: CGSize,
                   panes: LyricMVPanes? = nil, still: Bool = false) throws {
            try autoreleasepool {
                _ = try render(line, frame: frame, size: size, panes: panes, still: still)
            }
        }
        for theme in 2...24 {
            for time in [3.125, 7.375] { // Japanese with ruby, then English with a saved multiword group.
                let timed = input.frame(at: time, theme: theme)
                let line = try prepare(timed, titleScale: 1.5)
                try check(line, timed, CGSize(width: 402, height: 874))
                let reduced = input.frame(at: time, theme: theme, highContrast: true)
                try check(line, reduced, CGSize(width: 874, height: 402), still: true)
                let whole = original.frame(at: time, theme: theme)
                #expect(whole.cue.pop != nil && whole.cue.pop?.range == nil && whole.cue.spans.isEmpty)
                try check(prepare(whole), whole, CGSize(width: 834, height: 1194))
                // Only one colored-art pass per script. As in KaraokeView, grey supplies inks but no photo.
                let jacket = input.frame(at: time, theme: theme, picture: color, palette: vivid)
                try check(line, jacket, CGSize(width: 1194, height: 834))
                let folded = input.frame(at: time, theme: theme, palette: grey)
                try check(line, folded, book, panes: fold)
            }
        }
    }
}
