import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterPairThemeLayoutTests {
    private func layout(_ theme: Int, first: String? = "A B", next: String? = "C", phase: Int = 0,
                        size: CGSize = CGSize(width: 354, height: 480),
                        viewport: CGSize = CGSize(width: 402, height: 874),
                        panes: LyricMVPanes? = nil, scale: CGFloat = 1) throws -> PosterPairLayout {
        func line(_ value: String) throws -> PosterPairText {
            let text = LyricWordText(value, showsReadings: true)
            return try #require(PosterPairText(text, beats: [], theme: theme, latin: true))
        }
        let a = try first.map { try line($0) }
        let b = try next.map { try line($0) }
        return try #require(PosterPairLayout(first: a, next: b, phase: phase, theme: theme, size: size,
                                             viewport: viewport, panes: panes, bleed: 24, scale: scale))
    }

    @Test(arguments: Array(1...24)) func horizontalPrint(_ theme: Int) throws {
        let page = try layout(theme)
        #expect(page.style.theme == theme)
        #expect(page.vertical == nil)
        let first = try #require(page.rows.first)
        let preview = page.rows.first(where: \.next)
        let next = try #require(preview)
        #expect(!first.next && (0.679...0.751).contains(next.size / first.size))
        #expect(page.rows.filter { !$0.next }.count <= 3 && page.rows.filter(\.next).count <= 3)
        for row in page.rows {
            #expect(row.size == (row.next ? next.size : first.size))
            let target = try #require(row.next ? page.nextTarget : page.firstTarget)
            for word in row.words {
                #expect(row.box.insetBy(dx: -0.01, dy: -0.01).contains(word.frame))
                #expect(target.insetBy(dx: -0.01, dy: -0.01).contains(word.frame))
                #expect(page.pictureRect?.intersects(word.frame) != true)
            }
            let expected = (row.box.width - row.last + row.first) * page.style.alignment(row.index, of: page.rows.count)
            #expect(abs(row.first - row.box.minX - expected) < 0.01)
        }
        for (p, q) in zip(page.rows, page.rows.dropFirst()) {
            if p.next == q.next { #expect(abs(q.top - p.bottom - p.size * page.style.lead) < 0.01) }
            else { #expect(q.top - p.bottom >= p.size * page.style.mid - 0.01) }
        }
    }

    @Test(arguments: [1, 7, 8, 9, 12, 13, 15, 19, 23]) func enlargementCapsAndBend(_ theme: Int) throws {
        let page = try layout(theme, first: "I", next: nil, scale: 2)
        let row = try #require(page.rows.first)
        let cap: CGFloat = [8, 9, 15].contains(theme) ? 0.30 : 0.27
        #expect(abs(row.size - 402 * cap * (theme == 7 ? 1 : 1.5)) < 0.01)
        if theme == 7 {
            let radius = try #require(row.hillRadius)
            let flat = row.box
            #expect(flat.minX == 14)
            #expect(flat.maxX == 340)
            #expect(flat.width == 326)
            #expect(abs(radius - (354 * 1.6 + 480 * 0.6)) < 0.01)
            #expect(row.box.height < 480)
        }
    }

    @Test(arguments: Array(1...24)) func largestTextKeepsBothPrintedLines(_ theme: Int) throws {
        // The stage excludes the header and transport. Compare what the
        // renderer actually gets, not the requested Dynamic Type multiplier.
        let stage = CGSize(width: 354, height: 494)
        func print(_ scale: CGFloat) throws -> PosterPairLayout {
            try layout(theme, first: "Blue Blue playing", next: "｜阿弥陀籤《あみだくじ》", size: stage, scale: scale)
        }
        let regular = try print(1), large = try print(3)
        let grows = [12, 19, 23].contains(theme)
        for preview in [false, true] {
            let before = try #require(regular.rows.first { $0.next == preview })
            let after = try #require(large.rows.first { $0.next == preview })
            #expect(after.size >= before.size && after.size <= before.size * 1.5 + 0.01)
            if grows { #expect(after.size > before.size) }
            let target = try #require(preview ? large.nextTarget : large.firstTarget)
            #expect(target.height >= 44 && CGRect(origin: .zero, size: stage).contains(target))
            let words = large.rows.filter { $0.next == preview }.flatMap(\.words)
            #expect(words.count == (preview ? 1 : 3))
            for word in words {
                #expect(target.insetBy(dx: -0.01, dy: -0.01).contains(word.frame))
                #expect(large.pictureRect?.intersects(word.frame) != true)
            }
            if preview {
                let old = try #require(before.words.first?.notes.first)
                let note = try #require(after.words.first?.notes.first)
                #expect(after.words.first?.readings.first?.text == "あみだくじ")
                #expect(note.maxY < after.inkTop && target.contains(note))
                #expect(grows ? note.height > old.height : note.height >= old.height)
            }
        }
        if [13, 19].contains(theme) {
            let old = try #require(regular.pictureRect), picture = try #require(large.pictureRect)
            let before = try #require(regular.rows.first?.box), after = try #require(large.rows.first?.box)
            #expect(abs(2 * picture.height - old.height) < 0.01)
            #expect(abs(after.height - before.height - picture.height) < 0.01)
        }
    }

    @Test func enlargedMinimumDoesNotDisplaceAPrintablePreview() throws {
        let room = CGSize(width: 210, height: 150)
        func pair(_ scale: CGFloat) throws -> PosterPairLayout {
            try layout(23, first: "Blue Blue playing", next: "｜阿弥陀籤《あみだくじ》", size: room, scale: scale)
        }
        let regular = try pair(1), large = try pair(1.5)
        #expect(large.firstTarget != nil && large.nextTarget != nil)
        for preview in [false, true] {
            let before = try #require(regular.rows.first { $0.next == preview })
            let after = try #require(large.rows.first { $0.next == preview })
            #expect(after.size >= before.size)
        }
    }

    @Test(arguments: [13, 19]) func artworkReservationIgnoresTypeFallback(_ theme: Int) throws {
        let stage = CGSize(width: 190, height: 182)
        let short = try layout(theme, first: "I", next: nil, size: stage, scale: 1.5)
        let tight = try layout(theme, first: "Blue Blue playing", next: "｜阿弥陀籤《あみだくじ》",
                               phase: 1, size: stage, scale: 1.5)
        let row = try #require(tight.rows.first)
        // A 25.5 pt enlarged preview would need a main line of at least 34 pt.
        #expect(row.size < 34 && tight.nextTarget != nil)
        #expect(tight.pictureRect == short.pictureRect)
        #expect(row.box == short.rows.first?.box)
    }

    @Test(arguments: [CGFloat(1), CGFloat(1.5)]) func reservedCoverAreas(_ scale: CGFloat) throws {
        let fraction: CGFloat = scale == 1 ? 1 : 0.5
        let front = try layout(13, scale: scale)
        let picture = try #require(front.pictureRect)
        #expect(abs(picture.minY - 402 * 0.035) < 0.01)
        #expect(abs(picture.height - 480 * 0.24 * fraction) < 0.01)
        let area = CGSize(width: 746, height: 234), screen = CGSize(width: 874, height: 402)
        let fixedCover = try #require(layout(19, phase: 0, size: area, viewport: screen, scale: scale).pictureRect)
        for i in 0...1 {
            let sleeve = try layout(19, phase: i, size: area, viewport: screen, scale: scale)
            let image = try #require(sleeve.pictureRect)
            #expect(image == fixedCover)
            #expect(abs(image.minX + 24) < 0.01)
            let expectedWidth = (746 * 0.33 + 24) * fraction
            #expect(abs(image.width - expectedWidth) < 0.01)
            #expect(sleeve.rows.contains { !$0.next })
            #expect(sleeve.rows.contains { $0.next })
            for row in sleeve.rows {
                let gap = row.box.minX - image.maxX
                #expect(abs(gap - 402 * 0.07) < 0.01)
                #expect(row.words.allSatisfy { !$0.frame.intersects(image) })
            }
        }
        let size = CGSize(width: 806, height: 436), view = CGSize(width: 951, height: 669)
        let division = CGRect(x: 419, y: 0, width: 41, height: 436)
        let panes = try #require(LyricMVPanes(width: 806, division: division))
        let folded = try layout(19, size: size, viewport: view, panes: panes, scale: scale)
        #expect(!folded.book)
        #expect(folded.pictureRect?.maxX == division.midX)
        #expect(folded.rows.allSatisfy { $0.box.minX > division.maxX })
        let page = try layout(13, size: size, viewport: view, panes: panes, scale: scale)
        #expect(page.book && page.pictureRect?.width == panes.left)
        #expect(page.rows.first?.box.minY != page.rows.last?.box.minY)
        for theme in [12, 13, 19, 23] {
            let pair = try layout(theme, first: "Blue Blue playing", next: "｜阿弥陀籤《あみだくじ》",
                                  size: size, viewport: view, panes: panes, scale: scale)
            let current = try #require(pair.firstTarget), preview = try #require(pair.nextTarget)
            #expect(!division.intersects(current) && !division.intersects(preview))
            for word in pair.rows.flatMap(\.words) {
                #expect(!division.intersects(word.frame) && pair.pictureRect?.intersects(word.frame) != true)
            }
        }
    }

    @Test(arguments: Array(1...24)) func introHasOnlyAnUnlitPreview(_ theme: Int) throws {
        let intro = try layout(theme, first: nil)
        #expect(intro.firstTarget == nil && intro.nextTarget != nil)
        #expect(!intro.firstTimed && intro.nextCount == 1)
        #expect(!intro.rows.isEmpty && intro.rows.allSatisfy(\.next))
    }

    private func manuscriptLine(_ values: [String]) throws -> PosterPairText {
        var location = 0
        let beats = values.enumerated().map { i, value in
            let range = NSRange(location: location, length: value.utf16.count)
            location += range.length
            return LyricMVCue.Interval(range: range, start: Double(i), end: Double(i + 1))
        }
        let source = LyricWordText(values.joined(), showsReadings: true)
        return try #require(PosterPairText(source, beats: beats, theme: 5, latin: false))
    }

    @Test(arguments: [false, true]) func manuscriptPhrasesKeepReadingsAndFixedGrid(_ wide: Bool) throws {
        let a = try manuscriptLine(["｜白い《しろい》", "｜紙に《かみに》", "｜名前を《なまえを》", "｜書く《かく》"])
        let b = try manuscriptLine(["｜坂の《さかの》", "｜上の《うえの》", "｜小さな《ちいさな》", "｜駅《えき》"])
        let mixed = try manuscriptLine(["Blue ", "lantern ", "｜灯して《ともして》"])
        let area = wide ? CGSize(width: 746, height: 350) : CGSize(width: 354, height: 494)
        let screen = wide ? CGSize(width: 874, height: 402) : CGSize(width: 402, height: 874)
        let sheet = PosterVertical.Manuscript(lines: [a, b, mixed])
        let grid = try #require(sheet.grid(size: area, viewport: screen))
        func page(_ first: PosterPairText, _ next: PosterPairText?, scale: CGFloat = 1) throws -> PosterPairLayout {
            try #require(PosterPairLayout(first: first, next: next, phase: 0, theme: 5, size: area,
                                          viewport: screen, panes: nil, bleed: 24, scale: scale, grid: grid))
        }
        let print = try page(a, b)
        let vertical = try #require(print.vertical)
        let words = vertical.columns.flatMap(\.words)
        #expect(grid.rows == (wide ? 3 : 5))
        #expect(vertical.columns.count == (wide ? 4 : 2))
        #expect(words.map(\.group.index) == [0, 1, 2, 3])
        #expect(words.flatMap(\.parts).flatMap(\.letters).map(\.plain.text).joined() == "白い紙に名前を書く")
        #expect(words.flatMap(\.parts).flatMap(\.notes).map(\.plain.text).joined() == "しろかみなまえか")
        let name = try #require(words.first { $0.group.index == 2 })
        #expect(abs(name.frame.height - 3 * grid.square) < 0.01)
        for (a, b) in zip(vertical.columns, vertical.columns.dropFirst()) {
            #expect(abs(a.frame.minX - b.frame.minX - 1.4 * grid.square) < 0.01)
            #expect(abs(a.size - 0.86 * grid.square) < 0.01)
        }
        for word in words {
            #expect(grid.box.insetBy(dx: -0.01, dy: -0.01).contains(word.occupied))
            for note in word.parts.flatMap(\.notes) {
                #expect(note.frame.minX > word.frame.maxX && note.size >= 10.99)
                #expect(word.occupied.insetBy(dx: -0.01, dy: -0.01).contains(note.frame))
            }
        }
        let preview = try #require(print.rows.first)
        #expect(print.rows.count == 1 && preview.next)
        #expect(preview.size == 20 && preview.ruby == 11 && preview.first == 0)
        #expect(preview.words.flatMap(\.readings).map(\.text) == ["さか", "うえ", "ちい", "えき"])
        for word in preview.words {
            #expect(grid.footer.contains(word.frame))
            for note in word.notes {
                #expect(note.maxY < preview.inkTop && word.frame.insetBy(dx: -0.01, dy: -0.01).contains(note))
            }
        }
        let enlarged = try page(a, b, scale: 1.5)
        let largerPreview = try #require(enlarged.rows.first)
        #expect(largerPreview.size >= preview.size && largerPreview.ruby >= preview.ruby)
        let slipped = try page(mixed, a)
        let before = try page(a, mixed)
        #expect(slipped.vertical?.columns.isEmpty == true && slipped.rows.contains { !$0.next })
        let horizontal = slipped.rows.filter { !$0.next }
        for row in horizontal {
            let center = (floor(row.mid / grid.square) + 0.5) * grid.square
            #expect(abs(row.mid - center) < 0.001)
            #expect(row.top > center - grid.square / 2 && row.bottom < center + grid.square / 2)
        }
        for (a, b) in zip(horizontal, horizontal.dropFirst()) {
            #expect(abs(b.mid - a.mid - grid.square) < 0.001)
        }
        #expect(before.vertical?.columns.map(\.frame) == vertical.columns.map(\.frame))
        for other in [before, slipped, enlarged] {
            #expect(other.firstTarget == print.firstTarget && other.nextTarget == print.nextTarget)
            #expect(other.vertical?.grid?.square == grid.square)
        }
        let final = try page(b, nil)
        #expect(final.vertical?.grid?.square == grid.square && final.nextTarget == nil)
    }

    @Test func manuscriptReservesTwoRowsForTheWholeSong() throws {
        let short = try manuscriptLine(["あき", "ふゆ"])
        let long = try manuscriptLine(Array(repeating: "｜港で《みなとで》", count: 10))
        let stage = CGSize(width: 354, height: 494), screen = CGSize(width: 402, height: 874)
        let sheet = PosterVertical.Manuscript(lines: [short, long])
        let grid = try #require(sheet.grid(size: stage, viewport: screen))
        #expect(grid.previewRows == 2)
        for next in [short, long] {
            let pair = try #require(PosterPairLayout(first: short, next: next, phase: 0, theme: 5, size: stage,
                                                    viewport: screen, panes: nil, bleed: 24, scale: 1, grid: grid))
            #expect(pair.firstTarget == grid.box && pair.nextTarget == grid.footer)
            #expect(pair.rows.flatMap(\.words).count == next.words.count)
            if next.words.count == 10 {
                #expect(pair.rows.count == 2)
                #expect(pair.rows.flatMap(\.words).flatMap(\.readings).map(\.text) == Array(repeating: "みなと", count: 10))
            }
        }
    }

    @Test func impossibleFinalLineDoesNotCompressManuscriptOrReserveAnotherPreviewRow() throws {
        let regular = try manuscriptLine(["てのひらに", "｜阿弥陀籤《あみだくじ》"])
        let next = try manuscriptLine(["風を", "見て", "遠い", "汽笛"])
        let final = try manuscriptLine(Array(repeating: "風音", count: 48))
        #expect(final.words.count == 48)
        let stage = CGSize(width: 354, height: 384), screen = CGSize(width: 402, height: 874)
        func grid(_ lines: [PosterPairText]) throws -> PosterVertical.Grid {
            try #require(PosterVertical.Manuscript(lines: lines).grid(size: stage, viewport: screen))
        }
        let original = try grid([regular, next])
        let extended = try grid([regular, next, final])
        #expect(original.rows == 5 && original.previewRows == 1)
        #expect(abs(original.typeSize - 57.964) < 0.001)
        #expect(extended.typeSize == original.typeSize && extended.columns == original.columns)
        #expect(extended.previewRows == original.previewRows && extended.footer == original.footer)
        let columns = try #require(PosterVertical.manuscriptColumns(regular, grid: extended))
        #expect(columns.first?.words.first?.parts.flatMap(\.letters).count == 5)
        #expect(PosterVertical.manuscriptColumns(final, grid: extended) == nil)
        // The outlier alone hands off to the existing exceptional-line renderer.
        let fallback = PosterPairLayout(first: final, next: nil, phase: 2, theme: 5, size: stage,
                                        viewport: screen, panes: nil, bleed: 24, scale: 1, grid: extended)
        #expect(fallback == nil)
    }

    @Test(arguments: ["whole", "adjacent", "gap"]) func mixedManuscriptKeepsSourceCuesAndRubyClear(_ mode: String) throws {
        // Same lyric, three clocks: one word, two adjacent intervals in a
        // joined group, and a short second interval after a genuine rest.
        let head: String
        switch mode {
        case "whole": head = "harborで"
        case "adjacent": head = "harbor<00:02.25>で"
        default: head = "harbor<00:02.15><00:02.25>で"
        }
        let lyrics = TrackLyrics(contents: "[00:01.00]<00:01.00>\(head)<00:02.50>｜待つ《まつ》<00:04.00>", source: "Fixture")
        let live = KaraokeCue(lyrics, at: 1, ended: false)
        let cue = LyricMVCue(track: lyrics, cue: live, at: 1)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: 5)
        let frame = PosterFrame(cue: cue, time: 1, direction: direction, picture: nil,
                                inks: LyricMVInks(palette: .fallback, theme: 5))
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: lyrics,
                                    size: CGSize(width: 746, height: 350), panes: nil,
                                    viewport: CGSize(width: 874, height: 402), bleed: 24, scale: 1))
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let row = try #require(page.layout.rows.first)
        let grid = try #require(page.layout.vertical?.grid)
        #expect(!row.next && page.layout.rows.count == 1)
        #expect(abs(row.mid - grid.box.midY) < 0.001)
        let parts = row.words.flatMap(\.group.parts)
        #expect(parts.map(\.plain.text).joined() == "harborで待つ")
        let wait = try #require(row.words.last)
        let prior = try #require(row.words.dropLast().last)
        let note = try #require(wait.notes.first)
        #expect(wait.readings.map(\.text) == ["ま"] && note.maxY < row.inkTop)
        let clearance = max(2.5, row.size * 0.08)
        #expect(wait.frame.minX - prior.frame.maxX >= clearance)
        #expect(note.minX - prior.frame.maxX >= clearance)
        func marks(_ time: Double) -> [PosterPairDrawing.Mark] {
            row.words.compactMap { drawing.mark($0, row: row, time: time) }
        }
        #expect(marks(1.0.nextDown).isEmpty && marks(1).first?.progress == 0)
        #expect(marks(2.50.nextDown).count == 1 && marks(2.50).count == 1)
        let previous = try #require(marks(2.50.nextDown).first)
        let waiting = try #require(marks(2.50).first)
        #expect(waiting.left - previous.right >= clearance)
        #expect(waiting.progress == 0 && waiting.beat?.start == 2.50)
        #expect(marks(4).isEmpty)
        if mode == "whole" {
            #expect(cue.spans.count == 2 && previous.whole)
            #expect(marks(1.75).first?.progress == 0.5)
            #expect(marks(2.20).first?.beat == previous.beat)
        } else {
            #expect(cue.spans.count == 3 && previous.progress == nil)
            let first = try #require(marks(2.14).first)
            #expect(first.beat?.end == (mode == "gap" ? 2.15 : 2.25))
            #expect(first.right <= previous.left + 0.001)
            #expect(marks(2.20).isEmpty == (mode == "gap"))
            #expect(marks(2.25).first?.beat == previous.beat && previous.beat?.start == 2.25)
            if mode == "gap" {
                #expect(marks(2.15).isEmpty && marks(2.25.nextDown).isEmpty)
            } else {
                #expect(marks(2.25.nextDown).first?.beat == first.beat)
            }
        }
    }

    @Test func manuscriptNineGroupsKeepTheirFullSizeWithAnImpossibleLastLine() throws {
        let ordinary = try manuscriptLine(Array(repeating: "風音", count: 9))
        let outlier = try manuscriptLine(Array(repeating: "風音", count: 48))
        let stage = CGSize(width: 354, height: 494), screen = CGSize(width: 402, height: 874)
        func page(_ lines: [PosterPairText]) throws -> PosterPairLayout {
            let grid = try #require(PosterVertical.Manuscript(lines: lines).grid(size: stage, viewport: screen))
            return try #require(PosterPairLayout(first: ordinary, next: nil, phase: 0, theme: 5, size: stage,
                                                 viewport: screen, panes: nil, bleed: 24, scale: 1, grid: grid))
        }
        let before = try page([ordinary]), after = try page([ordinary, outlier])
        let regular = try #require(before.vertical), extended = try #require(after.vertical)
        #expect(regular.grid?.rows == 6 && regular.grid?.previewRows == 2)
        #expect(regular.columns.flatMap(\.words).count == 9 && outlier.words.count == 48)
        let size = try #require(regular.columns.first?.size)
        #expect(abs(size - 58) < 0.5)
        #expect(regular.columns.map(\.frame) == extended.columns.map(\.frame))
        #expect(regular.grid?.footer == extended.grid?.footer)
    }

    @Test(arguments: [3, 24, 48]) func manuscriptQueuedLineCannotReorientTheLivePage(_ count: Int) throws {
        let measure = PosterPairMeasure()
        let stage = CGSize(width: 354, height: 494), screen = CGSize(width: 402, height: 874)
        func timed(_ word: String, start: Int, count: Int) -> String {
            let line = String(format: "[00:%02d.00]", start)
            return line + (1...count).map { word + String(format: "<00:%02d.00>", start + $0) }.joined()
        }
        let current = timed("｜風音《かざおと》", start: 1, count: 9)
        func compose(_ contents: String) throws -> (PosterPairPage, LyricMVCue) {
            let track = TrackLyrics(contents: contents, source: "Fixture")
            let live = KaraokeCue(track, at: 1.5, ended: false)
            let cue = LyricMVCue(track: track, cue: live, at: 1.5)
            let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: 5)
            let frame = PosterFrame(cue: cue, time: 1.5, direction: direction, picture: nil,
                                    inks: LyricMVInks(palette: .fallback, theme: 5))
            let page = try #require(measure.compose(frame, live: live, track: track, size: stage,
                                                    panes: nil, viewport: screen, bleed: 24, scale: 1))
            return (page, cue)
        }
        let (alone, source) = try compose(current)
        let (page, cue) = try compose(current + "\n" + timed("風音", start: 11, count: count))
        let before = try #require(alone.layout.vertical), after = try #require(page.layout.vertical)
        #expect(page.next?.text == String(repeating: "風音", count: count) && page.next?.time == 11)
        #expect(page.layout.firstTarget == alone.layout.firstTarget && page.layout.firstTimed)
        #expect(after.columns.map(\.frame) == before.columns.map(\.frame))
        let size = try #require(after.columns.first?.size)
        #expect(abs(size - 58) < 0.5)
        let words = after.columns.flatMap(\.words)
        #expect(words.count == 9 && source.spans.count == 9 && cue.spans == source.spans)
        #expect(words.flatMap(\.parts).compactMap(\.beat) == source.spans)
        for word in words {
            #expect(word.parts.flatMap(\.letters).map(\.plain.text).joined() == "風音")
            #expect(word.parts.flatMap(\.notes).map(\.plain.text).joined() == "かざおと")
        }
        if count == 3 {
            #expect(page.layout.nextTarget != nil && page.layout.nextCount == count)
            #expect(page.layout.rows.allSatisfy(\.next) && page.layout.rows.flatMap(\.words).count == count)
        } else {
            #expect(page.layout.rows.isEmpty && page.layout.nextCount == 0)
            #expect(page.layout.nextTarget == nil && page.arrival == nil)
        }
    }

    @Test func manuscriptIgnoresLinesFailingEitherIndependentLimit() throws {
        let ordinary = try manuscriptLine(["朝の", "風音"])
        let screen = CGSize(width: 402, height: 874)
        // A 26-character line can fit the preview but not the shallow grid.
        // The tall grid can fit 48 cells but two preview rows cannot.
        for (height, count) in [(205, 13), (494, 24)] {
            let area = CGSize(width: 354, height: CGFloat(height))
            let extra = try manuscriptLine(Array(repeating: "風音", count: count))
            let first = try #require(PosterVertical.Manuscript(lines: [ordinary]).grid(size: area, viewport: screen))
            let both = try #require(PosterVertical.Manuscript(lines: [ordinary, extra]).grid(size: area, viewport: screen))
            #expect(first.typeSize == both.typeSize && first.footer == both.footer)
        }
    }

    @Test func manuscriptLongWordContinuesWithTheSameReadingAndBeat() throws {
        let long = try manuscriptLine(["｜一二三四五六《いちにさんしごろく》"])
        let stage = CGSize(width: 746, height: 234), screen = CGSize(width: 874, height: 402)
        let grid = try #require(PosterVertical.Manuscript(lines: [long]).grid(size: stage, viewport: screen))
        let columns = try #require(PosterVertical.manuscriptColumns(long, grid: grid))
        #expect(grid.rows == 4 && columns.count == 2)
        let parts = columns.flatMap(\.words).flatMap(\.parts)
        #expect(parts.allSatisfy { $0.beat == long.words.first?.parts.first?.beat && $0.letters.count >= 2 })
        #expect(parts.flatMap(\.letters).map(\.plain.text).joined() == "一二三四五六")
        #expect(parts.flatMap(\.notes).map(\.plain.text).joined() == "いちにさんしごろく")
    }

    @Test func manuscriptDirectionIsLocalAndOtherVerticalStylesStillFollowTheSong() throws {
        let measure = PosterPairMeasure()
        func page(_ track: TrackLyrics, theme: Int) throws -> PosterPairLayout {
            let live = KaraokeCue(track, at: 1.1, ended: false)
            let cue = LyricMVCue(track: track, cue: live, at: 1.1)
            let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
            let frame = PosterFrame(cue: cue, time: 1.1, direction: direction, picture: nil,
                                    inks: LyricMVInks(palette: .fallback, theme: theme))
            return try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                                panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: 1)).layout
        }
        let first = "[00:01]あき\n[00:02]ふゆ\n"
        let mixed = TrackLyrics(contents: first + "[00:03]X", source: "Fixture")
        let japanese = TrackLyrics(contents: first + "[00:03]はる", source: "Fixture")
        for theme in [5, 11, 13] {
            let mixedPage = try page(mixed, theme: theme)
            #expect(mixedPage.style.theme == theme)
            #expect((mixedPage.vertical != nil) == (theme == 5))
            let upright = try page(japanese, theme: theme)
            #expect(upright.vertical != nil)
            if theme == 5 {
                #expect(upright.rows.count == 1 && upright.rows.allSatisfy(\.next))
                #expect(upright.vertical?.columns.allSatisfy({ !$0.next }) == true)
            } else {
                #expect(upright.rows.isEmpty)
            }
            #expect(upright.firstTarget != nil && upright.nextTarget != nil)
            let changed = try page(japanese, theme: 6)
            #expect(changed.style.theme == 6 && !changed.rows.isEmpty)
        }
    }
}
