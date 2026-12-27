import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterPairPlaybackTests {
    // A blank timestamp releases the current line, not a lyric of its own.
    private let track = TrackLyrics(contents: """
    [00:05.45]<00:05.45>｜阿弥陀籤《あみだくじ》<00:07.65>
    [00:07.65]
    [00:09.45]<00:09.45>Wait<00:09.80> <00:09.95>for<00:10.30> <00:10.40>light<00:10.90>
    """, source: "Fixture")
    private let measure = PosterPairMeasure()

    private func compose(_ fixture: TrackLyrics? = nil, at time: Double, theme: Int,
                         reduced: Bool = false, rate: Double = 1) throws -> (PosterFrame, PosterPairPage) {
        let track = fixture ?? self.track
        let intervals = PosterIntervals(track)
        let projection = intervals.projection(at: time, theme: theme, reduced: reduced, rate: rate)
        let live = KaraokeCue(track, at: time, ended: false)
        let score = LyricMVScore(track: track)
        func direction(_ t: Double) -> LyricMVDirection {
            score.direction(at: t).themed(theme, beat: score.beat(at: t))
        }
        func inks(_ d: LyricMVDirection) -> LyricMVInks {
            LyricMVInks(palette: .fallback, scene: d.scene, beat: d.beat, theme: theme)
        }
        let current = direction(projection.quiet?.current.time ?? time)
        let exit = reduced ? nil : projection.change.map { change in
            let old = direction(change.previous.current.time ?? change.previousTime)
            return PosterExit(change: change, direction: old, inks: inks(old))
        }
        var frame = PosterFrame.projected(track: track, live: live, at: time, direction: current, picture: nil,
                                          inks: inks(current), exit: exit, quiet: projection.quiet, suggestions: [:], itemID: nil)
        frame.rate = rate
        frame.intervals = intervals
        frame.dense = intervals.still(lineID: projection.quiet?.current.id ?? live.current?.id, rate: rate)
        let page = try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                                panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: 1))
        return (frame, page)
    }

    @Test(arguments: [5, 12, 18]) func firstPaintAfterReturningToNormalSpeedUsesTheLiveWord(_ theme: Int) throws {
        let lyrics = TrackLyrics(contents: """
        [00:04.70]<00:04.70>｜名前《なまえ》を<00:06.50><00:06.60>坂の<00:07.20>
        """, source: "Fixture")
        let epoch = PosterPaintEpoch(listen: UUID(), seek: 4, speed: 2)
        // AV may still be frozen at updateUIView and advance before draw.
        for (queued, live) in [(6.20, 6.20), (6.20, 6.252), (6.49, 6.50), (6.49, 6.54), (6.49, 6.60)] {
            let (frame, page) = try compose(lyrics, at: queued, theme: theme, rate: 1)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
            try #require(frame.cue.spans.count == 2 && frame.cue.pop?.range != nil)
            let time = epoch.time(queued, drawing: drawing, current: epoch, playing: true, media: live)
            #expect(time == live)
            let expected = live < 6.50 ? frame.cue.spans[0] : (live >= 6.60 ? frame.cue.spans[1] : nil)
            let fraction: CGFloat?
            if theme == 5 {
                let grid = try #require(page.layout.vertical)
                let stroke = grid.stroke(at: time, drawing: drawing)
                #expect(stroke?.beat == expected)
                if let stroke {
                    let depths = stroke.segments.compactMap(\.depth)
                    #expect(depths.count == stroke.segments.count)
                    fraction = depths.reduce(0, +) / stroke.segments.reduce(0) { $0 + $1.frame.height }
                } else {
                    fraction = nil
                }
            } else {
                let marks = page.layout.rows.flatMap { row in
                    row.words.compactMap { drawing.mark($0, row: row, time: time) }
                }
                #expect(marks.count == (expected == nil ? 0 : 1))
                #expect(marks.first?.beat == expected)
                fraction = marks.first?.progress
            }
            if let expected {
                let actual = try #require(fraction)
                #expect(abs(Double(actual) - (live - expected.start) / (expected.end - expected.start)) < 1e-7)
            } else {
                #expect(fraction == nil)
            }
        }
        let (rest, page) = try compose(lyrics, at: 6.54, theme: theme)
        let still = PosterPairDrawing(frame: rest, page: page, reduced: false, reveal: nil)
        #expect(epoch.time(6.54, drawing: still, current: epoch, playing: true, media: 6.60) == 6.54)
    }

    @Test(arguments: [5, 12, 18]) func clearOnlyThePaintedWordAtItsRealRest(_ theme: Int) throws {
        let lyrics = TrackLyrics(contents: """
        [00:04.70]<00:04.70>｜名前《なまえ》を<00:06.50><00:06.60>坂の<00:07.20>
        """, source: "Fixture")
        let old = PosterPaintEpoch(listen: UUID(), seek: 4, speed: 1)
        let normal = PosterPaintEpoch(listen: old.listen, seek: old.seek, speed: 2)
        let (held, first) = try compose(lyrics, at: 6.49, theme: theme, rate: 2)
        let fast = PosterPairDrawing(frame: held, page: first, reduced: false, reveal: nil)
        let end = try #require(held.cue.pop?.end)
        let word = try #require(PosterPaintedWord(drawing: fast, epoch: old, end: end, painted: 6.49))
        let (rest, second) = try compose(lyrics, at: 6.50, theme: theme)
        let clear = PosterPairDrawing(frame: rest, page: second, reduced: false, reveal: nil)
        func flush(_ time: Double, _ now: Double, _ epoch: PosterPaintEpoch) -> Bool {
            word.needsDisplay(time, drawing: clear, epoch: epoch, wordEnd: nil, spans: rest.cue.spans, media: now)
        }
        #expect(flush(6.50, 6.50, normal))
        #expect(flush(6.536, 6.54, old))
        #expect(!flush(6.49, 6.54, normal))
        #expect(!flush(6.50, 6.49, normal))
        #expect(!flush(6.50, 6.60, normal))
        #expect(!flush(6.60, 6.60, normal))
        #expect(!flush(6.50, 6.54, .init(listen: UUID(), seek: old.seek, speed: 2)))
        #expect(!flush(6.50, 6.54, .init(listen: old.listen, seek: 5, speed: 2)))
        // A queued 6.49 that already drew the gap must not request another clear.
        let resolved = old.time(6.49, drawing: fast, current: old, playing: true, media: 6.54)
        #expect(PosterPaintedWord(drawing: fast, epoch: old, end: end, painted: resolved) == nil)
        #expect(PosterPaintedWord(drawing: clear, epoch: normal, end: nil, painted: 6.54) == nil)
    }

    @Test func aNewSpeedGetsOneMovingFrameAndThenAQuietRelease() throws {
        let lyrics = TrackLyrics(contents: "[00:04.70]<00:04.70>Blue<00:06.50>", source: "Fixture")
        let old = PosterPaintEpoch(listen: UUID(), seek: 4, speed: 1)
        let now = PosterPaintEpoch(listen: old.listen, seek: 4, speed: 2)
        let (frame, page) = try compose(lyrics, at: 6.20, theme: 12)
        let live = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let before = try #require(PosterPaintedWord(drawing: live, epoch: old, end: 6.50, painted: 6.18))
        #expect(before.needsDisplay(6.20, drawing: live, epoch: now, wordEnd: 6.50, spans: frame.cue.spans, media: 6.20))
        let after = try #require(PosterPaintedWord(drawing: live, epoch: now, end: 6.50, painted: 6.20))
        #expect(!after.needsDisplay(6.21, drawing: live, epoch: now, wordEnd: 6.50, spans: frame.cue.spans, media: 6.21))
        let (rest, held) = try compose(lyrics, at: 6.50, theme: 12)
        let quiet = PosterPairDrawing(frame: rest, page: held, reduced: false, reveal: nil)
        #expect(quiet.quiet && after.needsDisplay(6.50, drawing: quiet, epoch: now, wordEnd: nil,
                                                 spans: rest.cue.spans, media: 6.50))
    }

    @Test func deferredPaintCannotBorrowAnotherClockOrPage() throws {
        let epoch = PosterPaintEpoch(listen: UUID(), seek: 4, speed: 2)
        let (frame, page) = try compose(at: 6.20, theme: 12)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        for changed in [PosterPaintEpoch(listen: UUID(), seek: 4, speed: 2),
                        PosterPaintEpoch(listen: epoch.listen, seek: 5, speed: 2),
                        PosterPaintEpoch(listen: epoch.listen, seek: 4, speed: 4)] {
            #expect(epoch.time(6.20, drawing: drawing, current: changed, playing: true, media: 6.252) == 6.20)
        }
        #expect(epoch.time(6.20, drawing: drawing, current: epoch, playing: false, media: 6.252) == 6.20)
        for stale in [6.19, 9.45, 9.5, Double.nan, .infinity, -.infinity] {
            #expect(epoch.time(6.20, drawing: drawing, current: epoch, playing: true, media: stale) == 6.20)
        }
        let reduced = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
        #expect(epoch.time(6.20, drawing: reduced, current: epoch, playing: true, media: 6.252) == 6.20)
        let (quiet, moving) = try compose(at: 7.75, theme: 12)
        let handover = PosterPairDrawing(frame: quiet, page: moving, reduced: false, reveal: nil)
        #expect(quiet.exit != nil && handover.quiet)
        #expect(epoch.time(7.75, drawing: handover, current: epoch, playing: true, media: 7.8) == 7.75)
    }

    @Test(arguments: [5, 11, 13]) func verticalStrokeFollowsOneClockAcrossRubyAndSuffix(_ theme: Int) throws {
        let lyrics = TrackLyrics(contents: """
        [00:04.70]<00:04.70>｜名前《なまえ》を<00:06.50><00:06.60>坂の<00:06.85>上の<00:07.10>
        """, source: "Fixture")
        for rate in [1.0, 2.0] {
            let (frame, page) = try compose(lyrics, at: 4.70, theme: theme, rate: rate)
            let print = try #require(page.layout.vertical)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
            let cell = try #require(print.columns.first?.words.first?.parts.first?.letters.first?.frame.height)
            #expect(drawing.until == 6.50)
            #expect(print.stroke(at: 4.70.nextDown, drawing: drawing) == nil)
            // Include in-between frames, a frozen sample and a seek back.
            for t in [4.70, 4.77, 5.15, 5.31, 5.60, 5.60, 5.83, 6.05, 6.50.nextDown, 5.60] {
                let stroke = try #require(print.stroke(at: t, drawing: drawing))
                let depth = stroke.segments.compactMap(\.depth).reduce(0, +)
                #expect(stroke.beat == frame.cue.spans.first)
                let cells = CGFloat((t - 4.70) / 1.80 * 3)
                #expect(abs(depth / cell - cells) < 1e-6)
            }
            for t in [6.50, 6.55, 6.60.nextDown, 7.10] {
                #expect(print.stroke(at: t, drawing: drawing) == nil)
            }
            let a = try #require(print.stroke(at: 6.60, drawing: drawing))
            let b = try #require(print.stroke(at: 6.85, drawing: drawing))
            #expect(a.beat.range != b.beat.range && a.beat.end == b.beat.start)
            #expect((a.segments + b.segments).allSatisfy { $0.depth == nil })
            let reduced = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
            let steady = try #require(print.stroke(at: 5.60, drawing: reduced))
            #expect(reduced.until == nil && steady.segments.allSatisfy { $0.depth == nil })
        }
    }

    private func manuscriptPixel(_ drawing: PosterPairDrawing, at time: Double,
                                 x: CGFloat, y: CGFloat) throws -> LyricMVPalette.Swatch {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let cg = try #require(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                           bytesPerRow: 4, space: space, bitmapInfo: format))
            cg.translateBy(x: 0.5, y: 0.5)
            cg.scaleBy(x: 4, y: -4)
            cg.translateBy(x: -x, y: -y)
            drawing.draw(cg, bounds: CGRect(origin: .zero, size: drawing.layout.size), at: time)
        }
        return .init(red: Double(bytes[0]) / 255, green: Double(bytes[1]) / 255, blue: Double(bytes[2]) / 255)
    }

    @Test(arguments: [false, true]) func manuscriptTravelReadsInGrayscaleOnBothEdges(_ light: Bool) throws {
        let lyrics = TrackLyrics(contents: "[00:04.70]<00:04.70>｜名前《なまえ》を<00:06.50>", source: "Fixture")
        let (source, page) = try compose(lyrics, at: 5.60, theme: 5)
        let paper = LyricMVPalette(base: .paper, swatches: [.dark, .dark, .dark])
        let inks = LyricMVInks(palette: light ? paper : .fallback, theme: 5)
        let frame = PosterFrame(cue: source.cue, time: source.time, direction: source.direction, picture: nil, inks: inks)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let print = try #require(page.layout.vertical)
        let side = try #require(print.grid?.square)
        let stroke = try #require(print.stroke(at: 5.60, drawing: drawing))
        let body = try #require(stroke.segments.first?.frame)
        let cut = body.minY + 1.5 * side
        for sign in [CGFloat(-1), CGFloat(1)] {
            func sample(_ inset: CGFloat, _ delta: CGFloat) throws -> LyricMVPalette.Swatch {
                let x = body.midX + sign * (side / 2 - inset)
                return try manuscriptPixel(drawing, at: 5.60, x: x, y: cut + delta)
            }
            // Last quarter-point of the 5 pt travelled edge; immediately
            // beyond halfway only the 1 pt outline should still be present.
            let heavy = try sample(4.875, -0.5), empty = try sample(4.875, 0.5)
            let thin = try sample(0.5, 0.5), inside = try sample(1.25, 0.5)
            #expect(heavy.contrast(with: empty) >= 3)
            #expect(thin == heavy && inside == empty)
            let outside = try sample(-1, -0.5)
            #expect(outside == empty)
        }
    }

    @Test(arguments: [false, true]) func manuscriptInkClearsSolidRulesAndCompletedCellsKeepOnlyWash(_ high: Bool) throws {
        let lyrics = TrackLyrics(contents: "[00:04.50]<00:04.70>｜名前《なまえ》を<00:06.50><00:06.60>坂の<00:06.85>", source: "Fixture")
        let (source, page) = try compose(lyrics, at: 4.70, theme: 5)
        let print = try #require(page.layout.vertical)
        let side = try #require(print.grid?.square)
        let red = LyricMVPalette.Swatch(red: 1, green: 0, blue: 0)
        let light = LyricMVPalette(base: .paperWhite, swatches: [red, red, red])
        for palette in [light, LyricMVPalette.fallback] {
            let inks = LyricMVInks(palette: palette, highContrast: high, theme: 5)
            let frame = PosterFrame(cue: source.cue, time: source.time, direction: source.direction, picture: nil, inks: inks)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
            let stroke = try #require(print.stroke(at: 4.70, drawing: drawing))
            let body = try #require(stroke.segments.first?.frame)
            // The fixed rim uses the same ink as the active text and reading.
            let ink = try manuscriptPixel(drawing, at: 4.70, x: body.midX, y: body.minY + 0.375)
            let rule = try manuscriptPixel(drawing, at: 4.70, x: body.midX, y: body.minY + side)
            let oldUnderline = try manuscriptPixel(drawing, at: 6.50, x: body.midX, y: body.maxY - 0.375)
            #expect(oldUnderline == rule)
            func inside(_ time: Double, _ index: Int) throws -> LyricMVPalette.Swatch {
                try manuscriptPixel(drawing, at: time, x: body.midX, y: body.minY + CGFloat(index) * side + 2)
            }
            let blank = try inside(4.70, 0), filled = try inside(5.60, 0), wash = try inside(6.50, 0)
            for material in [blank, filled, rule, wash] {
                #expect(ink.contrast(with: material) >= (high ? 7.0 : 4.5))
            }
            #expect(wash != blank && wash.contrast(with: blank) < 1.2)
            for index in 0..<3 {
                let settled = try inside(6.55, index)
                #expect(settled == wash)
            }
        }
    }

    @Test func horizontalManuscriptTintTravelsUnderTheRuling() throws {
        let lyrics = TrackLyrics(contents: "[00:04]<00:04.70>｜River《リバー》<00:06.50>\n[00:10]Up", source: "Fixture")
        let (frame, page) = try compose(lyrics, at: 4.70, theme: 5)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let grid = try #require(page.layout.vertical?.grid)
        let row = try #require(page.layout.rows.first(where: { !$0.next }))
        let word = try #require(row.words.first)
        let box = word.frame
        // Probe the clear gap between the reading and the body, away from
        // both horizontal rails. Place the cut just beyond a vertical rule.
        let y = row.inkTop - 0.03 * row.size
        let rules = (0..<grid.columns).flatMap { i -> [CGFloat] in
            let x = grid.left + CGFloat(i) * grid.stride
            return [x, x + grid.square]
        }
        let x = try #require(rules.first { $0 > box.minX + 2 && $0 < box.maxX - 8 })
        let time = 4.70 + 1.80 * Double((x + 4 - box.minX) / box.width)
        func sample(_ t: Double, _ dx: CGFloat) throws -> LyricMVPalette.Swatch {
            try manuscriptPixel(drawing, at: t, x: x + dx, y: y)
        }
        let rule = try sample(4.70, 0), paper = try sample(4.70, 2)
        let fixed = try sample(time, 0), behind = try sample(time, 2), ahead = try sample(time, 6)
        let end = try sample(6.50.nextDown, 6), released = try sample(6.50, 2)
        #expect(fixed == rule && rule != paper)
        #expect(behind == end && behind != paper)
        #expect(ahead == paper && released == paper)
    }

    @Test func manuscriptOutlineIsPresentAtAttackAndGoneAtRelease() throws {
        let lyrics = TrackLyrics(contents: """
        [00:04.50]<00:04.70>｜名前《なまえ》を<00:06.50><00:06.60>坂の<00:06.85>
        """, source: "Fixture")
        let (frame, page) = try compose(lyrics, at: 4.70, theme: 5)
        let print = try #require(page.layout.vertical)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let stroke = try #require(print.stroke(at: 4.70, drawing: drawing))
        let segment = try #require(stroke.segments.first)
        #expect(segment.depth == 0)
        // Sample the top outline, away from the characters.
        func rim(at time: Double) throws -> LyricMVPalette.Swatch {
            try manuscriptPixel(drawing, at: time, x: segment.frame.midX, y: segment.frame.minY + 0.375)
        }
        let before = try rim(at: 4.70.nextDown), onset = try rim(at: 4.70)
        let last = try rim(at: 6.50.nextDown), rest = try rim(at: 6.50)
        #expect(onset.contrast(with: before) >= 3)
        #expect(last == onset && rest == before)
    }

    @Test(arguments: [5, 11, 13]) func verticalGroupedRunsKeepTheirOwnRanges(_ theme: Int) throws {
        let lyrics = TrackLyrics(contents: """
        [00:01]<00:01>｜見《み》<00:01.25>て<00:02.25>｜見《み》<00:02.50>て<00:03.50>
        """, source: "Fixture")
        let (frame, page) = try compose(lyrics, at: 1, theme: theme)
        let print = try #require(page.layout.vertical)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        try #require(frame.cue.spans.count == 4)
        for (index, beat) in frame.cue.spans.enumerated() {
            let middle = (beat.start + beat.end) / 2
            let stroke = try #require(print.stroke(at: middle, drawing: drawing))
            #expect(stroke.beat == beat && stroke.segments.count == 1)
            let segment = try #require(stroke.segments.first)
            if index.isMultiple(of: 2) {
                #expect(segment.depth == nil)
            } else {
                let depth = try #require(segment.depth)
                #expect(abs(depth - segment.frame.height / 2) < 1e-6)
            }
        }
    }

    @Test func verticalStrokeContinuesAtTheTopOfTheNextColumn() throws {
        let lyrics = TrackLyrics(contents: "[00:01]<00:01>あいうえおかきくけこさ<00:02>", source: "Fixture")
        let (frame, page) = try compose(lyrics, at: 1, theme: 5)
        let print = try #require(page.layout.vertical)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let start = try #require(print.stroke(at: 1, drawing: drawing))
        try #require(start.segments.count == 2)
        let first = start.segments[0].frame, second = start.segments[1].frame
        #expect(first.minX > second.minX)
        let total = first.height + second.height
        let turn = 1 + Double(first.height / total)
        for t in [turn - 0.01, turn, turn + 0.01, 1.99] {
            let stroke = try #require(print.stroke(at: t, drawing: drawing))
            let depth = stroke.segments.compactMap(\.depth)
            try #require(depth.count == 2)
            let distance = CGFloat(t - 1) * total
            #expect(abs(depth[0] - min(first.height, distance)) < 1e-6)
            #expect(abs(depth[1] - max(0, distance - first.height)) < 1e-6)
        }
    }

    @Test(arguments: [12, 23]) func changeKeepsOneUnlitGroupAndItsReading(_ theme: Int) throws {
        // Route has no exit window. Exercise every style with a window
        // alongside the original Pixel case, keeping both test cases intact.
        try checkQuietPage(theme)
        if theme == 12 {
            for other in 1...24 where other != 12 && other != 23 {
                try checkQuietPage(other)
            }
        }
    }

    private func checkQuietPage(_ theme: Int) throws {
        // Keep Manuscript on its horizontal path, where the same preview
        // was previously eligible to slide into the main row.
        let incoming = theme == 5 ? "｜Sky《そら》" : "｜港《みなと》"
        let lyrics = TrackLyrics(contents: """
        [00:01]<00:01>West<00:02>
        [00:03]<00:03>\(incoming)<00:04.95>
        [00:05]<00:05>New <00:05.6>day<00:06.1>
        """, source: "Fixture")
        let (_, before) = try compose(lyrics, at: 2.0.nextDown, theme: theme)
        let (live, onset) = try compose(lyrics, at: 3, theme: theme)
        let start = try #require(before.layout.rows.first(where: \.next)?.words.first)
        let main = try #require(onset.layout.rows.first)
        let end = try #require(main.words.first)
        let note = try #require(end.notes.first)
        try #require(!main.next && main.words.count == 1 && end.notes.count == 1)
        try #require(onset.layout.rows.flatMap(\.words).count == 3 && onset.layout.nextCount == 2)
        #expect(start.frame != end.frame)
        #expect(end.readings.map(\.text) == [theme == 5 ? "そら" : "みなと"])
        let intervals = PosterIntervals(lyrics)
        let move = try #require(intervals.handover(to: lyrics.lines[1].id, rate: 1))
        #expect(move.start == 2 && move.duration == 0.55)
        func sample(_ time: Double) -> PreviewPassage {
            PreviewPassage(track: lyrics, seek: 0, running: true, theme: theme, time: time)
        }

        // Reference the separately composed vocal destination, unlit. Only
        // the following preview waits for the scheduling boundary; Route
        // already shows both rows. Never use a moving frame as the baseline.
        let attack = PosterPairDrawing(frame: live, page: onset, reduced: false, reveal: nil)
        let unlit = try raster(attack, at: 3.0.nextDown)
        let changed = try raster(attack, at: 3) != unlit
        #expect(changed && attack.until == 4.95)
        let beat = try #require(live.cue.spans.first)
        #expect(attack.progress(beat, at: 3) == 0)
        let halfway = try #require(attack.progress(beat, at: (beat.start + beat.end) / 2))
        #expect(abs(halfway - 0.5) < 1e-10 && attack.progress(beat, at: beat.end) == nil)
        var waiting = live
        waiting.exit = try compose(lyrics, at: move.start, theme: theme).0.exit
        let ready = PosterPairDrawing(frame: waiting, page: onset, reduced: false, reveal: nil)
        let reference = theme == 23 ? unlit : (try raster(ready, at: 3.0.nextDown))
        // Reject a blank yet stationary print, including missing kana.
        func printed(_ rect: CGRect) -> Bool {
            let width = Int(onset.layout.size.width) * 2
            let box = theme == 14 ? rect.applying(ready.tidePose(main, index: 0)) : rect
            for y in max(0, Int(box.minY * 2))..<min(reference.count / width, Int(ceil(box.maxY * 2))) {
                for x in max(0, Int(box.minX * 2))..<min(width, Int(ceil(box.maxX * 2))) {
                    if ink(reference[y * width + x]).contrast(with: live.inks.ground) >= 3 { return true }
                }
            }
            return false
        }
        let body = CGRect(x: end.frame.minX, y: main.inkTop, width: end.frame.width, height: main.bottom - main.inkTop)
        #expect(printed(body) && printed(note), "Missing word or reading on style \(theme)")

        let phases = [0.0, 0.25, 0.50, 0.75, 0.999, 0.50].map { move.start + $0 * move.duration }
        var samples = phases + [move.end.nextDown, move.start]
        if theme == 23 { samples += [move.end, 2.75, 3.0.nextDown, move.start] }
        let expected: PosterChange? = theme == 23 ? nil : move
        for t in samples {
            let (frame, page) = try compose(lyrics, at: t, theme: theme)
            let reveal = page.reveal(for: sample(t), after: sample(t.nextDown), continuing: nil)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: theme == 23 ? nil : reveal)
            #expect(intervals.change(at: t, theme: theme, reduced: false) == expected)
            #expect(frame.exit?.change == expected && drawing.exit?.change == expected)
            if t < move.end { #expect(reveal == nil) }
            #expect(drawing.until == nil && drawing.quiet && frame.cue.isQuiet && frame.cue.pop == nil)
            #expect(page.current?.time == 3 && page.next?.time == 5 && page.arrival?.start == move.end)
            #expect(page.layout.firstTarget == onset.layout.firstTarget && page.layout.nextTarget == onset.layout.nextTarget)
            try #require(page.layout.rows.count == onset.layout.rows.count)
            for (row, target) in zip(page.layout.rows, onset.layout.rows) {
                #expect(row.next == target.next && row.size == target.size && row.ruby == target.ruby)
                #expect(row.top == target.top && row.inkTop == target.inkTop)
                #expect(row.baseline == target.baseline && row.bottom == target.bottom)
                #expect(row.words.map(\.frame) == target.words.map(\.frame))
                #expect(row.words.map(\.baseX) == target.words.map(\.baseX))
                #expect(row.words.map(\.notes) == target.words.map(\.notes))
                #expect(row.words.flatMap(\.readings).map(\.text) == target.words.flatMap(\.readings).map(\.text))
                for word in row.words {
                    #expect(!drawing.lit(word, row: row, time: t) && drawing.mark(word, row: row, time: t) == nil)
                    #expect(drawing.opacity(word, row: row, time: t) == (row.next && theme != 23 ? 0 : 1))
                }
            }
            let fixed = try raster(drawing, at: t) == reference
            #expect(fixed, "Style \(theme) changed during the quiet handover at \(t)")
        }
        let (settledFrame, settled) = try compose(lyrics, at: move.end, theme: theme)
        #expect(settledFrame.exit == nil && settled.layout.rows.first?.words.first?.frame == end.frame)
        #expect(settled.arrival?.start == move.end && onset.arrival?.start == move.end)
        let arrival = try #require(settled.reveal(for: sample(move.end), after: sample(move.end.nextDown), continuing: nil))
        #expect(onset.reveal(for: sample(3), after: sample(2.99), continuing: arrival.start) == nil)
        #expect(live.exit == nil && live.cue.pop?.elapsed == 0)
        if theme != 23 {
            let preview = PosterPairDrawing(frame: settledFrame, page: settled, reduced: false, reveal: arrival)
            #expect(preview.until == arrival.end && arrival.end < 3)
            for row in settled.layout.rows {
                for word in row.words {
                    #expect(preview.opacity(word, row: row, time: move.end) == (row.next ? 0 : 1))
                    #expect(preview.opacity(word, row: row, time: arrival.end) == 1)
                }
            }
        }
        let (still, page) = try compose(lyrics, at: 2.25, theme: theme, reduced: true)
        let drawing = PosterPairDrawing(frame: still, page: page, reduced: true, reveal: page.arrival)
        #expect(still.exit == nil && drawing.exit == nil && drawing.reveal == nil && drawing.until == nil)
        #expect(page.layout.rows.first?.words.first?.frame == end.frame)
        #expect(page.layout.rows.first?.words.first?.notes == end.notes)
    }

    @Test(arguments: 1...24) func northIsWholeAndLiveOnItsFirstFrame(_ theme: Int) throws {
        let lyrics = TrackLyrics(contents: """
        [00:00]<00:00>Start<00:02>
        [00:04]<00:04>West<00:05>
        [00:08]<00:08>｜待《ま》つ<00:08.1>
        [00:08.6]<00:08.6>North<00:08.7>  <00:08.75>Gate<00:08.85>  <00:08.9>Open<00:09>
        [00:09.7]<00:09.7>East<00:10.1>
        [00:14]<00:14>South<00:15>
        [00:18]<00:18>End<00:19>
        """, source: "Fixture")
        let map = PosterIntervals(lyrics)
        for rate in [1.0, 2.0] {
            #expect((map.change(at: 2, theme: theme, reduced: false, rate: rate) != nil) == (theme != 23))
            for t in [5.1, 8.15, 9.1, 10.2] {
                #expect(map.change(at: t, theme: theme, reduced: false, rate: rate) == nil)
            }
            #expect((map.change(at: 15, theme: theme, reduced: false, rate: rate) != nil) == (theme != 23))
            for t in [8.1, 8.6.nextDown, 8.6, 8.7.nextDown, 8.7, 8.6] {
                let (frame, page) = try compose(lyrics, at: t, theme: theme, rate: rate)
                #expect(frame.exit == nil && page.arrival == nil)
                let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: page.arrival)
                #expect(drawing.exit == nil && drawing.reveal == nil && drawing.until == nil)
                let waiting = t < 8.6
                let sung = t >= 8.6 && t < 8.7
                #expect((waiting ? page.next : page.current)?.text == "North  Gate  Open")
                var north = 0, active = 0
                for row in page.layout.rows {
                    for word in row.words {
                        #expect(drawing.opacity(word, row: row, time: t) == 1)
                        if word.group.start == 8.6 {
                            north += 1
                            #expect(row.next == waiting)
                            #expect(drawing.lit(word, row: row, time: t) == sung)
                        }
                        if drawing.lit(word, row: row, time: t) { active += 1 }
                    }
                }
                #expect(north == 1 && active == (sung ? 1 : 0))
                if t == 8.6 { #expect(frame.cue.pop?.elapsed == 0 && frame.cue.pop?.text.source == "North") }
            }
        }
    }

    @Test(arguments: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]) func groupFadesUseListeningTime(_ rate: Double) throws {
        let stamp = rate <= 1 ? "03" : "05"
        let lyrics = TrackLyrics(contents: """
        [00:01.00]<00:01.00>Now<00:\(stamp).00>
        [00:\(stamp).00]<00:\(stamp).00>North  <00:\(stamp).30>Gate  <00:\(stamp).55>Open<00:06.00>
        """, source: "Fixture")
        let (frame, page) = try compose(lyrics, at: 1, theme: 12, rate: rate)
        func sample(_ time: Double, paused: Bool = false, seek: UInt64 = 0) -> PreviewPassage {
            PreviewPassage(track: lyrics, seek: seek, running: !paused, theme: 12, time: time, holding: paused, speed: rate)
        }
        let entry = try #require(page.reveal(for: sample(1), after: sample(0.99), continuing: nil))
        #expect(entry.count == 3 && abs((entry.end - 1) / rate - 0.4) < 1e-10)
        let paused = sample(1 + 0.08 * rate, paused: true)
        let hold = try #require(page.reveal(for: paused, after: sample(1), continuing: entry.start))
        #expect(abs(hold.opacity(0, at: paused.time) - 0.5) < 1e-10)
        #expect(abs(entry.opacity(2, at: entry.end - 0.08 * rate) - 0.5) < 1e-10)
        let sought = sample(paused.time, paused: true, seek: 1)
        #expect(page.reveal(for: sought, after: paused, continuing: hold.start) == nil)
        #expect(page.reveal(for: sample(paused.time, seek: 1), after: sought, continuing: nil) == nil)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: entry)
        #expect(drawing.reveal?.end == entry.end)
        for row in page.layout.rows {
            for word in row.words {
                #expect(drawing.opacity(word, row: row, time: 1) == (row.next ? 0 : 1))
                #expect(drawing.opacity(word, row: row, time: 2.70) == 1)
            }
        }
    }

    @Test func reserveThreeHundredMillisecondsEvenWhenTheWindowIsTight() throws {
        func arrival(_ cue: Double, count: Int = 2, rate: Double = 2) -> PosterPairPage.Arrival? {
            .plan(from: 1, cue: cue, move: nil, count: count, rate: rate)
        }
        let tight = try #require(arrival(2.20))
        #expect(abs((2.20 - tight.end) / 2 - 0.30) < 1e-10)
        #expect(tight.opacity(1, at: 1.59) < 1 && tight.opacity(1, at: 1.60) == 1)
        let minimum = try #require(arrival(2.12))
        #expect(abs((minimum.end - 1) / 2 - 0.26) < 1e-10)
        #expect(arrival(2.11) == nil && arrival(2.12, count: 3) == nil)
        #expect(arrival(1.65) == nil && arrival(1.20, rate: 1) == nil)
        #expect(arrival(9, count: 1) == nil)
        for rate in [0, -1, Double.nan, .infinity] { #expect(arrival(9, rate: rate) == nil) }
        for count in 2...12 {
            let plan = try #require(arrival(5, count: count))
            let delay = ((plan.end - plan.start) / plan.rate - 0.16) / Double(count - 1)
            #expect(delay >= 0.10 - 1e-10 && delay <= 0.24 + 1e-10)
            #expect((5 - plan.end) / plan.rate >= 0.30)
        }
    }

    @Test func uncertainOrFastPreviewsAreWholeImmediately() throws {
        for source in [
            "[00:01]Now\n[00:03]<00:03>North <00:04>Gate<00:05>",
            "[00:01]<00:01>Now<00:03>\n[00:03]North Gate",
            "[00:01]<00:01>Now<00:03>\n[00:03]<00:03>North<00:04>",
            "[00:01]<00:01>Now<00:01.20>\n[00:01.20]<00:01.20>North <00:02>Gate<00:03>",
            "[00:01]<00:01>Now<00:01.65>\n[00:01.65]<00:01.65>North <00:02>Gate<00:03>"
        ] {
            let lyrics = TrackLyrics(contents: source, source: "Fixture")
            for rate in [1.0, 2.0] {
                let (frame, page) = try compose(lyrics, at: 1, theme: 23, rate: rate)
                #expect(page.arrival == nil && frame.exit == nil && page.layout.nextTarget != nil)
            }
        }
    }

    private typealias Pixel = SIMD4<UInt8>

    private func ink(_ p: Pixel) -> LyricMVPalette.Swatch {
        .init(red: Double(p.x) / 255, green: Double(p.y) / 255, blue: Double(p.z) / 255)
    }

    private func raster(_ drawing: PosterPairDrawing, at time: Double) throws -> [Pixel] {
        let size = drawing.layout.size
        let width = Int(size.width) * 2, height = Int(size.height) * 2
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var pixels = [Pixel](repeating: .zero, count: width * height)
        try pixels.withUnsafeMutableBytes { buffer in
            let cg = try #require(CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: format))
            cg.translateBy(x: 0, y: CGFloat(height))
            cg.scaleBy(x: 2, y: -2)
            drawing.draw(cg, bounds: CGRect(origin: .zero, size: size), at: time)
        }
        return pixels
    }

    @Test(arguments: [5, 11, 13]) func isolatedVerticalDashesReadDownTheLeftRail(_ theme: Int) throws {
        let track = TrackLyrics(contents: """
        [00:00]<00:00>あ<00:02>
        [00:08]<00:08>｜空色《そらいろ》<00:08.10>
        [00:08.60]<00:08.60>｜空色《そらいろ》<00:08.70>
        [00:09]<00:09>｜空色《そらいろ》<00:09.10>
        [00:09.70]<00:09.70>｜空色《そらいろ》<00:09.80>
        [00:13]<00:13>｜空色《そらいろ》<00:14>
        """, source: "Fixture")
        for (i, start) in [8.0, 8.60, 9.0, 9.70].enumerated() {
            let (frame, page) = try compose(track, at: start, theme: theme, rate: 2)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: i == 1, reveal: nil)
            let sheet = try #require(page.layout.vertical)
            let live = try #require(sheet.stroke(at: start, drawing: drawing))
            let box = try #require(live.segments.first?.frame)
            try #require(live.segments.count == 1 && drawing.until == nil)
            let rest = try raster(drawing, at: start.nextDown)
            let on = try raster(drawing, at: start)
            let off = try raster(drawing, at: live.beat.end)
            let cleared = off == rest
            #expect(cleared)
            let width = Int(page.layout.size.width) * 2
            let delta = on.indices.filter { on[$0] != rest[$0] }
            let first = try #require(delta.first), last = try #require(delta.last)
            let step = box.height / 4, top = box.minY + CGFloat(i) * step
            #expect(CGFloat(first / width) / 2 >= top && CGFloat(last / width) / 2 < top + step)
            let onLeft = delta.allSatisfy { CGFloat($0 % width) / 2 < box.minX + box.width * 0.07 }
            #expect(onLeft)
        }
    }

    @Test func isolatedDashesBelongToTimedOccurrencesEvenAfterASeek() throws {
        let rows = ["[00:08]<00:08>Blue<00:08.10>", "[00:08.60]<00:08.60>Blue<00:08.70>",
                    "[00:09]<00:09>Blue<00:09.10>", "[00:09.70]<00:09.70>Blue<00:09.80>"]
        func fixture(_ lines: [String]) -> TrackLyrics {
            TrackLyrics(contents: lines.joined(separator: "\n"), source: "Fixture")
        }
        let lyrics = fixture(["[00:04]<00:04>Blue<00:07.92>"] + rows + ["[00:13]<00:13>Blue<00:14>"])
        let map = PosterIntervals(lyrics)
        let starts = [8.0, 8.6, 9.0, 9.7]
        for i in [0, 1, 2, 3, 1, 0, 3] {
            let (frame, page) = try compose(lyrics, at: starts[i], theme: 12, rate: 2)
            let id = try #require(page.current?.id)
            let slot = try #require(frame.intervals?.isolatedDash(lineID: id, rate: frame.rate))
            #expect(slot.index == i && slot.count == 4)
            for rate in [1, 0, -1, Double.nan, .infinity] {
                #expect(map.isolatedDash(lineID: id, rate: rate) == nil)
            }
        }
        for id in [nil, -1, lyrics.lines.first?.id, lyrics.lines.last?.id] {
            #expect(map.isolatedDash(lineID: id, rate: 2) == nil)
        }
        // Exactly one listening second from first to fourth onset, not release.
        let edge = fixture(Array(rows.prefix(3)) + ["[00:10]<00:10>Blue<00:10.10>"])
        let boundary = PosterIntervals(edge)
        for (i, line) in edge.lines.enumerated() {
            #expect(boundary.isolatedDash(lineID: line.id, rate: 2)?.index == i)
            #expect(boundary.isolatedDash(lineID: line.id, rate: 1.999) == nil)
        }
        let five = fixture(rows + ["[00:09.90]<00:09.90>Blue<00:10>"])
        let extended = PosterIntervals(five)
        for (i, line) in five.lines.enumerated() {
            let slot = try #require(extended.isolatedDash(lineID: line.id, rate: 2))
            #expect(slot.index == i && slot.count == 5)
        }
        let replacements = ["[00:08.60]Blue", "[00:08.60]<00:08.60>Blue<00:09>",
                            "[00:08.60]<00:08.60>Blue <00:08.65>Blue<00:08.70>"]
        let broken = replacements.map { replacement in
            var lines = rows
            lines[1] = replacement
            return lines
        }
        for lines in broken + [Array(rows.prefix(3)), Array(repeating: "Blue", count: 4),
                               ["[00:01][00:05][00:09][00:13]<00:01>Blue<00:01.10>"]] {
            let control = fixture(lines), intervals = PosterIntervals(control)
            try #require(control.lines.count >= 3)
            for line in control.lines {
                #expect(intervals.isolatedDash(lineID: line.id, rate: 2) == nil, "\(lines)")
            }
        }
    }

    @Test(arguments: [2, 3, 9, 10, 11, 12, 13, 17, 18, 21])
    func rapidHorizontalWordsChangeOnlyOneFullRail(_ theme: Int) throws {
        let lyrics = TrackLyrics(contents: """
        [00:00]<00:00>Start<00:02>
        [00:04]<00:04>West<00:07.92>
        [00:08]<00:08>｜待《ま》つ<00:08.10>
        [00:08.60]<00:08.60>North<00:08.70>  <00:08.75>Gate<00:08.85>  <00:08.90>Open<00:09>
        [00:09]<00:09>Blue<00:09.10> <00:09.15>Blue<00:09.25> <00:09.30>Bay<00:09.55>
        [00:09.70]<00:09.70>East<00:10.10>
        [00:13]<00:13>South<00:14>
        [00:17]<00:17>End<00:18>
        """, source: "Fixture")
        func drawing(_ time: Double) throws -> PosterPairDrawing {
            let (frame, page) = try compose(lyrics, at: time, theme: theme, rate: 2)
            return PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        }
        let west = try drawing(7.919), gap = try drawing(7.92)
        #expect(!west.steadyType && west.until == 7.92 && gap.quiet && gap.until == nil)
        for (start, end) in [(8.0, 8.1), (8.6, 8.7), (8.75, 8.85), (8.9, 9.0),
                             (9.0, 9.1), (9.15, 9.25), (9.3, 9.55), (9.7, 10.1)] {
            let d = try drawing(start), rows = d.layout.rows.filter { !$0.next }
            try #require(d.steadyType && d.until == nil && d.layout.vertical == nil)
            let row = try #require(rows.first { $0.words.contains { $0.group.start == start } })
            let word = try #require(row.words.first { $0.group.start == start })
            let cue = try #require(d.mark(word, row: row, time: start))
            try #require(cue.beat?.start == start && cue.beat?.end == end && cue.progress == nil)
            if start == 8 { #expect(!word.notes.isEmpty) }
            let line = try #require(d.page.current?.time)
            let bare = try raster(d, at: line.nextDown)
            var active = try raster(d, at: start)
            let held = try raster(drawing(end.nextDown), at: end.nextDown) == active
            // Open hands straight to Blue. Check the departing print at that edge.
            let released = try raster(end == 9 ? d : drawing(end), at: end) == bare
            #expect(held && released, "Moving or uncleared rail at \(start)")

            // Find the rail in the lower clearance. Only its AA perimeter may
            // have partial contrast; all type, ruby and artwork stay identical.
            let width = Int(d.layout.size.width) * 2, h = max(2.5, row.size * 0.06) * 2
            try #require(cue.left >= 0 && cue.width > 1 && cue.right <= d.layout.size.width)
            let core = Int(ceil(cue.left * 2))..<Int(floor(cue.right * 2))
            let limit = min(d.layout.size.height, row.bottom + 0.22 * row.size)
            var changed = [Int](), solid = [Int]()
            for y in Int(floor(row.bottom * 2))..<Int(ceil(limit * 2)) {
                let range = (y * width + Int(floor(cue.left * 2)))..<(y * width + Int(ceil(cue.right * 2)))
                guard !active[range].elementsEqual(bare[range]) else { continue }
                changed.append(y)
                if core.allSatisfy({ x in
                    let i = y * width + x
                    return ink(active[i]).contrast(with: ink(bare[i])) >= 3
                }) { solid.append(y) }
                active[range] = bare[range]
            }
            let first = try #require(changed.first), last = try #require(changed.last)
            try #require(solid.count >= Int(floor(h)) - 1 && last - first + 1 <= Int(ceil(h)) + 1)
            #expect(((first + 1)..<last).allSatisfy { solid.contains($0) })
            let rail = CGRect(x: cue.left, y: CGFloat(first) / 2, width: cue.width, height: CGFloat(last - first + 1) / 2)
            #expect(d.layout.rows.flatMap(\.words).allSatisfy { word in
                !word.frame.intersects(rail) && !word.notes.contains { $0.intersects(rail) }
            })
            let unchanged = active == bare
            #expect(unchanged, "Stray ink at \(start)")
        }
    }

    @Test func denseRouteKeepsTheTypeStillAndMovesOnlyTheLiveRim() throws {
        // Both target words last 325 ms at 2×. The rolling density and
        // rapid line starts, not the short-word threshold, prevent a wipe.
        let lyrics = TrackLyrics(contents: """
        [00:01]<00:01>North<00:01.10> <00:01.20>Gate<00:01.85> <00:01.90>Open<00:02>
        [00:02.10]<00:02.10>Blue<00:02.20> <00:02.30>Blue<00:02.95> <00:03>playing<00:03.25>
        """, source: "Fixture")
        let intervals = PosterIntervals(lyrics)
        for (start, end, text) in [(1.20, 1.85, "Gate"), (2.30, 2.95, "Blue")] {
            func sample(_ time: Double, live: Bool) throws -> (type: [Pixel], rims: [Pixel]) {
                let (frame, page) = try compose(lyrics, at: time, theme: 23, rate: 2)
                try #require(frame.dense && intervals.dense(lineID: page.current?.id, rate: 2))
                #expect(intervals.rapid(lineID: page.current?.id, rate: 2))
                let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: page.arrival)
                #expect(drawing.until == nil && drawing.reveal == nil)
                let width = Int(page.layout.size.width) * 2
                let pixels = try raster(drawing, at: time)
                func pixel(_ x: CGFloat, _ y: CGFloat) -> Pixel { pixels[Int(y * 2) * width + Int(x * 2)] }
                var letters = [Pixel](), rims = [Pixel]()
                for row in page.layout.rows where !row.next {
                    for word in row.words {
                        let target = word.group.index == 1
                        if target {
                            #expect(word.group.start == start && word.group.end == end)
                            #expect(word.group.parts.map(\.plain.text).joined() == text)
                        }
                        let active = live && target
                        #expect(drawing.lit(word, row: row, time: time) == active)
                        // Probe the straight top rim and a blank patch in the
                        // opaque sign, clear of the return rails and lettering.
                        let box = word.frame
                        let rim = pixel(box.midX, row.top - 0.08 * row.size)
                        let stock = pixel(box.minX - 0.11 * row.size, row.top + 0.25 * row.size)
                        #expect(ink(stock).contrast(with: frame.inks.t1) < 1.02)
                        let contrast = ink(rim).contrast(with: ink(stock))
                        #expect(active ? contrast >= 3 : contrast < 1.5)
                        rims.append(rim)
                        // Compare every interior pixel, including antialiased
                        // edges. Exclude the contour and any completed rule.
                        let x0 = Int(ceil(box.minX * 2)) + 2, x1 = Int(floor(box.maxX * 2)) - 2
                        let first = letters.count
                        for y in (Int(ceil(box.minY * 2)) + 2)..<(Int(floor(box.maxY * 2)) - 2) {
                            letters.append(contentsOf: pixels[(y * width + x0)..<(y * width + x1)])
                        }
                        let printed = letters[first...].contains { ink($0).contrast(with: ink(stock)) >= 4.5 }
                        #expect(printed)
                    }
                }
                try #require(rims.count == 3)
                return (letters, rims)
            }
            let waiting = try sample(start.nextDown, live: false)
            let attack = try sample(start, live: true)
            let held = try sample(end.nextDown, live: true)
            let released = try sample(end, live: false)
            let rest = try sample(end + 0.025, live: false)
            for image in [attack, held, released, rest] {
                let unchanged = image.type == waiting.type
                #expect(unchanged, "Route lettering or sign fill changed at \(text), onset \(start)")
            }
            #expect(attack.rims == held.rims && attack.rims[1] != waiting.rims[1])
            #expect(released.rims == waiting.rims && rest.rims == waiting.rims)
        }
    }

    @Test(arguments: [false, true]) func norenFollowsTheClothFromRodToHem(_ light: Bool) throws {
        let lyrics = TrackLyrics(contents: "[00:04.50]<00:04.70>｜名前《なまえ》を<00:06.50><00:06.60>坂の<00:07.20>", source: "Fixture")
        let (source, page) = try compose(lyrics, at: 4.70, theme: 11)
        let column = try #require(page.layout.vertical?.columns.first)
        let cloth = try #require(column.cloth)
        let pale = LyricMVPalette(base: .paper, swatches: [.dark, .dark, .dark])
        let inks = LyricMVInks(palette: light ? pale : .fallback, theme: 11)
        let frame = PosterFrame(cue: source.cue, time: source.time, direction: source.direction, picture: nil, inks: inks)
        let moving = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let still = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
        func sample(_ t: Double, _ x: CGFloat, _ y: CGFloat, reduced: Bool = false) throws -> LyricMVPalette.Swatch {
            try manuscriptPixel(reduced ? still : moving, at: t, x: x, y: y)
        }
        let rise = min(9, cloth.width * 0.06) / 2
        let rail = PosterPairDrawing.Rail(theme: 11, size: column.size)
        let top = cloth.minY - rail.travelled / 2, height = cloth.height + rise + rail.travelled
        let ink = try sample(4.70, cloth.midX, cloth.minY)
        for side in [CGFloat(-1), CGFloat(1)] {
            // Each half of the hem has its own extremum, not a rectangular foot.
            let x = cloth.midX + side * cloth.width / 4, y = cloth.maxY + side * rise
            let before = try sample(4.70.nextDown, x, y), attack = try sample(4.70, x, y)
            let rest = try sample(6.50, x, y), straight = try sample(4.70, x, cloth.maxY)
            #expect(attack == ink && straight != ink && before == rest)
            #expect(attack.contrast(with: before) >= 3)
            // Sample between the thin and heavy impressions on both sides.
            let rim = cloth.midX + side * cloth.width / 2
            let inset = rim - side * (rail.outline + rail.travelled) / 4
            for fraction in [0.29, 0.50, 0.71] {
                let time = 4.70 + 1.80 * fraction, cut = top + height * CGFloat(fraction)
                let behind = try sample(time, inset, cut - 0.75), ahead = try sample(time, inset, cut + 0.75)
                let lead = try sample(time, rim, cut + 0.75)
                #expect(behind == ink && lead == ink && ink.contrast(with: ahead) >= 3)
            }
        }
        // The spare left seam is inside the tint but outside all type and edges.
        let x = cloth.minX + column.size * 0.11, y = cloth.minY + cloth.height * 0.30
        let stock = try sample(4.70, x, y), filled = try sample(5.60, x, y), released = try sample(6.50, x, y)
        let unfilled = try sample(5.60, x, y, reduced: true)
        #expect(stock != filled && stock == released && stock == unfilled)
        #expect(ink.contrast(with: filled) >= 4.5 && ink.contrast(with: stock) >= 4.5)
        let held = try raster(still, at: 4.70) == raster(still, at: 6.50.nextDown)
        let restored = try raster(still, at: 4.70.nextDown) == raster(still, at: 6.50)
        #expect(held && restored)
    }

    @Test func norenJoinedSuffixUsesOnlyItsShareOfTheSameCloth() throws {
        let lyrics = TrackLyrics(contents: "[00:01]<00:01>｜見《み》<00:02>て<00:03>", source: "Fixture")
        let (frame, page) = try compose(lyrics, at: 1, theme: 11)
        let column = try #require(page.layout.vertical?.columns.first)
        let cloth = try #require(column.cloth)
        let word = try #require(column.words.first)
        try #require(word.parts.count == 2 && frame.cue.spans.count == 2)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let join = word.parts[1].frame.minY
        for x in [cloth.minX, cloth.maxX] {
            let host = try manuscriptPixel(drawing, at: 1.5, x: x, y: join - 1)
            let waiting = try manuscriptPixel(drawing, at: 1.5, x: x, y: join + 1)
            let done = try manuscriptPixel(drawing, at: 2.5, x: x, y: join - 1)
            let suffix = try manuscriptPixel(drawing, at: 2.5, x: x, y: join + 1)
            #expect(host == suffix && done == waiting && host.contrast(with: waiting) >= 3)
        }
    }

    // These boxes are in the printed page, independent of the live mark.
    // Only the middle occurrence in a run of three identical words may change.
    private func burstBoxes(_ drawing: PosterPairDrawing, vertical: Bool) throws
        -> (body: CGRect, ruby: CGRect, mark: CGRect) {
        let layout = drawing.layout, theme = drawing.theme
        if theme == 5 { try #require(layout.vertical?.grid != nil) }
        if vertical {
            let sheet = try #require(layout.vertical)
            let words = sheet.columns.filter { !$0.next }.flatMap(\.words)
            try #require(words.count == 3)
            let word = words[1]
            try #require(word.group.start == 1.25 && word.group.end == 1.50)
            let part = try #require(word.parts.first)
            let box = part.frame, s = box.width
            let ruby = part.notes.reduce(CGRect.null) { $0.union($1.frame) }
            try #require(!ruby.isEmpty)
            if theme == 5 {
                // The still outline sits just inside the ruled square.
                let side = try #require(sheet.grid?.square)
                let square = CGRect(x: box.midX - side / 2, y: box.minY, width: side, height: side)
                return (box.insetBy(dx: 0, dy: s * 0.06), ruby, square)
            }
            if theme == 11 {
                let column = try #require(sheet.columns.first { !$0.next && $0.frame.minX == box.minX })
                let cloth = try #require(column.cloth)
                let fringe = min(9, cloth.width * 0.06) / 2
                return (box, ruby, cloth.insetBy(dx: -1, dy: -1 - fringe))
            }
            let head = CGRect(x: box.minX - s * 0.18, y: box.minY, width: s * 0.18, height: s * 0.4)
            return (box, ruby, head)
        }
        let rows = layout.rows.filter { !$0.next }
        try #require(rows.flatMap(\.words).count == 3)
        let row = try #require(rows.first { $0.words.contains { $0.group.index == 1 } })
        let index = try #require(row.words.firstIndex { $0.group.index == 1 })
        let word = row.words[index], box = word.frame, s = row.size
        try #require(word.group.start == 1.25 && word.group.end == 1.50)
        let ruby = try #require(word.notes.first)
        let body = CGRect(x: box.minX, y: row.inkTop, width: box.width, height: row.bottom - row.inkTop)
        switch theme {
        case 2, 3, 4, 8, 9, 10, 11, 16, 17, 21, 24:
            let halo = try #require(drawing.motifPlate(row: row, word: word))
            return (body, ruby, halo.box.insetBy(dx: -1, dy: -1))
        case 5, 12, 13, 18, 19, 23:
            return (body, ruby, box.insetBy(dx: -0.27 * s, dy: -0.27 * s))
        case 14:
            // The frame, glyphs and reading all ride this same tangent.
            let cg = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            drawing.ride(cg, row: row, index: index)
            let crest = try #require(drawing.motifPlate(row: row, word: word)).box.insetBy(dx: -1, dy: -1)
            return (body.applying(cg.ctm), ruby.applying(cg.ctm), crest.applying(cg.ctm))
        default:
            // Three identical unspaced stems put Hill's target at the apex.
            let foot = CGRect(x: box.minX, y: row.bottom, width: box.width, height: s * 0.23)
            return (body, ruby, foot)
        }
    }

    @Test(arguments: 1...24) func denseBurstsChangeOnlyTheMiddleMark(_ theme: Int) throws {
        let upright = [5, 11, 13].contains(theme)
        for mixed in (upright ? [false, true] : [false]) {
            let word = mixed ? "｜Sky《そら》" : "｜空《そら》"
            let gap = mixed ? " " : ""
            let lyrics = TrackLyrics(contents: """
            [00:01]<00:01>\(word)<00:01.10>\(gap)<00:01.25>\(word)<00:01.50>\(gap)<00:01.60>\(word)<00:01.80>
            [00:02]<00:02>｜青《あお》<00:02.20>｜風《かぜ》<00:02.40>
            """, source: "Fixture")
            let intervals = PosterIntervals(lyrics)
            func setting(_ time: Double, reduced: Bool) throws -> PosterPairDrawing {
                let (frame, page) = try compose(lyrics, at: time, theme: theme, reduced: reduced, rate: 2)
                try #require(frame.dense && intervals.dense(lineID: page.current?.id, rate: 2))
                let drawing = PosterPairDrawing(frame: frame, page: page, reduced: reduced, reveal: page.arrival)
                #expect(drawing.steadyType && drawing.until == nil && drawing.reveal == nil && drawing.exit == nil)
                return drawing
            }
            let start = 1.25, end = 1.50
            let drawing = try setting(start, reduced: false)
            let boxes = try burstBoxes(drawing, vertical: upright && !mixed)
            let width = Int(drawing.layout.size.width) * 2
            let waiting = try raster(setting(start.nextDown, reduced: false), at: start.nextDown)
            let attack = try raster(drawing, at: start)
            func identical(_ a: [Pixel], _ b: [Pixel]) -> Bool {
                a.withUnsafeBytes { left in
                    b.withUnsafeBytes { right in
                        guard left.count == right.count, let l = left.baseAddress, let r = right.baseAddress else { return false }
                        return memcmp(l, r, left.count) == 0
                    }
                }
            }
            // A draw of this same page before its first onset has no cue.
            // The first rest must match it, with no leftover ink or rule.
            let clean = identical(waiting, try raster(drawing, at: 1.0.nextDown))
            #expect(clean, "First mark persisted into the rest; mixed=\(mixed)")
            // Compare the entire native page, including antialiasing, adjacent
            // duplicates and the preview. Allow changes only in the target's
            // mark lane, never in its printed base or reading.
            var restored = attack
            let window = boxes.mark.union(boxes.body).union(boxes.ruby).insetBy(dx: -1, dy: -1)
            let edge = boxes.mark.insetBy(dx: -0.5, dy: -0.5)
            let stem = boxes.body.insetBy(dx: 0.5, dy: 0.5), note = boxes.ruby.insetBy(dx: 0.5, dy: 0.5)
            // A vertical grid's right rim lies between the type and ruby.
            let protected = upright && !mixed ? stem : stem.union(note)
            var bodyInk = false, rubyInk = false, visible = 0
            for y in max(0, Int(window.minY * 2))..<min(waiting.count / width, Int(ceil(window.maxY * 2))) {
                for x in max(0, Int(window.minX * 2))..<min(width, Int(ceil(window.maxX * 2))) {
                    let i = y * width + x
                    let p = CGPoint(x: (CGFloat(x) + 0.5) / 2, y: (CGFloat(y) + 0.5) / 2)
                    if stem.contains(p) {
                        bodyInk = bodyInk || ink(waiting[i]).contrast(with: drawing.inks.ground) >= 3
                    } else if note.contains(p) {
                        rubyInk = rubyInk || ink(waiting[i]).contrast(with: drawing.inks.ground) >= 3
                    } else if !protected.contains(p), edge.contains(p), attack[i] != waiting[i] {
                        if ink(attack[i]).contrast(with: ink(waiting[i])) >= 3 { visible += 1 }
                        restored[i] = waiting[i]
                    }
                }
            }
            #expect(bodyInk && rubyInk && visible >= 8, "Missing base, reading or live mark; mixed=\(mixed)")
            let unchanged = identical(restored, waiting)
            #expect(unchanged, "Type, ruby or another occurrence changed; mixed=\(mixed)")
            // The very same still mark must appear with Reduce Motion on.
            // At release even one leftover pixel (including sung rules) fails.
            for reduced in [false, true] {
                for time in [start.nextDown, start, end.nextDown, end, end + 0.05] {
                    if !reduced && time <= start { continue }
                    let pixels = try raster(setting(time, reduced: reduced), at: time)
                    let expected = start <= time && time < end ? attack : waiting
                    let matches = identical(pixels, expected)
                    #expect(matches, "Burst changed at \(time); mixed=\(mixed), reduced=\(reduced)")
                }
            }
        }
    }

    @Test func fiveOnsetsAcrossTwoLinesSuppressBothEntrancesAtDoubleSpeed() throws {
        let lyrics = TrackLyrics(contents: """
        [00:01.00]<00:01.00>Go <00:01.70>go <00:01.90>go <00:02.10>go<00:03.00>
        [00:03.00]<00:03.00>Go <00:03.20>go<00:04.00>
        [00:05.20]<00:05.20>Go <00:05.40>go<00:06.00>
        """, source: "Fixture")
        for onset in [1.0, 3.0] {
            let (_, ordinary) = try compose(lyrics, at: onset, theme: 14)
            #expect(ordinary.arrival != nil)
            let (frame, page) = try compose(lyrics, at: onset, theme: 14, rate: 2)
            #expect(frame.dense && page.arrival == nil)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: page.arrival)
            #expect(drawing.until == nil)
            // The same syllable on both lines never gets a second highlight.
            var lit = 0
            for row in page.layout.rows {
                for word in row.words {
                    #expect(drawing.opacity(word, row: row, time: onset) == 1)
                    if drawing.lit(word, row: row, time: onset) {
                        #expect(!row.next && word.group.start == onset)
                        lit += 1
                    }
                }
            }
            #expect(lit == 1)
        }
    }

    @Test(arguments: [false, true]) func aChangedSpeedOrMotionSettingEndsTheAdmission(_ paused: Bool) throws {
        let (_, page) = try compose(at: 5.62, theme: 23)
        let (fastFrame, faster) = try compose(at: 5.62, theme: 23, rate: 2)
        #expect(faster.arrival != nil)
        func sample(_ t: Double, paused: Bool = false) -> PreviewPassage {
            PreviewPassage(track: track, seek: 0, running: !paused, theme: 23, time: t, holding: paused)
        }
        let onset = sample(5.45)
        let entry = try #require(page.reveal(for: onset, after: sample(5.44), continuing: nil))
        let middle = sample(5.62, paused: paused)
        let hold = try #require(page.reveal(for: middle, after: onset, continuing: entry.start))
        #expect(hold.opacity(1, at: middle.time) < 1)

        var changed = middle
        changed.speed = 2
        let settled = faster.reveal(for: changed, after: middle, continuing: hold.start)
        #expect(settled == nil)
        let drawing = PosterPairDrawing(frame: fastFrame, page: faster, reduced: false, reveal: settled)
        #expect(drawing.reveal == nil)
        for row in faster.layout.rows {
            for word in row.words { #expect(drawing.opacity(word, row: row, time: middle.time) == 1) }
        }
        #expect(page.reveal(for: middle, after: changed, continuing: settled?.start) == nil)
        #expect(page.reveal(for: sample(5.63), after: middle, continuing: nil) == nil)

        // Both rate changes can land between renders, including on a frozen clock.
        var coalesced = middle
        coalesced.speedEpoch += 2
        #expect(coalesced != middle)
        #expect(page.reveal(for: coalesced, after: middle, continuing: hold.start) == nil)
        let reduced = PreviewPassage(track: track, seek: 0, running: false, theme: 23, time: middle.time)
        #expect(page.reveal(for: reduced, after: middle, continuing: hold.start) == nil)
        #expect(page.reveal(for: middle, after: reduced, continuing: hold.start) == nil)
    }

    @Test(arguments: [12, 23]) func entranceRequiresAContinuousCrossingAndSurvivesPause(_ theme: Int) throws {
        let (frame, page) = try compose(at: 5.45, theme: theme)
        func sample(_ time: Double, seek: UInt64 = 0, paused: Bool = false) -> PreviewPassage {
            PreviewPassage(track: track, seek: seek, running: !paused, theme: theme, time: time, holding: paused)
        }
        let onset = sample(5.45)
        let entry = try #require(page.reveal(for: onset, after: sample(5.44), continuing: nil))
        #expect(entry.start == 5.45 && abs(entry.end - 5.85) < 1e-10 && entry.count == 3)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: entry)
        let first = try #require(page.layout.rows.first)
        let word = try #require(first.words.first)
        #expect(drawing.exit == nil && drawing.lit(word, row: first, time: onset.time))
        func alphas(_ t: Double) -> [CGFloat] {
            page.layout.rows.filter(\.next).flatMap { row in
                row.words.map { drawing.opacity($0, row: row, time: t) }
            }
        }
        #expect(alphas(5.45) == [0, 0, 0])
        let middle = alphas(5.62)
        try #require(middle.count == 3)
        #expect(middle[0] == 1 && middle[1] > 0 && middle[1] < 1 && middle[2] == 0)
        #expect(alphas(5.82).last != 1)
        #expect(alphas(5.85) == [1, 1, 1])

        let paused = sample(5.62, paused: true)
        #expect(page.reveal(for: paused, after: sample(5.44), continuing: nil) == nil)
        let hold = try #require(page.reveal(for: paused, after: onset, continuing: entry.start))
        #expect(hold.opacity(1, at: paused.time) == middle[1])
        #expect(page.reveal(for: paused, after: paused, continuing: hold.start) != nil)
        #expect(page.reveal(for: sample(5.63), after: paused, continuing: hold.start) != nil)
        #expect(page.reveal(for: sample(5.85), after: paused, continuing: hold.start) == nil)

        // Same time, different route in: first mount, scrub, style change or
        // backward navigation must not hide an already readable occurrence.
        for t in [5.45, 5.62] {
            let fresh = sample(t)
            #expect(page.reveal(for: fresh, after: nil, continuing: nil) == nil)
            #expect(page.reveal(for: fresh, after: fresh, continuing: nil) == nil)
            #expect(page.reveal(for: fresh, after: sample(5.9), continuing: entry.start) == nil)
            #expect(page.reveal(for: sample(t, seek: 1), after: onset, continuing: entry.start) == nil)
            let other = PreviewPassage(track: track, seek: 0, running: true, theme: theme + 1, time: t)
            #expect(page.reveal(for: other, after: fresh, continuing: entry.start) == nil)
            let landing = sample(t, seek: 1, paused: true)
            let reveal = page.reveal(for: landing, after: sample(5.9), continuing: nil)
            let sought = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: reveal)
            for row in page.layout.rows where row.next {
                for word in row.words {
                    #expect(sought.opacity(word, row: row, time: t) == 1)
                    #expect(!sought.lit(word, row: row, time: t))
                }
            }
            #expect(page.reveal(for: sample(t, seek: 1), after: landing, continuing: nil) == nil)
        }
    }
}
